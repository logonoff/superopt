// This file getting too long is unavoidable due to the large number of shortcuts
// swiftlint:disable file_length
import Cocoa

struct GnomeShortcutDef: Identifiable, Hashable {
    let id: String
    let label: String
    let fromKeys: String
    let toKeys: String
    let category: String
}

// GnomeShortcutHandler is strictly for 1:1 keyboard shortcut remappings — one input
// key combo maps to one output key combo. Features that involve state (FinderCutHandler),
// different event types (ScrollZoomHandler), AX manipulation (ZoomButtonHandler), or
// non-keyboard input (MiddleClickPasteHandler) belong in their own handler class with a
// switch toggle in Settings.
@MainActor
class GnomeShortcutHandler {
    // MARK: - Terminal detection

    private static let terminalPassthroughKeys: Set<Int64> = [
        0x00, // A - beginning of line
        0x08, // C - interrupt
        0x02, // D - EOF
        0x0E, // E - end of line
        0x25, // L - clear
        0x20, // U - delete to start of line
        0x0D, // W - delete previous word
        0x06, // Z - suspend
        0x33, // Delete - delete previous word
        0x75, // Forward Delete - delete next word
        0x7B, // Left arrow - move cursor left (including by character)
        0x7C // Right arrow - move cursor right (including by character)
    ]

    // Ctrl+Shift+key in terminal apps → Cmd+key (removes both Ctrl and Shift)
    private static let terminalShiftMap: [Int64: String] = [
        0x08: "termCopy",        // C
        0x09: "termPaste",       // V
        0x11: "termNewTab",      // T
        0x0D: "termCloseTab",    // W
        0x0C: "termCloseWindow" // Q
    ]

    // MARK: - Key code maps

    // Ctrl+Shift+key shortcuts with their own toggle (checked before base Ctrl+key)
    private static let ctrlShiftMap: [Int64: [String]] = [
        0x11: ["reopenTab"],                    // T
        0x23: ["commandPalette", "privateWindow"], // P
        0x28: ["deleteLine"],                   // K
        0x24: ["insertLineAbove"],              // Return
        0x2D: ["newWindow"],                    // N
        0x05: ["findPrev"],                     // G
        0x0B: ["bookmarksBar"]                  // B
    ]

    // Ctrl+key → Cmd+key (simple modifier swap)
    private static let ctrlToCmdMap: [Int64: [String]] = [
        0x00: ["selectAll"],       // A
        0x0B: ["bold"],            // B
        0x08: ["copy"],            // C
        0x02: ["duplicate", "bookmark"], // D
        0x0E: ["searchSelection"], // E
        0x03: ["find"],            // F
        0x05: ["findNext"],        // G
        0x22: ["italic"],          // I
        0x26: ["downloads"],       // J
        0x28: ["hyperlink"],       // K
        0x25: ["addressBar"],      // L
        0x2D: ["new"],             // N
        0x23: ["print"],           // P
        0x0C: ["quit"],            // Q
        0x0F: ["reload"],          // R
        0x01: ["save"],            // S
        0x11: ["newTab"],          // T
        0x20: ["underline", "viewSource"], // U
        0x09: ["paste"],           // V
        0x0D: ["closeTab"],        // W
        0x07: ["cut"],             // X
        0x06: ["undo"],            // Z
        0x18: ["zoomIn"],          // = (+)
        0x1B: ["zoomOut"],         // -
        0x1D: ["zoomReset"],       // 0
        0x2B: ["settings"],        // ,
        0x2C: ["toggleComment"],   // /
        0x1E: ["indent"],          // ]
        0x21: ["outdent"],         // [
        0x24: ["cmdEnter"]        // Return
    ]

    // MARK: - Key codes

    private static let keyY: Int64 = 0x10
    private static let keyZ: Int64 = 0x06
    private static let keyDelete: Int64 = 0x33
    private static let keyLeft: Int64 = 0x7B
    private static let keyRight: Int64 = 0x7C
    private static let keyUp: Int64 = 0x7E
    private static let keyDown: Int64 = 0x7D
    private static let keyF4: Int64 = 0x76
    private static let keyReturn: Int64 = 0x24
    private static let keyW: Int64 = 0x0D
    private static let keyQ: Int64 = 0x0C
    private static let keyF: Int64 = 0x03
    private static let keyI: Int64 = 0x22
    private static let keyForwardDelete: Int64 = 0x75
    private static let keyF2: Int64 = 0x78
    private static let keyF11: Int64 = 0x67
    private static let keyF12: Int64 = 0x6F
    private static let keyTab: Int64 = 0x30

    // MARK: - Runtime state

    private var disabledShortcuts: Set<String> = []

