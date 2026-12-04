// DockPin
// Keeps the macOS Dock on the main display (the one holding the menu bar in
// System Settings > Displays > Arrange).
//
// How it works
// 1. An event tap watches mouse movement. On every display except the main one,
//    the cursor is kept a few points above the bottom edge, so the Dock never
//    gets the "cursor pushed against the bottom" signal that makes it jump.
// 2. On launch, on wake (system sleep and display sleep) and when displays
//    change, it checks where the Dock is. If it is not on the main display, it
//    pushes the cursor against the bottom edge of the main display with
//    synthetic mouse events, which pulls the Dock over. (Restarting the Dock
//    does not help: it comes back where it was.) Each check is repeated a few
//    times over the following seconds, and each push is verified and tried
//    again if it did not take: right after a wake the displays are back before
//    the Dock is ready to be moved.

import AppKit
import ServiceManagement
import os

// MARK: - Tunables

/// Points kept clear above the bottom edge of guarded displays.
private let edgeBuffer: CGFloat = 4
/// Safety valve so a misdetection can never cause an endless push loop. It
/// counts triggered moves, not the retries inside one.
private let maxAutoMoves = 3
private let autoMoveWindow: TimeInterval = 600
/// When to look again after a wake or a display change. The displays, the Dock
/// and WindowServer each settle at their own pace, so one reading is not enough.
private let wakeChecks: [TimeInterval] = [3, 6, 10, 20]
private let displayChangeChecks: [TimeInterval] = [2, 5, 10]
/// How long the mouse must have been still before a push starts.
private let quietBeforePush: TimeInterval = 0.5
/// First wait before looking for a Dock left on the wrong display after a
/// give-up. It doubles after each re-check that starts a move, up to the
/// maximum, so a Dock that cannot be moved does not keep grabbing the cursor.
private let recheckInterval: TimeInterval = 60
private let maxRecheckInterval: TimeInterval = 900
/// Set on every mouse event the push posts, so the tap can tell them from real input.
private let pushEventMarker: Int64 = 0x4450_4E31
private let ownPID = Int64(getpid())

// MARK: - Log

private let logURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Logs/DockPin.log")

/// Appends a timestamped line to ~/Library/Logs/DockPin.log.
func dpLog(_ message: String) {
    NSLog("DockPin: %@", message)
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
    guard let data = line.data(using: .utf8) else { return }
    if let h = try? FileHandle(forWritingTo: logURL) {
        _ = try? h.seekToEnd(); try? h.write(contentsOf: data); try? h.close()
    } else {
        try? data.write(to: logURL)
    }
}

// MARK: - Dock move plan

/// Sliding-window allowance for automatic Dock moves. Retries inside one move
/// do not go through this, so a move that is already trying does not use up
/// the budget.
private struct MoveBudget {
    let limit: Int
    let window: TimeInterval
    private var moves: [Date] = []

    init(limit: Int, window: TimeInterval) {
        self.limit = limit
        self.window = window
    }

    /// Whether a move would be allowed right now, without recording one.
    func wouldAllow(now: Date = Date()) -> Bool {
        moves.filter { now.timeIntervalSince($0) < window }.count < limit
    }

    /// Records a move and returns whether it is allowed under the limit.
    mutating func allow(now: Date = Date()) -> Bool {
        moves.removeAll { now.timeIntervalSince($0) >= window }
        guard moves.count < limit else { return false }
        moves.append(now)
        return true
    }
}

private enum DockMoveOutcome {
    case landed
    case missed
    case unverifiable
}

/// Pure decisions around moving the Dock, kept apart from the cursor work so
/// the placement rules are easy to read and reason about.
private enum DockMovePlan {
    /// X positions along the main display's bottom edge that a push can use.
    /// A push only moves the Dock on a stretch of edge with no display below
    /// it, so those stretches are filtered out. Positions are ordered from the
    /// middle of the display outwards: the Dock is centred there, so the first
    /// push has the best chance and later attempts work their way out.
    static func pushPositions(main: CGRect, others: [CGRect]) -> [CGFloat] {
        let inset: CGFloat = 20
        guard main.width > inset * 2 else { return [] }
        let step = max(main.width / 64, 1)
        var positions: [CGFloat] = []

        var x = main.minX + inset
        while x < main.maxX - inset {
            let below = CGPoint(x: x, y: main.maxY + 1)
            if !others.contains(where: { $0.contains(below) }) {
                positions.append(x)
            }
            x += step
        }

        let midX = main.midX
        return positions.sorted { abs($0 - midX) < abs($1 - midX) }
    }

