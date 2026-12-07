import Cocoa

@MainActor
class MenuKeyHandler {
    private static let keyMenu: Int64 = 0x6E // Application/Menu key on PC keyboards

    /// How long the app is given to open its own menu before the fallback runs, and
    /// how often it is looked for in the meantime.
    private static let menuDeadline: TimeInterval = 0.25
    private static let menuPollInterval: TimeInterval = 0.025

    private var pendingTimer: Timer?

    func handleKeyDown(event: CGEvent) -> Bool {
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        guard keyCode == Self.keyMenu,
              !event.flags.contains(.maskCommand),
              !event.flags.contains(.maskControl),
              !event.flags.contains(.maskAlternate),
              !event.flags.contains(.maskShift)
        else { return false }
        // Held keys autorepeat, and each repeat would re-run the whole path:
        // a synthetic right-click pair plus a cursor warp back. Strobing the
        // menu open and closed and flickering the pointer is worse than
        // delivering the repeats, so they are consumed like the Apps key's.
        guard event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { return true }

        // The press is passed through: the contextual menu key on Apple's keyboards
        // carries this same key code, and the apps that act on it open a menu of
        // their own, positioned and populated the way they intend. Only when none
        // appears does the fallback below stand in for one.
        waitForAppMenu(clickPoint: event.location)
        return false
    }

    /// Abandons a fallback that has not fired yet, for the feature being turned off
    /// or the app being excluded — in-flight synthetic input is dropped rather than
    /// delivered, the middle-click paste's rule.
    func reset() {
        pendingTimer?.invalidate()
        pendingTimer = nil
    }

