import Cocoa

extension MissionControlCloseHandler {
    /// How often a window whose AX reads go unanswered — the window match or
    /// the close-button read — is probed again. A window with no AX
    /// counterpart at all would otherwise re-pay the lookup (including its
    /// window-list fallback) every tick for the whole Mission Control
    /// session, so the probes are spaced further and further apart. They
    /// never stop, because the silence may be the system's rather than the
    /// window's: during a Spaces transition inside Mission Control no app
    /// answers a window query for the better part of a second, which is long
    /// enough to write off every window on the desktop being switched to.
    struct AXRetry {
        var failures = 0
        var delay: TimeInterval = 0
        var nextProbe: TimeInterval = 0
    }

    /// How many consecutive unanswered reads a window gets at the full tick
    /// rate before its probes start being spaced out: enough for a busy app
    /// to recover without waiting.
    static let axRetryLimit = 3
    /// The first spacing, and the ceiling it doubles towards.
    static let axRetryDelay: TimeInterval = 0.5
    static let axRetryMaxDelay: TimeInterval = 4

    /// Records an unanswered classification read; past the first few
    /// consecutive ones the window's next probe is pushed out, and each
    /// further one pushes it out twice as far, so a window that never
    /// answers costs a probe every few seconds rather than one per tick.
    func noteAXFailure(_ wid: UInt32, at now: TimeInterval) {
        var retry = axRetries[wid] ?? AXRetry()
        retry.failures += 1
        if retry.failures >= Self.axRetryLimit {
            retry.delay = retry.delay == 0
                ? Self.axRetryDelay
                : min(retry.delay * 2, Self.axRetryMaxDelay)
            retry.nextProbe = now + retry.delay
        }
        axRetries[wid] = retry
    }

    /// Whether a window can be closed, answered once per Mission Control
    /// session and cached. False also covers "not yet known": a read that did
    /// not answer — the app busy, an AX timeout at the tick, a Spaces
    /// transition during which no app answers at all — leaves the window out
    /// of this tick and is retried on a later one, rather than being taken
    /// for a structural answer.
    func classify(wid: UInt32, pid: pid_t, own: Bool, at now: TimeInterval) -> Bool {
        if own {
            guard Self.ownWindow(wid)?.styleMask.contains(.closable) == true else {
                unclosableWIDs.insert(wid)
                return false
            }
            closableWIDs.insert(wid)
            return true
        }
        guard now >= (axRetries[wid]?.nextProbe ?? 0) else { return false }
        guard let axWin = KeyboardUtils.findAXWindow(pid: pid, windowID: wid) else {
            noteAXFailure(wid, at: now)
            return false
        }
        let (button, answered) = axCloseButtonRead(of: axWin)
        guard answered else {
            noteAXFailure(wid, at: now)
            return false
        }
        axRetries.removeValue(forKey: wid)
        guard let button, axIsEnabled(button) else {
            unclosableWIDs.insert(wid)
            return false
        }
        closableWIDs.insert(wid)
        return true
    }

    /// The app's own window carrying a given window number. SuperOpt's
    /// settings and About windows are ordinary closable windows, and Mission
    /// Control draws them like any other, but the Accessibility API is the
    /// wrong way to reach them: a process is not supported in addressing
    /// itself through it, and the request would be serviced on the very main
    /// thread that is blocked making it — the event tap's. AppKit answers
    /// directly, and `performClose` is what the window's own close button
    /// does, delegate veto and all. Every overlay this app puts on screen is
    /// borderless and above layer 0, so neither the layer filter nor the
    /// closable style mask lets one through as a target.
    static func ownWindow(_ wid: UInt32) -> NSWindow? {
        NSApp.windows.first { $0.windowNumber == Int(wid) }
    }

    /// The window's close button, and whether the read that produced it
    /// answered at all. A read error is distinct from "no close button":
    /// an app that is merely busy must not be cached as a structural
    /// answer for the whole session.
    func axCloseButtonRead(of window: AXUIElement) -> (
        button: AXUIElement?, answered: Bool
    ) {
        var ref: AnyObject?
        let error = AXUIElementCopyAttributeValue(
            window, kAXCloseButtonAttribute as CFString, &ref)
        if error == .success { return (ref.flatMap(KeyboardUtils.toAXElement), true) }
        if error == .noValue || error == .attributeUnsupported { return (nil, true) }
        return (nil, false)
    }

    func axIsEnabled(_ element: AXUIElement) -> Bool {
        var val: AnyObject?
        AXUIElementCopyAttributeValue(element, kAXEnabledAttribute as CFString, &val)
        return (val as? Bool) != false
    }
}
