import Cocoa

private let skylight = dlopen(nil, RTLD_LAZY)
@MainActor
class MissionControlCloseHandler {
    private typealias MainConnFn = @convention(c) () -> Int32
    private typealias ScreenRectFn = @convention(c) (Int32, UInt32, UnsafeMutablePointer<CGRect>) -> Int32
    private let cid: Int32
    private let getScreenRect: ScreenRectFn

    private let monitor: MissionControlMonitor
    private var enabled = false
    private var overlay: CloseOverlay?
    private var hoveredWID: UInt32 = 0
    private var buttonHovered = false
    private var positionTimer: Timer?
    private var lastOverlayOrigin = NSPoint.zero
    private var lastThumbnailMotion: TimeInterval = 0

    private struct WindowEntry {
        let wid: UInt32
        let pid: pid_t
        let rect: CGRect
    }

    private var windowRects: [WindowEntry] = []
    /// One compositor read per window per tick. `updateHover`'s two passes and
    /// `updateOverlay` all ask about the same thumbnails within a tick, and each read is
    /// a synchronous round trip to the window server — `CGSGetScreenRectForWindow`
    /// rendezvouses with the server's CA transaction, which is slowest exactly while
    /// Mission Control is animating. Cleared by every entry point, so nothing outlives
    /// the tick that filled it.
    private var liveRects: [UInt32: CGRect] = [:]
    /// True while the follow tick is re-arming itself: `positionTimer` is nil for the
    /// duration of each tick, so it cannot answer "are we following?" on its own.
    private var following = false
    private var unclosableWIDs: Set<UInt32> = []
    private var closableWIDs: Set<UInt32> = []
    /// Consecutive unanswered AX reads per window — the window match or the
    /// close-button read — bounding the retry of a transient failure: a
    /// window with no AX counterpart at all would otherwise re-pay the
    /// lookup (including its window-list fallback) every tick for the whole
    /// Mission Control session.
    private var axFailureCounts: [UInt32: Int] = [:]

    private static let buttonSize: CGFloat = 26
    private static let hitPadding: CGFloat = 9
    /// After this many consecutive unanswered reads a window is treated as
    /// unclosable: enough ticks for a busy app to recover, few enough that
    /// a structural miss costs a fixed number of probes.
    private static let axRetryLimit = 3
    /// How far from a cached thumbnail rect the pointer may sit before the
    /// live read is skipped: the cache lags a moving thumbnail by whatever
    /// it travelled since the last 4 Hz refresh, so this is deliberately
    /// much wider than the button's hit padding.
    private static let hoverPrefilter: CGFloat = 150

    init?(monitor: MissionControlMonitor) {
        self.monitor = monitor
        // Private: CGSGetScreenRectForWindow returns the on-screen compositor bounds
        // of a window (the scaled thumbnail position during Mission Control).
        // CGWindowListCopyWindowInfo only reports logical frames, which don't update
        // during MC's scaling transform — no public API exposes compositor geometry.
        guard let cidPtr = dlsym(skylight, "CGSMainConnectionID"),
              let srPtr = dlsym(skylight, "CGSGetScreenRectForWindow")
        else { return nil }
        cid = unsafeBitCast(cidPtr, to: MainConnFn.self)()
        getScreenRect = unsafeBitCast(srPtr, to: ScreenRectFn.self)
    }

    func start() {
        enabled = true
        DisplayRefreshRate.startTracking()
    }

    func stop() {
        enabled = false; deactivateMC()
    }

    /// Share the monitor's ticks for stationary-pointer hover and stable thumbnails.
    func missionControlDidTick(_ windowList: [[String: Any]]) {
        guard enabled else { return }
        liveRects.removeAll(keepingCapacity: true)
        refreshWindowRects(from: windowList)
        // Dropped again before anything is drawn from it. refreshWindowRects interleaves
        // its reads with Accessibility round trips — on the first tick of a session it
        // classifies every window, measured at 15-48 ms — so by the time the hover
        // search runs, the rect read for an early window is that much out of date, and
        // the button would be drawn where the thumbnail was rather than where the click
        // path will look for it. Only the handful the prefilter admits are re-read.
        liveRects.removeAll(keepingCapacity: true)
        if !following { updatePosition() }
    }

