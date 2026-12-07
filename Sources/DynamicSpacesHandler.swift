import Cocoa

/// Reconciles each visible Mission Control strip one desktop at a time.
@MainActor
final class DynamicSpacesHandler {
    enum Action: Equatable {
        case add
        case remove(UInt64)
    }

    /// What a desktop holds. A desktop is vacant two ways, and the two are not
    /// reclaimed in the same order. `empty` holds nothing. `windowlessApp` is the
    /// home of a running app with no window open: the window server keeps the app's
    /// window on the desktop it was closed or hidden on, so the app opens its next
    /// window there. Removing such a desktop loses that, so it goes last.
    enum Occupancy {
        case occupied
        case empty
        case windowlessApp

        var isVacant: Bool { self != .occupied }
    }

    private struct Proposal: Equatable {
        let order: [UInt64]
        let current: UInt64
        let action: Action
    }

    /// A snapshot costs the event tap's own thread a window list walk and four window
    /// server round trips per desktop — 4.0 ms median, 6.7 ms worst with Mission
    /// Control steady, and ~40 ms for the one pass that lands inside its opening
    /// transition (measured, sampled 250 ms apart; a tight loop reads about seven
    /// times cheaper than that and is not the figure to pace against). A settled
    /// strip is therefore sampled no faster than the monitor already ticks.
    private static let settledInterval: TimeInterval = 0.24
    /// While the strip still has something outstanding it is worth looking sooner.
    /// Nothing here is frame-driven — the window server reports a desktop added or
    /// removed 7 ms after the press, and the press itself returns in 0.1 ms
    /// (measured) — so the rate answers to what a pass costs rather than to any
    /// display's refresh rate: 2.5× the worst transition pass, 15× the worst settled
    /// one, which holds this to a few per cent of the thread the event tap runs on.
    private static let changingInterval: TimeInterval = 0.1

    private var previous: [String: Proposal] = [:]
    private var submittedOrder: [String: [UInt64]] = [:]
    private var queued: DispatchWorkItem?
    private var followUp: Timer?
    private var nextCheck: TimeInterval = 0

    func reset() {
        queued?.cancel()
        queued = nil
        followUp?.invalidate()
        followUp = nil
        nextCheck = 0
        previous.removeAll()
        submittedOrder.removeAll()
    }