    // MARK: - Layout-aware matching

    // Letters are matched by the character the key types, not by key code:
    // codes are physical positions, and on QWERTZ/AZERTY the letters live at
    // different ones — matching German ⌃Z by code finds the handler's Y and
    // leaves undo and redo both dead. The character tables are derived from
    // the key-code tables through the fixed US positions, so the two
    // representations cannot drift apart.
    private static let ctrlToCmdByChar: [String: [String]] = deriveByChar(ctrlToCmdMap)
    private static let ctrlShiftByChar: [String: [String]] = deriveByChar(ctrlShiftMap)
    private static let terminalShiftByChar: [String: String] = {
        var byChar: [String: String] = [:]
        for (keyCode, id) in terminalShiftMap {
            if let char = KeyboardLayout.usCharacter(forKeyCode: keyCode),
               KeyboardLayout.isLetter(char) {
                byChar[char] = id
            }
        }
        return byChar
    }()
    private static let terminalPassthroughChars: Set<String> = Set(
        terminalPassthroughKeys.compactMap(KeyboardLayout.usCharacter(forKeyCode:)))

    private static func deriveByChar(_ map: [Int64: [String]]) -> [String: [String]] {
        var byChar: [String: [String]] = [:]
        for (keyCode, ids) in map {
            if let char = KeyboardLayout.usCharacter(forKeyCode: keyCode),
               KeyboardLayout.isLetter(char) {
                byChar[char] = ids
            }
        }
        return byChar
    }

    /// The shortcut ID for a single-id map (the terminal set), by typed
    /// character for letters and by key code otherwise.
    private static func terminalShiftID(for keyCode: Int64) -> String? {
        if let char = KeyboardLayout.character(forKeyCode: keyCode),
           KeyboardLayout.isLetter(char) {
            return terminalShiftByChar[char]
        }
        return terminalShiftMap[keyCode]
    }

    /// The shortcut IDs for a Ctrl-keyed chord: by typed character for
    /// letters, by key code for everything else (digits, punctuation,
    /// Return — positions stable across the layouts worth handling).
    private static func ctrlIDs(for keyCode: Int64, in byChar: [String: [String]],
                                fallback: [Int64: [String]]) -> [String]? {
        if let char = KeyboardLayout.character(forKeyCode: keyCode),
           KeyboardLayout.isLetter(char) {
            return byChar[char]
        }
        return fallback[keyCode]
    }

    init() { reloadSettings() }

    func reloadSettings() {
        disabledShortcuts = Set(
            UserDefaults.standard.stringArray(forKey: GnomeShortcutSettings.defaultsKey) ?? [])
    }

    private static let finderOnlyShortcuts: Set<String> = Set(
        allShortcuts.filter { $0.category == finder }.map(\.id))
    private static let terminalOnlyShortcuts: Set<String> = Set(
        allShortcuts.filter { $0.category == terminal }.map(\.id))
    private static let browserOnlyShortcuts: Set<String> = Set(
        allShortcuts.filter { $0.category == browsers }.map(\.id))
    private static let codeEditorOnlyShortcuts: Set<String> = Set(
        allShortcuts.filter { $0.category == codeEditor }.map(\.id))

    private func isEnabled(_ id: String) -> Bool {
        if disabledShortcuts.contains(id) { return false }
        if Self.finderOnlyShortcuts.contains(id) && !KeyboardUtils.isFinderApp() { return false }
        if Self.terminalOnlyShortcuts.contains(id) && !KeyboardUtils.isTerminalApp() { return false }
        if Self.browserOnlyShortcuts.contains(id) && !KeyboardUtils.isBrowserApp() { return false }
        if Self.codeEditorOnlyShortcuts.contains(id) && !KeyboardUtils.isCodeEditorApp() { return false }
        return true
    }

    private func remap(_ event: CGEvent, _ keyCode: Int64, flags: CGEventFlags,
                       remove: CGEventFlags = [], add: CGEventFlags = []) -> Bool {
        var newFlags = flags; newFlags.remove(remove); newFlags.insert(add)
        KeyboardUtils.rewriteEvent(event, keyCode: keyCode, flags: newFlags)
        return true
    }

}

// MARK: - Shortcut data

extension GnomeShortcutHandler {
    // genstrings requires literal NSLocalizedString calls — can't use a wrapper function
    static let general = NSLocalizedString("General", comment: "Shortcut category")
    static let file = NSLocalizedString("File", comment: "Shortcut category")
    static let view = NSLocalizedString("View", comment: "Shortcut category")
    static let textEditing = NSLocalizedString("Text Editing", comment: "Shortcut category")
    static let finder = NSLocalizedString("Finder", comment: "Shortcut category")
    static let tabsWindows = NSLocalizedString("Tabs & Windows", comment: "Shortcut category")
    static let browsers = NSLocalizedString("Browsers", comment: "Shortcut category")
    static let terminal = NSLocalizedString("Terminal", comment: "Shortcut category")
    static let codeEditor = NSLocalizedString("Code Editors", comment: "Shortcut category")