    /// Window IDs of the pop-up menus `pid` has on screen. A contextual menu is a
    /// window at `CGWindowLevelForKey(.popUpMenuWindow)` owned by the app that opened
    /// it (measured: TextEdit's, Finder's, Firefox's and Slack's each carry their own
    /// app as owner). Owner and level are the whole match, because both need no
    /// permission, while `kCGWindowName` needs Screen Recording, which this app never
    /// requests.
    ///
    /// Restricting to the one app matters: another app's menu left open from before
    /// can enter the list mid-wait — a Firefox menu did, while the press had gone to
    /// Slack — and read as this app's answer, which cancels the fallback and leaves
    /// the key doing nothing at all.
    private static func openMenuWindows(of pid: pid_t) -> Set<Int> {
        let level = Int(CGWindowLevelForKey(.popUpMenuWindow))
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return [] }
        return Set(list.compactMap { window in
            window[kCGWindowLayer as String] as? Int == level
                && window[kCGWindowOwnerPID as String] as? pid_t == pid
                ? window[kCGWindowNumber as String] as? Int : nil
        })
    }

    /// Watches for a menu the app opens itself, and runs the fallback if none comes.
    ///
    /// AppKit answers this key wherever the focused view has a menu, 45–51 ms after the
    /// press (86 ms for the first press of a session), so the deadline is long enough to
    /// cover an app that takes several times that and short enough not to be felt where
    /// nothing answers. The menus already up are subtracted, so one the user left open
    /// does not read as this key's answer.
    ///
    /// The timer runs in common modes because an app that does open a menu puts the run
    /// loop into menu tracking: a default-mode timer would not tick until the menu
    /// closed, and would then find no menu and right-click into an app the user had
    /// just dismissed a menu in.
    private func waitForAppMenu(clickPoint: CGPoint) {
        pendingTimer?.invalidate()
        // The press went to whichever app was frontmost, so that is the app whose
        // answer counts and the app the fallback click belongs to.
        guard let owner = NSWorkspace.shared.frontmostApplication?.processIdentifier
        else { return }
        let before = Self.openMenuWindows(of: owner)
        let started = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: Self.menuPollInterval, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                let opened = !Self.openMenuWindows(of: owner).subtracting(before).isEmpty
                let expired = ProcessInfo.processInfo.systemUptime - started >= Self.menuDeadline
                guard opened || expired else { return }
                timer.invalidate()
                if self.pendingTimer === timer { self.pendingTimer = nil }
                // A press the app answered needs nothing more. Neither does one
                // whose app is no longer frontmost: the click would land in
                // whatever replaced it, which is not where the key was pressed.
                guard !opened,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == owner
                else { return }
                self.showMenu(at: clickPoint)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pendingTimer = timer
    }

    /// The app gave no menu of its own, so one is right-clicked open: at the caret
    /// where the app reports one, and otherwise where the pointer was when the key
    /// was pressed, which is where AppKit puts the menu for this key too.
    ///
    /// There is no `kAXShowMenuAction` step between the two any more. It reported
    /// success and showed nothing in every Chromium app — the only apps still
    /// reaching here — which swallowed the press and was why the key did nothing in
    /// Slack. Everywhere it does work it is also redundant: an AppKit view exposes
    /// the action exactly when it has a `menu`, which is exactly when AppKit has
    /// already answered the key itself and this never runs.
    private func showMenu(at pointer: CGPoint) {
        // The caret click moves the pointer there, so it is handed the pointer's own
        // position to put it back afterwards. The pointer path never moves it.
        if let caret = caretScreenPoint(),
           postRightClick(at: caret, restoringCursorTo: pointer) { return }
        _ = postRightClick(at: pointer, restoringCursorTo: nil)
    }

    private func focusedElement() -> AXUIElement? {
        var focusedRef: AnyObject?
        guard AXUIElementCopyAttributeValue(
            KeyboardUtils.systemWide, kAXFocusedUIElementAttribute as CFString,
            &focusedRef) == .success
        else { return nil }
        return focusedRef.flatMap(KeyboardUtils.toAXElement)
    }

    /// Screen position of the insertion point in the focused text field.
    ///
    /// A click at the caret opens the menu where the text is being typed rather than
    /// wherever the pointer was left, which in a long field like Firefox's address bar
    /// is a very visible difference.
    ///
    /// Returns nil unless the selection is empty: for a non-empty selection the
    /// element reports the selection's bounding box rather than a caret, and clicking
    /// inside it would collapse the selection and drop Cut and Copy from the menu.
    /// Those take the pointer click instead, which at least lands outside the field
    /// when the pointer is elsewhere.
    private func caretScreenPoint() -> CGPoint? {
        guard let element = focusedElement() else { return nil }

        var rangeRef: AnyObject?
        guard AXUIElementCopyAttributeValue(
            element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
              let rangeValue = rangeRef.flatMap(KeyboardUtils.toAXValue)
        else { return nil }

        var range = CFRange()
        guard AXValueGetValue(rangeValue, .cfRange, &range), range.length == 0
        else { return nil }

        // Not every app implements this parameterized attribute — Electron apps such
        // as VS Code expose no focused element at all — so fall back when it fails.
        var boundsRef: AnyObject?
        guard AXUIElementCopyParameterizedAttributeValue(
            element, kAXBoundsForRangeParameterizedAttribute as CFString,
            rangeValue, &boundsRef) == .success,
              let boundsValue = boundsRef.flatMap(KeyboardUtils.toAXValue)
        else { return nil }

        var caret = CGRect.zero
        guard AXValueGetValue(boundsValue, .cgRect, &caret), caret.height > 0
        else { return nil }

        // AX reports screen coordinates with a top-left origin, the same space CGEvent
        // mouse locations use, so the rect needs no conversion. Aim at the middle of
        // the caret's line so the click lands in the text rather than on the field edge.
        let point = CGPoint(x: caret.minX, y: caret.midY)

        // Trust the caret only when it really sits in the field. Spotlight reports one
        // a full caret-height above its search field (field y 263..321, caret y
        // 233..264), so clicking there misses the field entirely. Apps that get this
        // wrong take the pointer click instead.
        guard let field = elementFrame(element) else { return nil }
        let overlap = caret.intersection(field)
        guard !overlap.isNull, overlap.height >= caret.height / 2, field.contains(point)
        else { return nil }
        return point
    }

    private func elementFrame(_ element: AXUIElement) -> CGRect? {
        var positionRef: AnyObject?
        var sizeRef: AnyObject?
        guard AXUIElementCopyAttributeValue(
            element, kAXPositionAttribute as CFString, &positionRef) == .success,
              AXUIElementCopyAttributeValue(
                element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let positionValue = positionRef.flatMap(KeyboardUtils.toAXValue),
              let sizeValue = sizeRef.flatMap(KeyboardUtils.toAXValue)
        else { return nil }

        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue, .cgPoint, &origin),
              AXValueGetValue(sizeValue, .cgSize, &size)
        else { return nil }
        return CGRect(origin: origin, size: size)
    }

    /// Clicking at the caret moves the pointer there, so put it back to make the key
    /// feel like a keyboard shortcut rather than a mouse gesture. The menu has to be
    /// up first: apps that position it from `NSEvent.mouseLocation` instead of the
    /// event's own location would otherwise open it wherever the pointer ended up.
    private static let cursorRestoreDelay: TimeInterval = 0.05

    private func postRightClick(at point: CGPoint, restoringCursorTo origin: CGPoint?) -> Bool {
        let src = CGEventSource(stateID: .hidSystemState)
        guard let mouseDown = CGEvent(mouseEventSource: src, mouseType: .rightMouseDown,
                                      mouseCursorPosition: point, mouseButton: .right),
              let mouseUp = CGEvent(mouseEventSource: src, mouseType: .rightMouseUp,
                                    mouseCursorPosition: point, mouseButton: .right)
        else { return false }
        // Tagged and flag-cleared like every other synthetic mouse event, so a
        // future right-mouse handler can tell them from real clicks — and so
        // they do not inherit whatever modifiers happen to be held.
        mouseDown.flags = []
        mouseUp.flags = []
        mouseDown.setIntegerValueField(.eventSourceUserData, value: KeyboardUtils.syntheticTag)
        mouseUp.setIntegerValueField(.eventSourceUserData, value: KeyboardUtils.syntheticTag)
        mouseDown.post(tap: .cgSessionEventTap)
        mouseUp.post(tap: .cgSessionEventTap)

        guard let origin, origin != point else { return true }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.cursorRestoreDelay) {
            // Warp rather than posting a mouse-moved event: the open menu would treat
            // a move as the pointer travelling back across it and change its highlight.
            CGWarpMouseCursorPosition(origin)
        }
        return true
    }
}