    /// The monitor can discover Mission Control inside the event tap and can tick
    /// at display refresh rate. Keep AX requests out of the tap and pace snapshots.
    func scheduleCheck() {
        let now = ProcessInfo.processInfo.systemUptime
        guard queued == nil, now >= nextCheck else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            queued = nil
            reconcile()
        }
        queued = work
        DispatchQueue.main.async(execute: work)
    }

    /// Two readings have to agree before anything is pressed, and the strip changes
    /// again under every press, so each desktop reclaimed costs two more snapshots.
    /// Keep taking them at the faster rate until there is nothing outstanding.
    private func pace(outstanding: Bool) {
        nextCheck = ProcessInfo.processInfo.systemUptime + Self.settledInterval
        guard outstanding else {
            followUp?.invalidate()
            followUp = nil
            return
        }
        guard followUp == nil else { return }
        followUp = Timer.scheduledTimer(
            withTimeInterval: Self.changingInterval, repeats: true
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconcile() }
        }
    }

    /// GNOME keeps two workspaces however empty the session is.
    private static let minimumDesktops = 2

    /// One step toward the layout GNOME's dynamic workspaces settle on in a single
    /// pass: a vacant desktop at the end of the strip, at least `minimumDesktops` of
    /// them, the active desktop kept whether or not it is vacant, and every other
    /// vacant desktop reclaimed. A desktop is added before any is removed.
    ///
    /// Only type 0 is a desktop. A full-screen or Split View Space (type 4) has no
    /// counterpart under GNOME: it is not a workspace, it is passed over when reading
    /// the strip, and it is never selected for removal. A missing occupancy reading
    /// is unknown, so it cannot justify an action.
    static func action(for display: ManagedDisplay, occupancy: [UInt64: Occupancy]) -> Action? {
        guard display.spaceTypes.count == display.spaceIDs.count,
              display.spaceTypes.allSatisfy({ $0 == 0 || $0 == 4 }),
              display.spaceIDs.indices.contains(display.currentIndex) else { return nil }
        let desktops = zip(display.spaceIDs, display.spaceTypes).filter { $0.1 == 0 }.map(\.0)
        // A strip of nothing but full-screen Spaces is not a session with no
        // workspaces, which is all the minimum above speaks to. Leave it alone.
        guard let last = desktops.last else { return nil }
        if occupancy[last] == .occupied { return .add }
        if desktops.count < minimumDesktops { return .add }
        // The spare is the *first* desktop of the vacant run trailing the last
        // occupied one, so a vacant desktop further left is reclaimed rather than
        // kept. Which member of that run survives moves nothing,
        // which is the room left for preferring a windowless app's home over an empty
        // desktop. A desktop that did not answer cannot be shown to be in the run, so
        // it bounds the run the way an occupied one does.
        let held = desktops.lastIndex { occupancy[$0]?.isVacant != true }
        let trailing = desktops[(held.map { $0 + 1 } ?? 0)...]
        guard desktops.count > minimumDesktops, let first = trailing.first else { return nil }
        // The active desktop is kept as well, and unlike the spare it is kept where
        // it is rather than standing in for it. When the active desktop is itself in
        // the run, the two are separate survivors only while the spare stays to its
        // left — choose further right and the run collapses onto the active desktop
        // as the rest go, a desktop short. Left of it, and off the run entirely, the
        // choice is free.
        let active = display.spaceIDs[display.currentIndex]
        let candidates: ArraySlice<UInt64>
        if let position = trailing.firstIndex(of: active) {
            candidates = position == trailing.startIndex ? trailing.prefix(1) : trailing[..<position]
        } else {
            candidates = trailing
        }
        let spare = candidates.first { occupancy[$0] == .windowlessApp } ?? first
        let removable = desktops.filter {
            $0 != spare && $0 != active && occupancy[$0]?.isVacant == true
        }
        // Order among the doomed changes nothing about where the strip ends up, so a
        // windowless app's home goes last here too, and the right-most goes first.
        return (removable.last { occupancy[$0] == .empty } ?? removable.last).map(Action.remove)
    }

    private func reconcile() {
        guard NSEvent.pressedMouseButtons == 0, let pid = MissionControlStrip.windowManagerPID,
              let windows = DesktopWindows(windowManagerPID: pid) else {
            // A press in progress is the user mid-drag, which is over soon and leaves
            // the strip changed, so keep looking at whatever rate was already set.
            previous.removeAll()
            return
        }
        let displays = SpaceSwitcher.displays()
        var strips: [MissionControlStrip]?
        var proposals: [String: Proposal] = [:]
        for display in displays {
            let key = display.identifier
            // An unreadable row (a mid-transition read) is not a reading.
            // Acting on it is already barred by action(for:)'s guards, but
            // the latch below must not be cleared either: a partial list
            // can differ from a recorded order, and clearing it would let a
            // submitted action be submitted again once the read recovers.
            guard display.currentIndex < display.spaceIDs.count,
                  display.spaceTypes.count == display.spaceIDs.count
            else { continue }
            guard submittedOrder[key] != display.spaceIDs else { continue }
            submittedOrder.removeValue(forKey: key)
            guard let action = Self.action(for: display, occupancy: windows.occupancy(of: display))
            else { continue }
            let proposal = Proposal(order: display.spaceIDs, current: display.spaceIDs[display.currentIndex],
                                    action: action)
            proposals[key] = proposal
            // Require two consecutive readings. After submitting, wait for the strip
            // to change before issuing another press, even if AX times out replying.
            guard previous[key] == proposal else { continue }
            if strips == nil { strips = MissionControlStrip.visible(pid: pid) }
            if let strip = MissionControlStrip.match(for: display, in: strips ?? [], displays: displays),
               strip.perform(action, on: display) {
                submittedOrder[key] = proposal.order
            }
        }
        previous = proposals
        pace(outstanding: !proposals.isEmpty || !submittedOrder.isEmpty)
    }
}