    static let categories = [general, file, view, textEditing, finder, tabsWindows, browsers, terminal, codeEditor]

    // Tabular data — each shortcut definition is one line for readability.
    // swiftlint:disable line_length
    static let allShortcuts: [GnomeShortcutDef] = [
        GnomeShortcutDef(id: "copy", label: NSLocalizedString("Copy", comment: "Shortcut name: copy the selection"), fromKeys: "⌃C", toKeys: "⌘C", category: general),
        GnomeShortcutDef(id: "cut", label: NSLocalizedString("Cut", comment: "Shortcut name: cut the selection"), fromKeys: "⌃X", toKeys: "⌘X", category: general),
        GnomeShortcutDef(id: "paste", label: NSLocalizedString("Paste", comment: "Shortcut name: paste the contents of the Clipboard"), fromKeys: "⌃V", toKeys: "⌘V", category: general),
        GnomeShortcutDef(id: "undo", label: NSLocalizedString("Undo", comment: "Shortcut name: undo the last change"), fromKeys: "⌃Z", toKeys: "⌘Z", category: general),
        GnomeShortcutDef(id: "redo", label: NSLocalizedString("Redo", comment: "Shortcut name: redo the undone change"), fromKeys: "⌃Y", toKeys: "⇧⌘Z", category: general),
        GnomeShortcutDef(id: "selectAll", label: NSLocalizedString("Select All", comment: "Shortcut name: select everything"), fromKeys: "⌃A", toKeys: "⌘A", category: general),
        GnomeShortcutDef(id: "find", label: NSLocalizedString("Find", comment: "Shortcut name: open the find field"), fromKeys: "⌃F", toKeys: "⌘F", category: general),
        GnomeShortcutDef(id: "findNext", label: NSLocalizedString("Find Next", comment: "Shortcut name: go to the next search result"), fromKeys: "⌃G", toKeys: "⌘G", category: general),
        GnomeShortcutDef(id: "findPrev", label: NSLocalizedString("Find Previous", comment: "Shortcut name: go to the previous search result"), fromKeys: "⌃⇧G", toKeys: "⇧⌘G", category: general),
        GnomeShortcutDef(id: "newWindow", label: NSLocalizedString("New Window", comment: "Shortcut name: open a new window"), fromKeys: "⌃⇧N", toKeys: "⇧⌘N", category: general),
        GnomeShortcutDef(id: "lockScreen", label: NSLocalizedString("Lock Screen", comment: "Shortcut name: lock the screen"), fromKeys: "⌥L", toKeys: "⌃⌘Q", category: general),
        GnomeShortcutDef(id: "cmdEnter", label: NSLocalizedString("Confirm", comment: "Shortcut name: confirm a dialog or submit a form"), fromKeys: "⌃↩", toKeys: "⌘↩", category: general),
        GnomeShortcutDef(id: "hyperlink", label: NSLocalizedString("Add Link", comment: "Shortcut name: turn the selected text into a link"), fromKeys: "⌃K", toKeys: "⌘K", category: general),

        GnomeShortcutDef(id: "new", label: NSLocalizedString("New", comment: "Shortcut name: create a new document"), fromKeys: "⌃N", toKeys: "⌘N", category: file),
        GnomeShortcutDef(id: "save", label: NSLocalizedString("Save", comment: "Shortcut name: save the document"), fromKeys: "⌃S", toKeys: "⌘S", category: file),
        GnomeShortcutDef(id: "print", label: NSLocalizedString("Print", comment: "Shortcut name: print the document"), fromKeys: "⌃P", toKeys: "⌘P", category: file),
        GnomeShortcutDef(id: "quit", label: NSLocalizedString("Quit", comment: "Shortcut name: quit the app"), fromKeys: "⌃Q", toKeys: "⌘Q", category: file),

        GnomeShortcutDef(id: "zoomIn", label: NSLocalizedString("Zoom In", comment: "Shortcut name: zoom in"), fromKeys: "⌃+", toKeys: "⌘+", category: view),
        GnomeShortcutDef(id: "zoomOut", label: NSLocalizedString("Zoom Out", comment: "Shortcut name: zoom out"), fromKeys: "⌃-", toKeys: "⌘-", category: view),
        GnomeShortcutDef(id: "zoomReset", label: NSLocalizedString("Actual Size", comment: "Shortcut name: return the zoom level to 100%"), fromKeys: "⌃0", toKeys: "⌘0", category: view),
        GnomeShortcutDef(id: "fullscreen", label: NSLocalizedString("Enter Full Screen", comment: "Shortcut name: put the window into full screen"), fromKeys: "F11", toKeys: "⌃⌘F", category: view),

        GnomeShortcutDef(id: "getInfo", label: NSLocalizedString("Get Info", comment: "Shortcut name: open the Finder info window for the selection"), fromKeys: "⌥↩", toKeys: "⌘I", category: finder),
        GnomeShortcutDef(id: "finderDelete", label: NSLocalizedString("Move to Trash", comment: "Shortcut name: move the selected items to the Trash"), fromKeys: "⌦", toKeys: "⌘⌫", category: finder),
        GnomeShortcutDef(id: "rename", label: NSLocalizedString("Rename", comment: "Shortcut name: rename the selected item"), fromKeys: "F2", toKeys: "↩", category: finder),

        GnomeShortcutDef(id: "bold", label: NSLocalizedString("Bold", comment: "Shortcut name: make the selected text bold"), fromKeys: "⌃B", toKeys: "⌘B", category: textEditing),
        GnomeShortcutDef(id: "italic", label: NSLocalizedString("Italic", comment: "Shortcut name: make the selected text italic"), fromKeys: "⌃I", toKeys: "⌘I", category: textEditing),
        GnomeShortcutDef(id: "underline", label: NSLocalizedString("Underline", comment: "Shortcut name: underline the selected text"), fromKeys: "⌃U", toKeys: "⌘U", category: textEditing),
        GnomeShortcutDef(id: "deleteWord", label: NSLocalizedString("Delete Word Left", comment: "Shortcut name: delete the word before the insertion point"), fromKeys: "⌃⌫", toKeys: "⌥⌫", category: textEditing),
        GnomeShortcutDef(id: "forwardDeleteWord", label: NSLocalizedString("Delete Word Right", comment: "Shortcut name: delete the word after the insertion point"), fromKeys: "⌃⌦", toKeys: "⌥⌦", category: textEditing),
        GnomeShortcutDef(id: "wordLeft", label: NSLocalizedString("Move Word Left", comment: "Shortcut name: move the insertion point one word to the left"), fromKeys: "⌃←", toKeys: "⌥←", category: textEditing),
        GnomeShortcutDef(id: "wordRight", label: NSLocalizedString("Move Word Right", comment: "Shortcut name: move the insertion point one word to the right"), fromKeys: "⌃→", toKeys: "⌥→", category: textEditing),
        GnomeShortcutDef(id: "selectWordLeft", label: NSLocalizedString("Select Word Left", comment: "Shortcut name: extend the selection one word to the left"), fromKeys: "⌃⇧←", toKeys: "⌥⇧←", category: textEditing),
        GnomeShortcutDef(id: "selectWordRight", label: NSLocalizedString("Select Word Right", comment: "Shortcut name: extend the selection one word to the right"), fromKeys: "⌃⇧→", toKeys: "⌥⇧→", category: textEditing),
        GnomeShortcutDef(id: "selectUp", label: NSLocalizedString("Extend Selection Up", comment: "Shortcut name: extend the selection one line up"), fromKeys: "⌃⇧↑", toKeys: "⇧↑", category: textEditing),
        GnomeShortcutDef(id: "selectDown", label: NSLocalizedString("Extend Selection Down", comment: "Shortcut name: extend the selection one line down"), fromKeys: "⌃⇧↓", toKeys: "⇧↓", category: textEditing),

        GnomeShortcutDef(id: "newTab", label: NSLocalizedString("New Tab", comment: "Shortcut name: open a new tab"), fromKeys: "⌃T", toKeys: "⌘T", category: tabsWindows),
        GnomeShortcutDef(id: "closeTab", label: NSLocalizedString("Close Tab", comment: "Shortcut name: close the current tab"), fromKeys: "⌃W", toKeys: "⌘W", category: tabsWindows),
        GnomeShortcutDef(id: "reopenTab", label: NSLocalizedString("Reopen Closed Tab", comment: "Shortcut name: reopen the tab that was closed last"), fromKeys: "⌃⇧T", toKeys: "⇧⌘T", category: tabsWindows),
        GnomeShortcutDef(id: "closeWindow", label: NSLocalizedString("Close Window", comment: "Shortcut name: close the current window"), fromKeys: "⌥F4", toKeys: "⌘W", category: tabsWindows),

        GnomeShortcutDef(id: "addressBar", label: NSLocalizedString("Focus Address Bar", comment: "Shortcut name: move keyboard focus to the browser's address bar"), fromKeys: "⌃L", toKeys: "⌘L", category: browsers),
        GnomeShortcutDef(id: "downloads", label: NSLocalizedString("Show Downloads", comment: "Shortcut name: show the browser's list of downloads"), fromKeys: "⌃J", toKeys: "⌘J", category: browsers),
        GnomeShortcutDef(id: "reload", label: NSLocalizedString("Reload", comment: "Shortcut name: reload the webpage"), fromKeys: "⌃R", toKeys: "⌘R", category: browsers),
        GnomeShortcutDef(id: "devTools", label: NSLocalizedString("Developer Tools", comment: "Shortcut name: open the browser's developer tools"), fromKeys: "⌃⇧I", toKeys: "⌥⌘I", category: browsers),
        GnomeShortcutDef(id: "devToolsF12", label: NSLocalizedString("Developer Tools", comment: "Shortcut name: open the browser's developer tools"), fromKeys: "F12", toKeys: "⌥⌘I", category: browsers),
        GnomeShortcutDef(id: "viewHistory", label: NSLocalizedString("Show History", comment: "Shortcut name: show the browsing history"), fromKeys: "⌃H", toKeys: "⌘Y", category: browsers),
        GnomeShortcutDef(id: "viewSource", label: NSLocalizedString("View Source", comment: "Shortcut name: view the webpage's HTML source"), fromKeys: "⌃U", toKeys: "⌘U", category: browsers),
        GnomeShortcutDef(id: "privateWindow", label: NSLocalizedString("New Private Window", comment: "Shortcut name: open a new private browsing window"), fromKeys: "⌃⇧P", toKeys: "⇧⌘P", category: browsers),
        GnomeShortcutDef(id: "bookmark", label: NSLocalizedString("Add Bookmark", comment: "Shortcut name: bookmark the current webpage"), fromKeys: "⌃D", toKeys: "⌘D", category: browsers),
        GnomeShortcutDef(id: "bookmarksBar", label: NSLocalizedString("Show or Hide Bookmarks Bar", comment: "Shortcut name: toggle the browser's bookmarks bar"), fromKeys: "⌃⇧B", toKeys: "⇧⌘B", category: browsers),
        GnomeShortcutDef(id: "clearData", label: NSLocalizedString("Clear Browsing Data", comment: "Shortcut name: clear the browsing history and other site data"), fromKeys: "⌃⇧⌦", toKeys: "⇧⌘⌫", category: browsers),

        GnomeShortcutDef(id: "termCopy", label: NSLocalizedString("Copy", comment: "Shortcut name: copy the selection"), fromKeys: "⌃⇧C", toKeys: "⌘C", category: terminal),
        GnomeShortcutDef(id: "termPaste", label: NSLocalizedString("Paste", comment: "Shortcut name: paste the contents of the Clipboard"), fromKeys: "⌃⇧V", toKeys: "⌘V", category: terminal),
        GnomeShortcutDef(id: "termCloseTab", label: NSLocalizedString("Close Tab", comment: "Shortcut name: close the current tab"), fromKeys: "⌃⇧W", toKeys: "⌘W", category: terminal),
        GnomeShortcutDef(id: "termCloseWindow", label: NSLocalizedString("Quit", comment: "Shortcut name: quit the app"), fromKeys: "⌃⇧Q", toKeys: "⌘Q", category: terminal),
        GnomeShortcutDef(id: "termNewTab", label: NSLocalizedString("New Tab", comment: "Shortcut name: open a new tab"), fromKeys: "⌃⇧T", toKeys: "⌘T", category: terminal),

        GnomeShortcutDef(id: "settings", label: NSLocalizedString("Settings", comment: "Shortcut name: open the app's own settings"), fromKeys: "⌃,", toKeys: "⌘,", category: codeEditor),
        GnomeShortcutDef(id: "toggleComment", label: NSLocalizedString("Comment or Uncomment", comment: "Shortcut name: comment out the selected lines of code, or uncomment them"), fromKeys: "⌃/", toKeys: "⌘/", category: codeEditor),
        GnomeShortcutDef(id: "indent", label: NSLocalizedString("Indent", comment: "Shortcut name: indent the selected lines"), fromKeys: "⌃]", toKeys: "⌘]", category: codeEditor),
        GnomeShortcutDef(id: "outdent", label: NSLocalizedString("Outdent", comment: "Shortcut name: remove one level of indentation from the selected lines"), fromKeys: "⌃[", toKeys: "⌘[", category: codeEditor),
        GnomeShortcutDef(id: "commandPalette", label: NSLocalizedString("Command Palette", comment: "Shortcut name: open the code editor's command palette"), fromKeys: "⌃⇧P", toKeys: "⇧⌘P", category: codeEditor),
        GnomeShortcutDef(id: "deleteLine", label: NSLocalizedString("Delete Line", comment: "Shortcut name: delete the line the insertion point is on"), fromKeys: "⌃⇧K", toKeys: "⇧⌘K", category: codeEditor),
        GnomeShortcutDef(id: "insertLineAbove", label: NSLocalizedString("Insert Line Above", comment: "Shortcut name: insert a blank line above the current one"), fromKeys: "⌃⇧↩", toKeys: "⇧⌘↩", category: codeEditor),
        GnomeShortcutDef(id: "duplicate", label: NSLocalizedString("Duplicate", comment: "Shortcut name: duplicate the current line or selection"), fromKeys: "⌃D", toKeys: "⌘D", category: codeEditor),
        GnomeShortcutDef(id: "searchSelection", label: NSLocalizedString("Use Selection for Find", comment: "Shortcut name: search for the selected text"), fromKeys: "⌃E", toKeys: "⌘E", category: codeEditor),
        GnomeShortcutDef(id: "findReplace", label: NSLocalizedString("Find and Replace", comment: "Shortcut name: open find and replace"), fromKeys: "⌃H", toKeys: "⌥⌘F", category: codeEditor),
        GnomeShortcutDef(id: "moveLineUp", label: NSLocalizedString("Move Line Up", comment: "Shortcut name: move the current line up one line"), fromKeys: "⌃⇧↑", toKeys: "⌥↑", category: codeEditor),
        GnomeShortcutDef(id: "moveLineDown", label: NSLocalizedString("Move Line Down", comment: "Shortcut name: move the current line down one line"), fromKeys: "⌃⇧↓", toKeys: "⌥↓", category: codeEditor)
    ]
    // swiftlint:enable line_length

