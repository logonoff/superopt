import AppKit
import SwiftUI

/// The excluded apps as a real NSTableView wrapped for SwiftUI: a scrolling
/// list of a fixed height, with 16 pt app icons on 24 pt rows, alternating
/// row backgrounds, multiple selection, and the Delete key removing what is
/// selected.
///
/// The height is fixed because the settings window is not resizable and
/// "accommodates the size of the current pane" (HIG, Settings), so a pane
/// that grows a row per app eventually grows past the bottom of the screen.
/// macOS gives this same control the same shape: Login Items & Extensions
/// lists apps in a scrolling table with a +/− pair beneath it, and the
/// Keyboard pane's shortcut tree already holds its growth here the same way.
struct ExcludedAppsList: NSViewRepresentable {
    let apps: [ExcludedApp]
    @Binding var selection: Set<String>
    /// Delete and forward delete remove the selected apps, as they do in the
    /// system's own editable lists.
    let onDelete: () -> Void

    private static let columnIdentifier = NSUserInterfaceItemIdentifier("app")
    private static let rowIdentifier = NSUserInterfaceItemIdentifier("row")

    func makeNSView(context: Context) -> NSScrollView {
        let table = ExcludedAppsTableView()
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.rowHeight = 24
        // .plain, as in the shortcut tree: the default .automatic resolves to
        // a tighter leading inset than an AppKit list of icon rows wants.
        table.style = .plain
        table.headerView = nil
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        // Through the coordinator, whose `parent` is refreshed on every
        // update: capturing this struct's own `onDelete` would pin the
        // callback to the view value that happened to build the table.
        table.onDelete = { [weak coordinator = context.coordinator] in coordinator?.parent.onDelete() }
        // The table has no column header to name it for VoiceOver.
        table.setAccessibilityLabel(
            NSLocalizedString("Excluded Apps", comment: "Settings pane title"))

        let column = NSTableColumn(identifier: Self.columnIdentifier)
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.sizeLastColumnToFit()
        context.coordinator.table = table

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        // No scroller for a list that does not scroll. With "Show scroll
        // bars" on its default of Automatic and a mouse attached, the
        // scroller is the legacy always-visible kind, so an empty list drew a
        // full-length knob beside the placeholder with nothing to scroll.
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        coordinator.apply(apps: apps, selection: selection)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        /// Refreshed from `updateNSView`, so the binding written back through
        /// it is the live one.
        var parent: ExcludedAppsList
        weak var table: NSTableView?
        /// The identifiers the table's rows were last built from. Compared
        /// instead of the apps themselves because `ExcludedAppsModel` builds
        /// a fresh `NSImage` per reload, which never compares equal.
        private var loaded: [String] = []
        /// Set while the table's selection is being brought in line with the
        /// binding, so AppKit's resulting notification is not reported back
        /// as a selection the user made — and, since that happens inside
        /// `updateNSView`, so no state is written during a view update.
        private var restoring = false

        init(parent: ExcludedAppsList) {
            self.parent = parent
        }

        /// Reloads the rows when the list has changed, then selects the rows
        /// the binding names.
        func apply(apps: [ExcludedApp], selection: Set<String>) {
            guard let table else { return }
            let identifiers = apps.map(\.id)
            // An empty list draws no stripes. AppKit alternates across the
            // whole clip view rather than stopping at the last row, so with
            // nothing in the list the banding is decoration behind the
            // placeholder — and rows it could tell apart do not exist. macOS
            // leaves the area plain there: Safari's Websites lists (Settings
            // ▸ Websites ▸ Location with nothing configured) put "No
            // Configured Websites" on an unbanded background.
            table.usesAlternatingRowBackgroundColors = !identifiers.isEmpty
            restoring = true
            defer { restoring = false }
            if loaded != identifiers {
                loaded = identifiers
                table.reloadData()
            }
            let rows = IndexSet(identifiers.indices.filter { selection.contains(identifiers[$0]) })
            guard rows != table.selectedRowIndexes else { return }
            table.selectRowIndexes(rows, byExtendingSelection: false)
        }

        // MARK: - Data source

        func numberOfRows(in tableView: NSTableView) -> Int {
            parent.apps.count
        }

        // MARK: - Delegate

        func tableView(
            _ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int
        ) -> NSView? {
            guard row < parent.apps.count else { return nil }
            let view = tableView.makeView(
                withIdentifier: ExcludedAppsList.rowIdentifier, owner: nil
            ) as? ExcludedAppRowView ?? ExcludedAppRowView()
            view.identifier = ExcludedAppsList.rowIdentifier
            view.configure(app: parent.apps[row])
            return view
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !restoring, let table else { return }
            let apps = parent.apps
            let identifiers = Set(table.selectedRowIndexes.compactMap { row in
                row < apps.count ? apps[row].id : nil
            })
            guard identifiers != parent.selection else { return }
            parent.selection = identifiers
        }
    }
}

/// The list's table view, with Delete wired to removal — what the system's
/// own editable lists do, and the reason the list needs a subclass at all.
@MainActor
final class ExcludedAppsTableView: NSTableView {
    var onDelete: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        let characters = event.charactersIgnoringModifiers ?? ""
        let delete = String(UnicodeScalar(UInt32(NSDeleteCharacter))!)
        let forwardDelete = String(UnicodeScalar(UInt32(NSDeleteFunctionKey))!)
        guard characters == delete || characters == forwardDelete,
              !selectedRowIndexes.isEmpty,
              let onDelete
        else {
            super.keyDown(with: event)
            return
        }
        onDelete()
    }
}

/// One row of the list: the app's icon and its name.
///
/// Leading/trailing anchors, so the row mirrors itself in a right-to-left
/// localization (the app ships Arabic); an `NSTableCellView`, so the cell
/// forwards its `backgroundStyle` to `textField` and the name inverts with
/// the row when it is selected.
@MainActor
final class ExcludedAppRowView: NSTableCellView {
    init() {
        super.init(frame: .zero)

        let icon = NSImageView()
        icon.imageScaling = .scaleProportionallyUpOrDown
        imageView = icon

        let label = NSTextField(labelWithString: "")
        label.lineBreakMode = .byTruncatingTail
        // NSTableCellView pushes backgroundStyle into this field, which is
        // what inverts the name's color on a selected row.
        textField = label

        for view in [icon, label] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }

        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            // Clear of the overlay scroller, which floats over the row's
            // trailing ~11 pt while the list scrolls.
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -14)
        ])
    }

    required init?(coder: NSCoder) { nil }

    func configure(app: ExcludedApp) {
        imageView?.image = app.icon
        textField?.stringValue = app.name
    }
}