@MainActor
private struct DesktopWindows {
    let known: Set<CGWindowID>
    let appWindows: Set<CGWindowID>
    /// Windows of apps the user has hidden. The window server tags a window its own app
    /// ordered out the same way it tags one hidden with the app, so the owner's state is
    /// what separates a window the user can bring back from a background app's.
    let hiddenAppWindows: Set<CGWindowID>

    init?(windowManagerPID: pid_t) {
        guard let all = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID)
            as? [[String: Any]], !all.isEmpty else { return nil }
        let hiddenApps = Set(NSWorkspace.shared.runningApplications
            .filter(\.isHidden).map(\.processIdentifier))
        var known: Set<CGWindowID> = []
        var appWindows: Set<CGWindowID> = []
        var hiddenAppWindows: Set<CGWindowID> = []
        let appLayers = 0...Int(CGWindowLevelForKey(.modalPanelWindow))
        for window in all {
            guard let id = window[kCGWindowNumber as String] as? CGWindowID,
                  let layer = window[kCGWindowLayer as String] as? Int,
                  let pid = window[kCGWindowOwnerPID as String] as? pid_t else { continue }
            known.insert(id)
            // Mission Control creates its own layer-zero window on an empty
            // inactive desktop. Counting it would continually create new desktops.
            guard pid != windowManagerPID, appLayers.contains(layer) else { continue }
            appWindows.insert(id)
            if hiddenApps.contains(pid) { hiddenAppWindows.insert(id) }
        }
        self.known = known
        self.appWindows = appWindows
        self.hiddenAppWindows = hiddenAppWindows
    }

    /// A desktop's windows: every one the space holds, and the subset the user can see
    /// or bring back — the ones Mission Control draws there plus the ones put away
    /// there. What is held but not reachable is what the window server keeps on the
    /// space after the app closed or hid it.
    private struct Contents {
        let held: Set<CGWindowID>
        let reachable: Set<CGWindowID>
    }

    /// Nil when a query went unanswered — an unknown reading rather than an empty desktop.
    private func contents(of space: UInt64) -> Contents? {
        guard let held = SpaceSwitcher.windows(on: space, tagged: SpaceSwitcher.WindowTag.any),
              let drawn = SpaceSwitcher.windows(on: space),
              let minimized = SpaceSwitcher.windows(on: space, tagged: SpaceSwitcher.WindowTag.minimized),
              let hidden = SpaceSwitcher.windows(on: space, tagged: SpaceSwitcher.WindowTag.hidden)
        else { return nil }
        return Contents(held: Set(held), reachable: Set(drawn).union(minimized)
            .union(hidden.filter(hiddenAppWindows.contains)))
    }

    /// What makes a desktop occupied: the windows Mission Control draws there, plus the
    /// ones put away there that the user can bring back. A desktop holding only windows
    /// the window server keeps for a running app that closed or hid them draws nothing,
    /// so it is vacant — but it is that app's home, and ranks last for removal.
    func occupancy(of display: ManagedDisplay) -> [UInt64: DynamicSpacesHandler.Occupancy] {
        var result: [UInt64: DynamicSpacesHandler.Occupancy] = [:]
        var members: [UInt64: Contents] = [:]
        for (id, kind) in zip(display.spaceIDs, display.spaceTypes) where kind == 0 {
            if let contents = contents(of: id) { members[id] = contents }
        }
        // Some apps are assigned to All Desktops through the Dock. Only windows
        // common to every desktop are safe to disregard, and only after reading
        // every membership list. A missing list cannot establish that a window is shared.
        let readEvery = members.count > 1
            && members.count == display.spaceTypes.filter({ $0 == 0 }).count
        let shared = readEvery ? Self.common(members.values.map(\.reachable)) : []
        let sharedHeld = readEvery ? Self.common(members.values.map(\.held)) : []
        for (id, contents) in members {
            let local = contents.reachable.subtracting(shared)
            if !appWindows.isDisjoint(with: local) {
                result[id] = .occupied
            } else if known.isSuperset(of: local) {
                // A held window the user cannot reach is a running app's, left on the
                // desktop its last window was open on. One this process cannot
                // account for at all could be the same, so it counts the same way.
                let leftovers = contents.held.subtracting(sharedHeld).subtracting(contents.reachable)
                result[id] = appWindows.isDisjoint(with: leftovers)
                    && known.isSuperset(of: leftovers) ? .empty : .windowlessApp
            }
        }
        return result
    }

    private static func common(_ sets: [Set<CGWindowID>]) -> Set<CGWindowID> {
        guard let first = sets.first else { return [] }
        return sets.dropFirst().reduce(first) { $0.intersection($1) }
    }
}