    static func shortcuts(in category: String) -> [GnomeShortcutDef] {
        allShortcuts.filter { $0.category == category }
    }
}

// MARK: - Event handling

extension GnomeShortcutHandler {
    func handleKeyDown(event: CGEvent) -> Bool {
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags
        let hasControl = flags.contains(.maskControl)
        let hasOption = flags.contains(.maskAlternate)
        let hasShift = flags.contains(.maskShift)
        let hasCommand = flags.contains(.maskCommand)

        if hasCommand { return false }

        if hasControl && !hasOption {
            return handleCtrlKey(event: event, keyCode: keyCode, flags: flags, hasShift: hasShift,
                                 isTerminal: KeyboardUtils.isTerminalApp())
        }

        if hasOption && !hasControl {
            return handleAltKey(event: event, keyCode: keyCode, flags: flags, hasShift: hasShift)
        }

        if !hasControl && !hasOption && !hasCommand && !hasShift {
            return handleNoModifierKey(event: event, keyCode: keyCode, flags: flags)
        }

        return false
    }

    // MARK: - Ctrl+key remaps

    private func handleCtrlKey(event: CGEvent, keyCode: Int64, flags: CGEventFlags,
                               hasShift: Bool, isTerminal: Bool) -> Bool {
        // Terminal Ctrl+Shift shortcuts (must be checked before passthrough)
        if isTerminal && hasShift, let id = Self.terminalShiftID(for: keyCode) {
            // The chord belongs to the terminal set whether or not its
            // shortcut is on: disabling it restores passthrough rather than
            // falling through to the Tabs & Windows mapping of the same
            // chord (⌃⇧T would silently become Reopen Closed Tab).
            guard isEnabled(id) else { return false }
            return remap(event, keyCode, flags: flags, remove: [.maskControl, .maskShift], add: .maskCommand)
        }
        if isTerminal && Self.isTerminalPassthrough(keyCode) { return false }
        if keyCode == Self.keyTab { return false } // Ctrl+Tab already works on Mac

        // Special remaps (non-standard modifier swaps)
        if let result = handleCtrlSpecialKey(event: event, keyCode: keyCode, flags: flags, hasShift: hasShift) {
            return result
        }

        // Ctrl+Shift+key shortcuts (check before base Ctrl+key)
        if hasShift, let ids = Self.ctrlIDs(for: keyCode, in: Self.ctrlShiftByChar,
                                            fallback: Self.ctrlShiftMap) {
            guard ids.contains(where: { isEnabled($0) }) else { return false }
            return remap(event, keyCode, flags: flags, remove: .maskControl, add: .maskCommand)
        }

        // General Ctrl → Cmd swap
        if let ids = Self.ctrlIDs(for: keyCode, in: Self.ctrlToCmdByChar,
                                  fallback: Self.ctrlToCmdMap),
           ids.contains(where: { isEnabled($0) }) {
            return remap(event, keyCode, flags: flags, remove: .maskControl, add: .maskCommand)
        }
        return false
    }