    private func followThumbnail() {
        lastThumbnailMotion = ProcessInfo.processInfo.systemUptime
        guard !following else { return }
        following = true
        scheduleFollowTick(after: DisplayRefreshRate.frameInterval)
    }

    /// Re-armed at the end of each tick rather than repeating on a fixed interval, and
    /// never sooner than the last tick took. A repeating frame-rate timer fires again
    /// the moment a slow tick returns, so while the window server is slow to answer —
    /// which is while thumbnails are moving, exactly when this timer runs — the tick
    /// can have the main thread end to end. The event tap runs on that thread and waits
    /// out whatever blocks it, so yielding at least as long as the work took keeps the
    /// follow to half the thread at worst, degrading to whatever the server can
    /// sustain and returning to the frame rate once reads are cheap again.
    private func scheduleFollowTick(after delay: TimeInterval) {
        positionTimer?.invalidate()
        positionTimer = Timer.scheduledTimer(
            withTimeInterval: delay, repeats: false
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.following else { return }
                self.positionTimer = nil
                let started = ProcessInfo.processInfo.systemUptime
                self.liveRects.removeAll(keepingCapacity: true)
                self.updatePosition()
                let now = ProcessInfo.processInfo.systemUptime
                // updatePosition stops the follow itself once nothing is hovered or the
                // thumbnail's rect stops reading — a closed Mission Control ends it so.
                guard self.following, now - self.lastThumbnailMotion < 2 else {
                    return self.stopTimer()
                }
                self.scheduleFollowTick(
                    after: max(DisplayRefreshRate.frameInterval, now - started))
            }
        }
    }

    private func updatePosition() {
        guard monitor.isActive else { return }
        _ = updateHover(at: CGEvent(source: nil)?.location ?? .zero)
        updateOverlay()
    }

    private func stopTimer() {
        following = false
        positionTimer?.invalidate()
        positionTimer = nil
    }

    /// The window's compositor rect, read at most once per tick. Nil when the read did
    /// not answer. Only an answer is memoised: a failure is left for the next caller in
    /// the same tick to retry, so `hoverRect`'s cached-rect fallback and `updateOverlay`
    /// still take an independent read each and one flaky read cannot drop the button.
    private func liveRect(of wid: UInt32) -> CGRect? {
        if let cached = liveRects[wid] { return cached }
        var rect = CGRect.zero
        guard getScreenRect(cid, wid, &rect) == 0 else { return nil }
        liveRects[wid] = rect
        return rect
    }

    private func closeButtonCGRect(for windowRect: CGRect) -> CGRect {
        let half = Self.buttonSize / 2
        return CGRect(
            x: windowRect.maxX - half, y: windowRect.origin.y - half,
            width: Self.buttonSize, height: Self.buttonSize)
    }

    private func hitTestCGRect(for windowRect: CGRect) -> CGRect {
        closeButtonCGRect(for: windowRect).insetBy(
            dx: -Self.hitPadding, dy: -Self.hitPadding)
    }

    // MARK: - Event tap hooks

    func handleClick(event: CGEvent) -> Bool {
        // `hoveredWID` is only ever set while Mission Control was up, so with
        // nothing hovered there is nothing to do — and this runs for every
        // click in every app, so the walk below is not paid there.
        let wid = hoveredWID
        guard wid != 0 else { return false }
        // A fresh walk rather than the `isActive` flag: it stays true through
        // the close animation, and a click in that window would otherwise
        // close a very real window from where a thumbnail used to be.
        guard monitor.check() else { return false }
        let loc = event.location
        guard let entry = windowRects.first(where: { $0.wid == wid })
        else { return false }
        // The visible button tracks the live compositor rect at the display's
        // refresh rate while `windowRects` refreshes at the monitor's 4 Hz,
        // so the hit test runs against where the button is drawn. The same
        // size floor as the overlay: no button is drawn below it, so no
        // click is consumed there either.
        liveRects.removeAll(keepingCapacity: true)
        guard let live = liveRect(of: entry.wid),
              live.width > 60, live.height > 60,
              hitTestCGRect(for: live).contains(loc)
        else { return false }
        closeWindow(pid: entry.pid, windowID: entry.wid)
        return true
    }

    @discardableResult
    func handleMouseMoved(event: CGEvent) -> Bool {
        guard enabled, !KeyboardUtils.isSynthetic(event) else { return false }
        let loc = event.location

        // A mouse move is how Mission Control opened by a trackpad swipe — which
        // fires no trigger — gets noticed.
        monitor.checkIfDue()
        guard monitor.isActive else { return false }
        liveRects.removeAll(keepingCapacity: true)
        if updateHover(at: loc) { updateOverlay() }
        return false
    }

    private func updateHover(at loc: CGPoint) -> Bool {
        // Live compositor rects, not the 4 Hz-cached ones: the click path
        // tests the live rect, so the drawn affordance has to agree with it
        // while thumbnails move. The cached rect pre-filters, generously —
        // the cache lags a moving thumbnail by whatever it travelled since
        // the last 4 Hz refresh, so a tight margin would drop hover exactly
        // during animations — and the live read is still only paid for
        // entries the pointer is plausibly on.
        //
        // Two passes: a thumbnail the pointer is on outranks a neighbouring
        // button's padding band, which reaches past its own thumbnail's
        // corner and could otherwise steal a pointer sitting on the
        // neighbour. Only with no thumbnail under the pointer does the band
        // count — the button's outer half, which the click path tests too.
        func near(_ entry: WindowEntry) -> Bool {
            entry.rect.insetBy(dx: -Self.hoverPrefilter, dy: -Self.hoverPrefilter).contains(loc)
        }
        var matchedRect = CGRect.zero
        let hitWID = windowRects.first(where: { entry in
            guard near(entry) else { return false }
            let rect = hoverRect(for: entry)
            guard rect.contains(loc) else { return false }
            matchedRect = rect
            return true
        })?.wid ?? windowRects.first(where: { entry in
            guard near(entry) else { return false }
            let rect = hoverRect(for: entry)
            guard hitTestCGRect(for: rect).contains(loc) else { return false }
            matchedRect = rect
            return true
        })?.wid ?? 0
        var overButton = false
        if hitWID != 0 {
            overButton = hitTestCGRect(for: matchedRect).contains(loc)
        }
        let changed = hitWID != hoveredWID || overButton != buttonHovered
        if hitWID == 0 {
            stopTimer()
        } else if hitWID != hoveredWID {
            followThumbnail()
        }
        hoveredWID = hitWID
        buttonHovered = overButton
        return changed
    }

    /// Where a window's thumbnail is right now: the live compositor rect
    /// under the same size floor as everything that draws or consumes the
    /// button, falling back to the cached one only when the live read fails.
    /// Zero when neither qualifies — no button is drawn there, so nothing is
    /// hovered either.
    private func hoverRect(for entry: WindowEntry) -> CGRect {
        if let live = liveRect(of: entry.wid), live.width > 60, live.height > 60 {
            return live
        }
        return (entry.rect.width > 60 && entry.rect.height > 60) ? entry.rect : .zero
    }

    func deactivateMC() {
        hoveredWID = 0; buttonHovered = false
        hideOverlay()
        windowRects.removeAll()
        unclosableWIDs.removeAll(); closableWIDs.removeAll()
        axFailureCounts.removeAll()
        liveRects.removeAll()
        stopTimer()
    }

    /// Records an unanswered classification read; after enough consecutive
    /// ones the window is given up on for the session, so a structural miss
    /// costs a fixed number of probes.
    private func noteAXFailure(_ wid: UInt32) {
        let failures = (axFailureCounts[wid] ?? 0) + 1
        axFailureCounts[wid] = failures
        if failures >= Self.axRetryLimit {
            unclosableWIDs.insert(wid)
            axFailureCounts.removeValue(forKey: wid)
        }
    }

    private func refreshWindowRects(from windowList: [[String: Any]]) {
        let myPID = ProcessInfo.processInfo.processIdentifier
        var rects: [WindowEntry] = []
        for info in windowList {
            guard let wid = info[kCGWindowNumber as String] as? UInt32,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  pid != myPID, !unclosableWIDs.contains(wid)
            else { continue }
            guard let screenRect = liveRect(of: wid),
                  screenRect.width > 60, screenRect.height > 60 else { continue }
            if !closableWIDs.contains(wid) {
                // A read that did not answer — the app busy, an AX timeout
                // at the tick — is retried on later ticks rather than cached
                // as a structural answer, and bounded so a window with no AX
                // counterpart at all costs a fixed number of probes.
                guard let axWin = KeyboardUtils.findAXWindow(pid: pid, windowID: wid) else {
                    noteAXFailure(wid)
                    continue
                }
                let (btn, answered) = axCloseButtonRead(of: axWin)
                guard answered else {
                    noteAXFailure(wid)
                    continue
                }
                axFailureCounts.removeValue(forKey: wid)
                if let btn, axIsEnabled(btn) {
                    closableWIDs.insert(wid)
                } else {
                    unclosableWIDs.insert(wid)
                    continue
                }
            }
            rects.append(WindowEntry(wid: wid, pid: pid, rect: screenRect))
        }
        windowRects = rects
    }

    // MARK: - Overlay

    private func updateOverlay() {
        guard hoveredWID != 0 else { hideOverlay(); return }
        guard let rect = liveRect(of: hoveredWID), rect.width > 60, rect.height > 60
        else { stopTimer(); hideOverlay(); return }
        let cgBtn = closeButtonCGRect(for: rect)
        let origin = KeyboardUtils.cgRectToNS(cgBtn).origin
        let moved = abs(origin.x - lastOverlayOrigin.x) > 0.5
            || abs(origin.y - lastOverlayOrigin.y) > 0.5
        lastOverlayOrigin = origin

        if let existing = overlay {
            if moved { followThumbnail() }
            existing.reposition(origin: origin)
            existing.setState(hovered: buttonHovered)
        } else {
            overlay = CloseOverlay(
                origin: origin, size: Self.buttonSize, hovered: buttonHovered)
            followThumbnail()
        }
    }

    private func hideOverlay() { overlay?.close(); overlay = nil }
}