/// WindowManager publishes mc.display directly under its AX application on macOS 27.
/// The AX buttons have no Space IDs. Match their display, count and current SkyLight
/// order immediately before performing an action on one.
@MainActor
private struct MissionControlStrip {
    let pid: pid_t
    let displayID: CGDirectDisplayID
    let group: AXUIElement

    private static func value(_ key: String, of element: AXUIElement) -> AnyObject? {
        var result: AnyObject?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success else { return nil }
        return result
    }

    private static func children(of element: AXUIElement) -> [AXUIElement] {
        value(kAXChildrenAttribute, of: element) as? [AXUIElement] ?? []
    }

    private static func child(_ identifier: String, of element: AXUIElement) -> AXUIElement? {
        children(of: element).last { value(kAXIdentifierAttribute, of: $0) as? String == identifier }
    }

    static var windowManagerPID: pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.WindowManager")
            .first?.processIdentifier
    }

    static func visible(pid: pid_t) -> [Self] {
        let app = AXUIElementCreateApplication(pid)
        return children(of: app).compactMap { item in
            guard value(kAXIdentifierAttribute, of: item) as? String == "mc.display",
                  let id = value("AXDisplayID", of: item) as? CGDirectDisplayID,
                  let spaces = child("mc.spaces", of: item) else { return nil }
            return Self(pid: pid, displayID: id, group: spaces)
        }
    }

    static func match(for display: ManagedDisplay, in strips: [Self], displays: [ManagedDisplay]) -> Self? {
        let screens = NSScreen.screens
        let shared = displays.count == 1 && !NSScreen.screensHaveSeparateSpaces
        let mainOnly = displays.count == 1 && screens.count == 1 && display.identifier == "Main"
        for screen in screens where shared || mainOnly || SpaceSwitcher.identifier(for: screen) == display.identifier {
            let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
            if let strip = strips.first(where: { $0.displayID == id }) { return strip }
        }
        return nil
    }

    func perform(_ action: DynamicSpacesHandler.Action, on display: ManagedDisplay) -> Bool {
        guard let list = Self.child("mc.spaces.list", of: group) else { return false }
        let buttons = Self.children(of: list)
        guard buttons.count == display.spaceIDs.count else { return false }
        let target: AXUIElement
        let command: String
        switch action {
        case .add:
            guard let add = Self.child("mc.spaces.add", of: group) else { return false }
            target = add
            command = kAXPressAction
        case .remove(let id):
            guard let index = display.spaceIDs.firstIndex(of: id),
                  let windows = DesktopWindows(windowManagerPID: pid),
                  DynamicSpacesHandler.action(for: display, occupancy: windows.occupancy(of: display)) == action
            else { return false }
            target = buttons[index]
            command = "AXRemoveDesktop"
        }
        var actions: CFArray?
        guard AXUIElementCopyActionNames(target, &actions) == .success,
              (actions as? [String])?.contains(command) == true,
              Self.value(kAXEnabledAttribute, of: target) as? Bool != false,
              let fresh = SpaceSwitcher.displays().first(where: { $0.identifier == display.identifier }),
              fresh.spaceIDs == display.spaceIDs, fresh.currentIndex == display.currentIndex,
              NSEvent.pressedMouseButtons == 0,
              let visible = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]], KeyboardUtils.isMissionControlActive(visible) else { return false }
        // A timeout can arrive after the action took effect. Treat an attempted
        // press as submitted until the next topology or Mission Control session.
        let status = AXUIElementPerformAction(target, command as CFString)
        return status == .success || status == .cannotComplete
    }
}