    /// Plain control sequences the shell owns, matched by typed character for
    /// letters (layouts move them — a raw key-code match would pass the wrong
    /// chord through, German ⌃Y sitting on the code the US calls Z) and by key
    /// code for Delete and the arrows, whose positions are stable.
    private static func isTerminalPassthrough(_ keyCode: Int64) -> Bool {
        if let char = KeyboardLayout.character(forKeyCode: keyCode),
           KeyboardLayout.isLetter(char) {
            return terminalPassthroughChars.contains(char)
        }
        return terminalPassthroughKeys.contains(keyCode)
    }

    // Each branch has different modifier transforms — can't be reduced to a lookup table.
    // swiftlint:disable:next cyclomatic_complexity
    private func handleCtrlSpecialKey(
        event: CGEvent, keyCode: Int64, flags: CGEventFlags, hasShift: Bool
    ) -> Bool? {
        // Cross-key remaps are matched and emitted by typed character: the
        // input letter moves with the layout, and the output has to land on
        // the key that types the target letter under that same layout.
        if Self.types("y", keyCode: keyCode) && !hasShift && isEnabled("redo") { // Ctrl+Y → ⇧⌘Z
            return remap(event, Self.key(for: "z", usFallback: Self.keyZ), flags: flags,
                         remove: .maskControl, add: [.maskCommand, .maskShift])
        }
        if keyCode == Self.keyDelete && !hasShift && isEnabled("deleteWord") { // Ctrl+⌫ → ⌥⌫
            return remap(event, Self.keyDelete, flags: flags, remove: .maskControl, add: .maskAlternate)
        }
        if keyCode == Self.keyForwardDelete && !hasShift && isEnabled("forwardDeleteWord") { // Ctrl+⌦ → ⌥⌦
            return remap(event, Self.keyForwardDelete, flags: flags, remove: .maskControl, add: .maskAlternate)
        }
        if hasShift && keyCode == Self.keyForwardDelete && isEnabled("clearData") { // Ctrl+Shift+⌦ → ⇧⌘⌫
            // Not the plain modifier swap the ctrlShiftMap entries get: the browsers
            // bind Clear Browsing Data to Backspace, so the key changes too.
            return remap(event, Self.keyDelete, flags: flags, remove: .maskControl, add: [.maskCommand, .maskShift])
        }
        if hasShift && keyCode == Self.keyLeft && isEnabled("selectWordLeft") { // Ctrl+Shift+← → ⌥⇧←
            return remap(event, keyCode, flags: flags, remove: .maskControl, add: .maskAlternate)
        }
        if hasShift && keyCode == Self.keyRight && isEnabled("selectWordRight") { // Ctrl+Shift+→ → ⌥⇧→
            return remap(event, keyCode, flags: flags, remove: .maskControl, add: .maskAlternate)
        }
        if keyCode == Self.keyLeft && !hasShift && isEnabled("wordLeft") { // Ctrl+← → ⌥←
            return remap(event, keyCode, flags: flags, remove: .maskControl, add: .maskAlternate)
        }
        if keyCode == Self.keyRight && !hasShift && isEnabled("wordRight") { // Ctrl+→ → ⌥→
            return remap(event, keyCode, flags: flags, remove: .maskControl, add: .maskAlternate)
        }
        // Code editors own the chord: disabling Move Line there restores
        // passthrough rather than falling through to Text Editing's Select
        // Up/Down mapping of the same keys — the same rule the terminal
        // chords follow.
        if hasShift, let id = Self.moveLineID(for: keyCode),
           KeyboardUtils.isCodeEditorApp() {
            guard isEnabled(id) else { return false }
            return remap(event, keyCode, flags: flags,
                         remove: [.maskControl, .maskShift], add: .maskAlternate)
        }
        if hasShift && keyCode == Self.keyDown && isEnabled("selectDown") { // Ctrl+Shift+↓ → Shift+↓
            return remap(event, keyCode, flags: flags, remove: .maskControl)
        }
        if hasShift && keyCode == Self.keyUp && isEnabled("selectUp") { // Ctrl+Shift+↑ → Shift+↑
            return remap(event, keyCode, flags: flags, remove: .maskControl)
        }
        // Browsers own the chord: disabling Developer Tools restores
        // passthrough rather than falling through to Text Editing's italic
        // mapping (⌃⇧I would silently become ⇧⌘I) — the same rule the
        // terminal chords follow.
        if hasShift && Self.types("i", keyCode: keyCode) && KeyboardUtils.isBrowserApp() {
            guard isEnabled("devTools") else { return false }
            return remap(event, Self.key(for: "i", usFallback: Self.keyI), flags: flags,
                         remove: [.maskControl, .maskShift],
                         add: [.maskCommand, .maskAlternate])
        }
        if Self.types("h", keyCode: keyCode) && !hasShift { // Ctrl+H → ⌥⌘F or ⌘Y
            return ctrlHReplacement(event: event, flags: flags)
        }
        return nil
    }

