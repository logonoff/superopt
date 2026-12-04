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
