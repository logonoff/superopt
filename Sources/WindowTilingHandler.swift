import Cocoa

@MainActor
class WindowTilingHandler {
    /// The last tiling chord whose first press found nothing to press, so its repeats
    /// can be passed through without searching the menus again. Only a miss is
    /// remembered — see the autorepeat comment below.
    private var lastMissedKey: Int64 = -1

    private static let tilingKeys: Set<Int64> = [0x7B, 0x7C, 0x7D, 0x7E]

    func handleKeyDown(event: CGEvent) -> Bool {
        let flags = event.flags
        guard flags.contains(.maskAlternate),
              !flags.contains(.maskCommand),
              !flags.contains(.maskControl),
              !flags.contains(.maskShift)
        else { return false }

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        guard Self.tilingKeys.contains(keyCode) else { return false }

        // Repeats of a chord whose first press found nothing to press are passed
        // through without searching again. That is the case worth skipping: the search
        // is an Accessibility walk of the frontmost app's menu bar, a match returns
        // early but a miss is exhaustive — every menu and submenu to depth 8, and
        // asking an unopened NSMenu for its children makes that app build and validate
        // it. ⌥← and ⌥→ are ordinary word navigation, held down in every text field,
        // so an app with no Move & Resize menu paid that whole miss on every repeat
        // with the event tap waiting on this thread.
        //
        // A press that did find its item is deliberately not remembered. Enabled state
        // flips under a hold — pressing Return to Previous Size is what disables it —
        // and answering later repeats from a latch would swallow them instead of
        // letting the app have them, which is the thing kAXEnabledAttribute is read to
        // avoid. Those repeats search again, as they always did.
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        if isRepeat && keyCode == lastMissedKey { return false }

        guard let app = NSWorkspace.shared.frontmostApplication else { return false }
        let pid = app.processIdentifier
        let consumed: Bool
        switch keyCode {
        case 0x7B: consumed = KeyboardUtils.pressTilingMenuItem(pid: pid, virtualKey: 0x7B)
        case 0x7C: consumed = KeyboardUtils.pressTilingMenuItem(pid: pid, virtualKey: 0x7C)
        case 0x7E: consumed = KeyboardUtils.pressTilingMenuItem(pid: pid, char: "F")
        case 0x7D: consumed = KeyboardUtils.pressTilingMenuItem(pid: pid, char: "R")
        default: return false
        }
        // A stale miss only ever passes a keystroke through, never swallows one, so it
        // needs no invalidation beyond this: the next press that lands clears it.
        lastMissedKey = consumed ? -1 : keyCode
        return consumed
    }
}