    /// The Move Line shortcut a ⌃⇧ arrow chord maps to, nil for any other key.
    private static func moveLineID(for keyCode: Int64) -> String? {
        if keyCode == keyUp { return "moveLineUp" }
        if keyCode == keyDown { return "moveLineDown" }
        return nil
    }

    /// Ctrl+H is Find and Replace in code editors and View History in browsers.
    private func ctrlHReplacement(event: CGEvent, flags: CGEventFlags) -> Bool? {
        if isEnabled("findReplace") {
            return remap(event, Self.key(for: "f", usFallback: Self.keyF), flags: flags,
                         remove: .maskControl, add: [.maskCommand, .maskAlternate])
        }
        if isEnabled("viewHistory") {
            return remap(event, Self.key(for: "y", usFallback: Self.keyY), flags: flags,
                         remove: .maskControl, add: .maskCommand)
        }
        return nil
    }

    /// Whether the key at `keyCode` is the one that types `char` — or, on a
    /// layout whose keys type no ASCII letters (Cyrillic, Greek, Korean),
    /// the key that is `char` on a US keyboard: the old positional match
    /// worked there, because macOS resolves ⌘-key-equivalents through an
    /// ASCII-capable layout whatever the selected one types.
    private static func types(_ char: String, keyCode: Int64) -> Bool {
        let typed = KeyboardLayout.character(forKeyCode: keyCode)
        if typed == char { return true }
        guard let typed, KeyboardLayout.isLetter(typed) else {
            return KeyboardLayout.usCharacter(forKeyCode: keyCode) == char
        }
        return false
    }