    static func outcome(dockDisplay: CGDirectDisplayID?,
                        mainDisplay: CGDirectDisplayID) -> DockMoveOutcome {
        guard let dockDisplay = dockDisplay else { return .unverifiable }
        return dockDisplay == mainDisplay ? .landed : .missed
    }

    /// Delay before the next push, or nil once the attempts are used up.
    /// Pushing again too soon tends to miss, so each delay is longer than the
    /// last. Five pushes in total, spread over about half a minute.
    static func retryDelay(afterAttempt attempt: Int) -> TimeInterval? {
        let delays: [TimeInterval] = [1.5, 3.0, 5.0, 8.0]
        guard attempt >= 1, attempt <= delays.count else { return nil }
        return delays[attempt - 1]
    }
}

/// Where the cursor should be put when it is inside the bottom band of a
/// guarded display, or nil when it should be left alone.
private func clampedPoint(_ p: CGPoint, guarded: [CGRect], all: [CGRect]) -> CGPoint? {
    for b in guarded {
        let limit = b.maxY - edgeBuffer
        guard p.x >= b.minX, p.x < b.maxX, p.y > limit, p.y <= b.maxY + 1 else { continue }

        // If another display sits directly below this spot, the edge is a
        // doorway rather than a wall, so leave it alone.
        let below = CGPoint(x: p.x, y: b.maxY + 1)
        if all.contains(where: { $0.contains(below) }) { return nil }
        return CGPoint(x: p.x, y: limit)
    }
    return nil
}

// MARK: - Event tap callback (C function pointer, cannot capture context)

private func dockPinTapCallback(proxy: CGEventTapProxy,
                                type: CGEventType,
                                event: CGEvent,
                                refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let refcon = refcon else { return Unmanaged.passUnretained(event) }
    let pin = Unmanaged<DockPin>.fromOpaque(refcon).takeUnretainedValue()

    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        dpLog("event tap disabled by \(type == .tapDisabledByTimeout ? "timeout" : "user input"), re-enabling")
        pin.reenableTap()
        return Unmanaged.passUnretained(event)
    }

    let synthetic = event.getIntegerValueField(.eventSourceUserData) == pushEventMarker
        || event.getIntegerValueField(.eventSourceUnixProcessID) == ownPID
    if !synthetic { pin.noteRealInput() }
    pin.clamp(event)
    return Unmanaged.passUnretained(event)
}

// MARK: - App

final class DockPin: NSObject, NSApplicationDelegate, NSMenuDelegate {

    private var statusItem: NSStatusItem!
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var trustTimer: Timer?
    private var healthTimer: Timer?
    private var pendingChecks: [DispatchWorkItem] = []
    private var pendingRetry: DispatchWorkItem?

    private var allBounds: [CGRect] = []
    private var guarded: [CGRect] = []
    private var displayIDs: Set<CGDirectDisplayID> = []
    private var lastDisplayIDs: Set<CGDirectDisplayID> = []
    private var dockAtBottom = true
    private var paused = false
    private var budget = MoveBudget(limit: maxAutoMoves, window: autoMoveWindow)
    private var moving = false
    private var moveAttempt = 0
    /// Bumped when pending work is abandoned, so a push that was already in
    /// flight does not book another retry when it finishes.
    private var moveGeneration = 0
    /// Written on the main thread by the tap, read by the push's background queue.
    private let pushAborted = OSAllocatedUnfairLock(initialState: false)
    private var lastRealInput: TimeInterval = -.infinity
    private var lastPushAim: CGPoint?
    private var lastPushEnd: CGPoint?
    private var lastRecheck = ProcessInfo.processInfo.systemUptime
    private var recheckDelay = recheckInterval
    private var tapRefused = false

    // MARK: Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateIcon()