// MARK: - AX helpers

extension MissionControlCloseHandler {
    /// The window's close button, and whether the read that produced it
    /// answered at all. A read error is distinct from "no close button":
    /// an app that is merely busy must not be cached as a structural
    /// answer for the whole session.
    fileprivate func axCloseButtonRead(of window: AXUIElement) -> (
        button: AXUIElement?, answered: Bool
    ) {
        var ref: AnyObject?
        let error = AXUIElementCopyAttributeValue(
            window, kAXCloseButtonAttribute as CFString, &ref)
        if error == .success { return (ref.flatMap(KeyboardUtils.toAXElement), true) }
        if error == .noValue || error == .attributeUnsupported { return (nil, true) }
        return (nil, false)
    }

    fileprivate func closeWindow(pid: pid_t, windowID: UInt32) {
        guard let win = KeyboardUtils.findAXWindow(pid: pid, windowID: windowID),
              let btn = axCloseButtonRead(of: win).button else { return }
        AXUIElementPerformAction(btn, kAXPressAction as CFString)
        hoveredWID = 0; hideOverlay()
        closableWIDs.remove(windowID)
        windowRects.removeAll(where: { $0.wid == windowID })
    }

    fileprivate func axIsEnabled(_ element: AXUIElement) -> Bool {
        var val: AnyObject?
        AXUIElementCopyAttributeValue(element, kAXEnabledAttribute as CFString, &val)
        return (val as? Bool) != false
    }
}