    /// The key that types `char` under the current layout, or its US position
    /// when no layout can be read.
    private static func key(for char: String, usFallback: Int64) -> Int64 {
        KeyboardLayout.keyCode(forCharacter: char) ?? usFallback
    }

    // MARK: - Alt (Option) shortcuts

    private func handleAltKey(event: CGEvent, keyCode: Int64, flags: CGEventFlags, hasShift: Bool) -> Bool {
        if keyCode == Self.keyF4 && !hasShift && isEnabled("closeWindow") { // Alt+F4 → ⌘W
            return remap(event, Self.key(for: "w", usFallback: Self.keyW), flags: flags,
                         remove: .maskAlternate, add: .maskCommand)
        }
        if keyCode == Self.keyReturn && !hasShift && isEnabled("getInfo") { // Alt+Enter → ⌘I
            return remap(event, Self.key(for: "i", usFallback: Self.keyI), flags: flags,
                         remove: .maskAlternate, add: .maskCommand)
        }
        if Self.types("l", keyCode: keyCode) && !hasShift && isEnabled("lockScreen") { // Alt+L → ⌃⌘Q
            return remap(event, Self.key(for: "q", usFallback: Self.keyQ), flags: flags,
                         remove: .maskAlternate, add: [.maskCommand, .maskControl])
        }
        return false
    }

    // MARK: - No-modifier shortcuts

    private func handleNoModifierKey(event: CGEvent, keyCode: Int64, flags: CGEventFlags) -> Bool {
        if keyCode == Self.keyForwardDelete // ⌦ → ⌘⌫ (Move to Trash)
            && isEnabled("finderDelete") && !KeyboardUtils.isFocusedOnTextField() {
            return remap(event, Self.keyDelete, flags: flags, add: .maskCommand)
        }
        if keyCode == Self.keyF2 // F2 → Return (Rename)
            && isEnabled("rename") && !KeyboardUtils.isFocusedOnTextField() {
            return remap(event, Self.keyReturn, flags: flags, add: [])
        }
        if keyCode == Self.keyF11 && isEnabled("fullscreen") { // F11 → ⌃⌘F
            return remap(event, Self.key(for: "f", usFallback: Self.keyF), flags: flags,
                         add: [.maskCommand, .maskControl])
        }
        if keyCode == Self.keyF12 && isEnabled("devToolsF12") { // F12 → ⌥⌘I
            return remap(event, Self.key(for: "i", usFallback: Self.keyI), flags: flags,
                         add: [.maskCommand, .maskAlternate])
        }
        return false
    }
}