        NotificationCenter.default.addObserver(
            self, selector: #selector(displaysChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(didWake),
            name: NSWorkspace.didWakeNotification, object: nil)
        // A laptop that only turns its displays off never posts didWake, and
        // the Dock still ends up on the wrong screen when they come back.
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(didWake),
            name: NSWorkspace.screensDidWakeNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(dockPrefsChanged),
            name: NSNotification.Name("com.apple.dock.prefchanged"), object: nil)

        refreshDisplays()
        ensureTap(prompt: true)

        // Watch a tap that is already running: permission can be revoked
        // without relaunching the app, which leaves the icon looking active.
        healthTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            self?.checkTapHealth()
            self?.recheckStrandedDock()
        }
    }

    @objc private func displaysChanged() {
        refreshDisplays()
        scheduleEvaluate(after: displayChangeChecks, reason: "display change")
    }
    @objc private func dockPrefsChanged() { scheduleEvaluate(after: displayChangeChecks, reason: "dock prefs") }
    @objc private func didWake() {
        refreshDisplays()
        scheduleEvaluate(after: wakeChecks, reason: "wake")
    }

    // MARK: Cursor guard

    /// Called for every mouse move or drag. Keeps the cursor off the bottom
    /// edge of every display that is not the main one.
    fileprivate func clamp(_ event: CGEvent) {
        if paused || guarded.isEmpty { return }
        guard let q = clampedPoint(event.location, guarded: guarded, all: allBounds) else { return }

        CGWarpMouseCursorPosition(q)
        // Cancels the short event freeze that follows a cursor warp.
        CGAssociateMouseAndMouseCursorPosition(1)
        event.location = q
        if event.getIntegerValueField(.mouseEventDeltaY) > 0 {
            event.setIntegerValueField(.mouseEventDeltaY, value: 0)
        }
    }

    fileprivate func noteRealInput() {
        lastRealInput = ProcessInfo.processInfo.systemUptime
        if moving { pushAborted.withLock { $0 = true } }
    }

    private var secondsSinceRealInput: TimeInterval {
        ProcessInfo.processInfo.systemUptime - lastRealInput
    }

    fileprivate func reenableTap() {
        if let tap = tap { CGEvent.tapEnable(tap: tap, enable: true) }
    }

    private func ensureTap(prompt: Bool) {
        if tap != nil { return }

        let options = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        if prompt { dpLog("launch, accessibility trusted: \(trusted)") }
        guard trusted else {
            tapRefused = false
            if trustTimer == nil {
                trustTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
                    self?.ensureTap(prompt: false)
                }
            }
            return
        }

        let types: [CGEventType] = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1.rawValue)) }
        let me = Unmanaged.passUnretained(self).toOpaque()

        for location in [CGEventTapLocation.cghidEventTap, CGEventTapLocation.cgSessionEventTap] {
            guard let port = CGEvent.tapCreate(tap: location,
                                               place: .headInsertEventTap,
                                               options: .defaultTap,
                                               eventsOfInterest: mask,
                                               callback: dockPinTapCallback,
                                               userInfo: me) else { continue }
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
            tap = port
            tapSource = source
            break
        }

        if tap != nil {
            tapRefused = false
            dpLog("event tap active")
        } else if !tapRefused {
            tapRefused = true
            dpLog("event tap refused")
        }
        if tap != nil {
            trustTimer?.invalidate()
            trustTimer = nil
            // Posting the synthetic push needs the same permission, so check
            // the Dock once we have it.
            scheduleEvaluate(after: [1.0], reason: "launch/tap ready")
        } else if trustTimer == nil {
            // Trusted but the tap was refused. Usually fixed by a relaunch,
            // keep retrying in the meantime.
            trustTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
                self?.ensureTap(prompt: false)
            }
        }
        updateIcon()
    }

    /// Checks that the existing tap is still trusted and enabled. The event tap
    /// callback handles a timeout, but a permission change can disable the tap
    /// for good without any further callback.
    private func checkTapHealth() {
        guard let tap = tap else { return }

        guard AXIsProcessTrusted() else {
            dpLog("accessibility permission revoked, dropping the event tap")
            dropTap()
            return
        }

        guard !CGEvent.tapIsEnabled(tap: tap) else { return }
        CGEvent.tapEnable(tap: tap, enable: true)
        if !CGEvent.tapIsEnabled(tap: tap) {
            dpLog("event tap disabled, dropping it")
            dropTap()
        }
    }

    /// Tears down a tap that cannot work any more and goes back to waiting for
    /// permission. A push already in flight is left to restore the cursor, but
    /// its completion will not book another attempt.
    private func dropTap() {
        if let tap = tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            if let source = tapSource {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            }
            CFMachPortInvalidate(tap)
        }
        tap = nil
        tapSource = nil
        moveGeneration += 1
        pendingChecks.forEach { $0.cancel() }
        pendingChecks.removeAll()
        pendingRetry?.cancel()
        pendingRetry = nil
        updateIcon()

        if trustTimer == nil {
            trustTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
                self?.ensureTap(prompt: false)
            }
        }
    }

    // MARK: Displays

    /// Returns false, leaving the previous state alone, when the live display
    /// list is empty (displays asleep).
    @discardableResult
    private func refreshDisplays() -> Bool {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        if count > 0 { CGGetActiveDisplayList(count, &ids, &count) }
        ids = Array(ids.prefix(Int(count)))
        guard !ids.isEmpty else { return false }

        let main = CGMainDisplayID()
        displayIDs = Set(ids)
        allBounds = ids.map { CGDisplayBounds($0) }
        dockAtBottom = DockPin.dockOrientation() == "bottom"
        guarded = dockAtBottom ? ids.filter { $0 != main }.map { CGDisplayBounds($0) } : []
        return true
    }

    private static func dockOrientation() -> String {
        let domain = "com.apple.dock" as CFString
        CFPreferencesAppSynchronize(domain)
        return (CFPreferencesCopyAppValue("orientation" as CFString, domain) as? String) ?? "bottom"
    }

    private static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    /// The screen whose usable area is shortened at the bottom is the one
    /// showing the Dock. Returns nil when the Dock auto hides (no inset).
    private func displayShowingDock() -> CGDirectDisplayID? {
        for screen in NSScreen.screens where screen.visibleFrame.minY - screen.frame.minY > 1 {
            return DockPin.displayID(of: screen)
        }
        return nil
    }

    private func displayName(_ id: CGDirectDisplayID) -> String? {
        NSScreen.screens.first { DockPin.displayID(of: $0) == id }?.localizedName
    }

    // MARK: Dock placement

    /// Drops any checks already queued and queues a fresh set, so a burst of
    /// notifications coalesces into one sequence.
    private func scheduleEvaluate(after delays: [TimeInterval], reason: String) {
        pendingChecks.forEach { $0.cancel() }
        pendingChecks = delays.map { delay in
            let work = DispatchWorkItem { [weak self] in self?.evaluate(reason: reason) }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
            return work
        }
    }

    private func evaluate(reason: String) {
        let live = refreshDisplays()
        updateIcon()

        dpLog("evaluate: main=\(CGMainDisplayID()) dock=\(displayShowingDock().map(String.init) ?? "unknown") paused=\(paused) tap=\(tap != nil) bottom=\(dockAtBottom) displays=\(live ? displayIDs.count : 0) reason=\(reason)")
        guard live, !paused, tap != nil, dockAtBottom, displayIDs.count > 1 else { return }
        let setChanged = displayIDs != lastDisplayIDs
        lastDisplayIDs = displayIDs

        if let dockDisplay = displayShowingDock() {
            if dockDisplay != CGMainDisplayID() {
                moveDockToMain(automatic: true)
            } else {
                recheckDelay = recheckInterval
            }
        } else if setChanged {
            // Dock auto hides, so its position cannot be read. Only reset when
            // the set of connected displays actually changed.
            moveDockToMain(automatic: true)
        }
    }

    /// A give-up or a budget skip would otherwise leave the Dock on the wrong
    /// display until the next notification. Silent unless it starts a move.
    private func recheckStrandedDock() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastRecheck >= recheckDelay else { return }
        lastRecheck = now
        guard !paused, tap != nil, !moving, pendingRetry == nil, dockAtBottom, displayIDs.count > 1,
              budget.wouldAllow(),
              let dock = displayShowingDock(), dock != CGMainDisplayID() else { return }
        recheckDelay = min(recheckDelay * 2, maxRecheckInterval)
        evaluate(reason: "periodic re-check")
    }

    /// Moves the Dock to the main display the same way a person does: push
    /// the cursor against the bottom edge of the main display. Restarting the
    /// Dock does not work, it comes back on whichever display it was last on.
    private func moveDockToMain(automatic: Bool) {
        if moving { return }
        if automatic {
            // A move already under way is still working its way through its
            // retries, so leave it to finish.
            if pendingRetry != nil { return }
            guard budget.allow() else {
                dpLog("too many automatic Dock moves, skipping this one")
                return
            }
        } else {
            pendingRetry?.cancel()
            pendingRetry = nil
        }
        moveAttempt = 0
        push()
    }

    /// One push, followed by a look at where the Dock actually ended up. A push
    /// made just after a wake often does not take, so a miss is tried again a
    /// little later and a little further along the edge.
    private func push() {
        refreshDisplays()
        // Warping the cursor mid-drag would carry the dragged item with it, and
        // pushing while the user moves the mouse makes the two fight.
        if NSEvent.pressedMouseButtons != 0 || secondsSinceRealInput < quietBeforePush {
            schedulePush(after: 1.0)
            return
        }
        let b = CGDisplayBounds(CGMainDisplayID())
        // The push only works on a stretch of edge with no display below it.
        let positions = DockMovePlan.pushPositions(main: b, others: allBounds)
        guard !positions.isEmpty else {
            dpLog("the main display has another display along its whole bottom edge, cannot move the Dock there")
            return
        }
        let x = positions[moveAttempt % positions.count]
        moveAttempt += 1

        dpLog("moving Dock: attempt \(moveAttempt) pushing at x=\(Int(x)) on main display bounds \(b)")
        moving = true
        pushAborted.withLock { $0 = false }
        let bottom = b.maxY - 1
        let aim = CGPoint(x: x, y: bottom)
        let original = CGEvent(source: nil)?.location
        let generation = moveGeneration
        let abort = pushAborted
        // Post from a background queue: the event tap runs on the main run loop
        // and must keep up with these events.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let source = CGEventSource(stateID: .hidSystemState)
            func post(_ y: CGFloat, _ dy: Int64) {
                guard let e = CGEvent(mouseEventSource: source, mouseType: .mouseMoved,
                                      mouseCursorPosition: CGPoint(x: x, y: y), mouseButton: .left) else { return }
                e.setIntegerValueField(.mouseEventDeltaY, value: dy)
                e.setIntegerValueField(.eventSourceUserData, value: pushEventMarker)
                e.post(tap: .cghidEventTap)
                usleep(10_000)
            }
            CGWarpMouseCursorPosition(CGPoint(x: x, y: bottom - 40))
            CGAssociateMouseAndMouseCursorPosition(1)
            var aborted = false
            for i in 0..<80 {
                if abort.withLock({ $0 }) { aborted = true; break }
                if i < 20 { post(bottom - 40 + CGFloat(i * 2), 2) } else { post(bottom, 6) }
            }
            if !aborted { usleep(400_000) }
            let end = CGEvent(source: nil)?.location
            if let o = original {
                CGWarpMouseCursorPosition(o)
                CGAssociateMouseAndMouseCursorPosition(1)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + (aborted ? 0 : 1.0)) { [weak self] in
                guard let self = self else { return }
                self.moving = false
                self.lastPushAim = aim
                self.lastPushEnd = end
                // Paused or dropped while the push was in flight: do not book
                // another attempt.
                guard generation == self.moveGeneration else { return }
                if aborted {
                    // An interrupted push still uses up an attempt, so a busy
                    // mouse cannot make the cursor jump without end.
                    guard let delay = DockMovePlan.retryDelay(afterAttempt: self.moveAttempt) else {
                        dpLog("push interrupted by real mouse input, giving up after \(self.moveAttempt) attempts")
                        return
                    }
                    dpLog("push interrupted by real mouse input, cursor restored, trying again in \(delay)s")
                    self.schedulePush(after: delay)
                    return
                }
                self.checkMoveLanded()
            }
        }
    }

    /// Reads the Dock's position after a push and books another attempt when it
    /// is still on the wrong display.
    private func checkMoveLanded() {
        guard !paused else { return }
        updateIcon()
        let dock = displayShowingDock()
        let place = dock.map(String.init) ?? "unknown"
        switch DockMovePlan.outcome(dockDisplay: dock, mainDisplay: CGMainDisplayID()) {
        case .landed:
            recheckDelay = recheckInterval
            dpLog("after move: Dock on display \(place)")
        case .unverifiable:
            dpLog("after move: Dock auto hides, its display cannot be read")
        case .missed:
            guard let delay = DockMovePlan.retryDelay(afterAttempt: moveAttempt) else {
                dpLog("after move: Dock still on display \(place) after \(moveAttempt) attempts, giving up (\(missContext()))")
                return
            }
            dpLog("after move: Dock still on display \(place), trying again in \(delay)s (\(missContext()))")
            schedulePush(after: delay)
        }
    }

    private func missContext() -> String {
        func fmt(_ p: CGPoint?) -> String { p.map { "(\(Int($0.x)),\(Int($0.y)))" } ?? "unknown" }
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        let locked = (session?["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue ?? false
        let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "none"
        return "idle=\(String(format: "%.1f", secondsSinceRealInput))s cursorAtEnd=\(fmt(lastPushEnd)) aimed=\(fmt(lastPushAim)) locked=\(locked) front=\(front)"
    }

    private func schedulePush(after delay: TimeInterval) {
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.pendingRetry = nil
            guard !self.paused else { return }
            self.refreshDisplays()
            guard self.displayIDs.count > 1 else { return }
            if let dock = self.displayShowingDock(), dock == CGMainDisplayID() {
                dpLog("after move: Dock on display \(dock) before the next push, stopping")
                return
            }
            self.push()
        }
        pendingRetry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: Menu

    private func updateIcon() {
        guard let button = statusItem?.button else { return }
        if let image = NSImage(systemSymbolName: "dock.rectangle", accessibilityDescription: "DockPin") {
            image.isTemplate = true
            button.image = image
            button.title = ""
        } else {
            button.title = "DP"
        }
        button.appearsDisabled = paused || tap == nil
        button.toolTip = statusLine()
        button.setAccessibilityLabel("DockPin: \(statusLine())")
    }

    private func statusLine() -> String {
        if tap == nil {
            return tapRefused
                ? "Accessibility is on but macOS refused the event tap, relaunch DockPin"
                : "Waiting for Accessibility permission"
        }
        if paused { return "Paused" }
        if !dockAtBottom { return "Idle (Dock is on the side)" }
        if displayIDs.count < 2 { return "Idle (single display)" }
        if let dock = displayShowingDock(), dock != CGMainDisplayID() {
            return "Dock is on \(displayName(dock) ?? "display \(dock)"), moving it back"
        }
        return "Dock pinned to \(displayName(CGMainDisplayID()) ?? "main display")"
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        // Refresh the permission state so the menu is accurate even if it is
        // opened between health checks.
        checkTapHealth()
        menu.removeAllItems()

        let status = NSMenuItem(title: statusLine(), action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())

        if tap == nil {
            menu.addItem(item("Open Accessibility Settings…", #selector(openAccessibility)))
        }
        let move = item("Move Dock to Main Display Now", #selector(moveNow))
        // The push needs the same permission as the tap.
        move.isEnabled = tap != nil
        menu.addItem(move)

        let pause = item("Pause", #selector(togglePause))
        pause.state = paused ? .on : .off
        menu.addItem(pause)

        let login = item("Launch at Login", #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)

        menu.addItem(.separator())
        menu.addItem(item("About DockPin", #selector(showAbout)))
        menu.addItem(item("Quit DockPin", #selector(quit)))
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: "")
        menuItem.target = self
        return menuItem
    }

    @objc private func moveNow() { moveDockToMain(automatic: false) }

    @objc private func togglePause() {
        paused.toggle()
        if paused {
            // Do not let a retry sequence keep warping the cursor after the
            // user asks for it to stop.
            moveGeneration += 1
            pendingChecks.forEach { $0.cancel() }
            pendingChecks.removeAll()
            pendingRetry?.cancel()
            pendingRetry = nil
        } else {
            // A push that was in flight at pause time may still be finishing,
            // so look again after it has had a chance to clear.
            scheduleEvaluate(after: [0.5, 3.0], reason: "resume")
        }
        updateIcon()
        dpLog(paused ? "paused" : "resumed")
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Could not change the login item"
            alert.informativeText = "\(error.localizedDescription)\n\nYou can add DockPin manually in System Settings > General > Login Items & Extensions."
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }

    @objc private func openAccessibility() {
        // The old com.apple.preference.security link stops at the Privacy & Security page on newer macOS.
        if let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func showAbout() {
        let credits = NSMutableAttributedString(
            string: "Developed by Nicolas Boada\nTALKK Web & App Studio\n",
            attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.labelColor])
        credits.append(NSAttributedString(
            string: "talkk.com.au",
            attributes: [.font: NSFont.systemFont(ofSize: 11), .link: URL(string: "https://talkk.com.au")!]))
        let centered = NSMutableParagraphStyle()
        centered.alignment = .center
        credits.addAttribute(.paragraphStyle, value: centered, range: NSRange(location: 0, length: credits.length))

        // Accessory apps are never frontmost, so bring the panel forward.
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
    }

    @objc private func quit() { NSApp.terminate(nil) }
}

// MARK: - Self-test

private func selfTest() -> Never {
    func check(_ ok: Bool, _ what: String) {
        if !ok { print("self-test FAILED: \(what)"); exit(1) }
    }
    let main = CGRect(x: 0, y: 0, width: 2560, height: 1080)
    let builtIn = CGRect(x: 552, y: 1080, width: 1512, height: 982)

    let real = DockMovePlan.pushPositions(main: main, others: [builtIn])
    check(Array(real.prefix(5)) == [540, 500, 460, 2100, 420], "real layout first five: \(real.prefix(5))")
    check(!real.contains { $0 >= 552 && $0 < 2064 }, "no position under the built-in display")
    let covered = DockMovePlan.pushPositions(main: main, others: [CGRect(x: 0, y: 1080, width: 2560, height: 500)])
    check(covered.isEmpty, "fully covered bottom edge gives no positions")
    let open = DockMovePlan.pushPositions(main: main, others: [])
    check(open.first.map { abs($0 - main.midX) <= 40 } == true, "no display below starts near the middle")

    let t0 = Date()
    var b = MoveBudget(limit: 2, window: 10)
    check(b.wouldAllow(now: t0) && b.wouldAllow(now: t0), "wouldAllow does not record")
    check(b.allow(now: t0) && b.allow(now: t0.addingTimeInterval(1)), "first two moves allowed")
    check(!b.wouldAllow(now: t0.addingTimeInterval(2)), "wouldAllow false at the limit")
    check(!b.allow(now: t0.addingTimeInterval(2)), "third move refused")
    check(!b.allow(now: t0.addingTimeInterval(9.9)), "still refused inside the window")
    check(b.wouldAllow(now: t0.addingTimeInterval(10)), "oldest move expires after the window")
    check(b.allow(now: t0.addingTimeInterval(10)), "move allowed again after expiry")
    check(!b.wouldAllow(now: t0.addingTimeInterval(10.5)), "refused move was not recorded, expiry restored one slot only")

    check(DockMovePlan.retryDelay(afterAttempt: 0) == nil, "retryDelay below range")
    check(DockMovePlan.retryDelay(afterAttempt: 1) == 1.5, "retryDelay first")
    check(DockMovePlan.retryDelay(afterAttempt: 4) == 8.0, "retryDelay last")
    check(DockMovePlan.retryDelay(afterAttempt: 5) == nil, "retryDelay above range")

    let g = [builtIn]
    let limit = builtIn.maxY - edgeBuffer
    check(clampedPoint(CGPoint(x: 1000, y: 2060), guarded: g, all: [main, builtIn]) == CGPoint(x: 1000, y: limit), "bottom band is clamped")
    check(clampedPoint(CGPoint(x: 1000, y: builtIn.maxY + 1), guarded: g, all: [main, builtIn]) == CGPoint(x: 1000, y: limit), "edge row is clamped")
    check(clampedPoint(CGPoint(x: 1000, y: limit), guarded: g, all: [main, builtIn]) == nil, "point at the limit is left alone")
    check(clampedPoint(CGPoint(x: 1000, y: 2000), guarded: g, all: [main, builtIn]) == nil, "point above the band is left alone")
    let below = CGRect(x: 0, y: 2062, width: 3000, height: 800)
    check(clampedPoint(CGPoint(x: 1000, y: 2060), guarded: g, all: [main, builtIn, below]) == nil, "doorway is left alone")
    check(clampedPoint(CGPoint(x: 551.5, y: 2060), guarded: g, all: [main, builtIn]) == nil, "just left of the x range")
    check(clampedPoint(CGPoint(x: 2064, y: 2060), guarded: g, all: [main, builtIn]) == nil, "just right of the x range")
    check(clampedPoint(CGPoint(x: 552, y: 2060), guarded: g, all: [main, builtIn]) != nil, "left edge of the x range is inside")

    print("self-test passed")
    exit(0)
}

// MARK: - Entry point

if CommandLine.arguments.dropFirst().first == "--self-test" { selfTest() }

let app = NSApplication.shared
let delegate = DockPin()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
