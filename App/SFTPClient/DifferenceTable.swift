// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Browser
import SwiftUI

/// The differences of a comparison in an `NSOutlineView`, each with a box to mark it: a folder that is on one side only is
/// a row that opens.
///
/// There can be a hundred thousand: the text of a row is made when the row shows, and the rows are read again only when
/// the result, the direction or the filter change. Marking reads none again: only the boxes on screen are drawn.
struct DifferenceTable: NSViewRepresentable {
    /// What the rows shown depend on.
    struct Key: Equatable {
        /// The result the rows are of.
        let result: Int
        let direction: SyncDirection
        let filter: ComparisonFilter
    }

    let model: ComparisonModel
    let key: Key
    /// The marks shown, which are drawn again when it changes.
    let revision: Int
    let close: () -> Void
    /// Compares again without one name more.
    /// Compares again without one name more; `nil` while it cannot.
    let leaveOut: ((ExclusionList) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSScrollView {
        let coordinator = context.coordinator
        let table = DifferenceOutlineView()
        table.style = .fullWidth
        table.usesAlternatingRowBackgroundColors = true
        table.usesAutomaticRowHeights = false
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = false
        // Typing would make the text of every row, one after another, to look for a name.
        table.allowsTypeSelect = false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        for column in Column.allCases {
            table.addTableColumn(column.makeTableColumn())
        }
        table.outlineTableColumn = table.tableColumn(withIdentifier: Column.name.identifier)
        table.autoresizesOutlineColumn = false
        table.dataSource = coordinator
        table.delegate = coordinator
        table.setAccessibilityLabel(String(localized: "Differences"))
        coordinator.table = table
        table.onSpace = { [weak coordinator] in
            coordinator?.toggleSelection()
        }
        table.target = coordinator
        table.action = #selector(Coordinator.click)
        table.doubleAction = #selector(Coordinator.doubleClick)
        let menu = NSMenu()
        menu.delegate = coordinator
        table.menu = menu
        let header = MarkHeaderView(frame: table.headerView?.frame ?? .zero)
        header.box.target = coordinator
        header.box.action = #selector(Coordinator.toggleAll)
        table.headerView = header

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .lineBorder
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        (scroll.documentView as? DifferenceOutlineView)?.onCancel = close
        context.coordinator.leaveOut = leaveOut
        context.coordinator.update(model, key, revision)
    }

    enum Column: String, CaseIterable {
        case mark, action, name, difference, local, remote

        var identifier: NSUserInterfaceItemIdentifier {
            NSUserInterfaceItemIdentifier(rawValue)
        }

        @MainActor
        func makeTableColumn() -> NSTableColumn {
            let column = NSTableColumn(identifier: identifier)
            switch self {
            case .mark:
                // Its header is a box too, which is drawn over it.
                column.title = ""
                column.width = 26
                column.minWidth = 26
                column.maxWidth = 26
                column.resizingMask = []
            case .action:
                column.title = String(localized: "Action")
                column.width = 118
                column.minWidth = 84
                column.resizingMask = .userResizingMask
            case .name:
                column.title = String(localized: "Name")
                column.width = 210
                column.minWidth = 140
            case .difference:
                column.title = String(localized: "Difference")
                column.width = 200
                column.minWidth = 150
            case .local:
                column.title = String(localized: "This Mac")
                column.width = 198
                column.minWidth = 90
                // A size and a date take the same room however wide the table is: the rest goes to the other two.
                column.resizingMask = .userResizingMask
            case .remote:
                column.title = String(localized: "Server")
                column.width = 198
                column.minWidth = 90
                column.resizingMask = .userResizingMask
            }
            return column
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
        weak var table: NSOutlineView?
        var leaveOut: ((ExclusionList) -> Void)?
        private var model: ComparisonModel?
        private var shown: Key?
        private var revision: Int?
        private var comparison: FolderComparison?
        private var nodes = DifferenceNodes([], areInside: false)

        func update(_ model: ComparisonModel, _ key: Key, _ revision: Int) {
            guard let table, case .done(let comparison) = model.state else {
                return
            }
            self.model = model
            guard key != shown else {
                if revision != self.revision {
                    self.revision = revision
                    showMarks()
                }
                return
            }
            shown = key
            self.revision = revision
            // The rows chosen are kept by position, and there are others there now.
            table.deselectAll(nil)
            self.comparison = comparison
            nodes = DifferenceNodes(model.rows(key.filter), areInside: false)
            table.reloadData()
            if !nodes.isEmpty {
                table.scrollRowToVisible(0)
            }
            showMarks()
        }

        // MARK: Marks

        // The model, only while it still has the result and the direction of the rows on screen: a position in one says
        // nothing in another.
        private var current: ComparisonModel? {
            guard let model, let shown, model.resultID == shown.result, model.direction == shown.direction else {
                return nil
            }
            return model
        }

        // Draws again the boxes on screen, and that of the header.
        private func showMarks() {
            guard let table, let marks = current?.marks, let shown else {
                return
            }
            table.enumerateAvailableRowViews { view, row in
                guard let node = table.item(atRow: row) as? DifferenceNode, view.numberOfColumns > 0 else {
                    return
                }
                (view.view(atColumn: 0) as? MarkCell)?.show(marks[node.row.id], canMark: marks.canMark(node.row.id))
                (view.view(atColumn: 1) as? DifferenceCell)?.show(action(of: node.row.id))
            }
            (table.headerView as? MarkHeaderView)?.show(marks[shown.filter], canMark: marks.canToggle(shown.filter), datesSayNothing: marks.comparison.datesSayNothing, isAll: marks.isSelective(shown.filter))
        }

        /// Marks the rows chosen, or takes their marks away if all of them are.
        func toggleSelection() {
            guard let table else {
                return
            }
            toggle(table.selectedRowIndexes.compactMap { (table.item(atRow: $0) as? DifferenceNode)?.row.id })
        }

        private func toggle(_ ids: [Int]) {
            current?.toggle(ids)
            // The box pressed changed by itself: it goes back to what the marks say.
            showMarks()
        }

        /// Marks what the filter shows, or takes the marks away if it is marked.
        @objc func toggleAll() {
            if let shown {
                current?.toggleAll(shown.filter)
            }
            showMarks()
        }

        // What would be done with a row, as it is marked now.
        private func action(of id: Int) -> Texts.RowAction? {
            guard let comparison, let marks = current?.marks, marks.canMark(id) else {
                return nil
            }
            return Texts.action(of: comparison.differences[id], marks.direction, isMarked: marks[id] != .off, part: marks.part(of: id))
        }

        // MARK: Clicks

        // The box and what it does are one thing: a click anywhere on them marks.
        @objc func click() {
            guard let table, table.clickedRow >= 0, [0, 1].contains(table.clickedColumn), !RepeatedPress.isOne,
                  let node = table.item(atRow: table.clickedRow) as? DifferenceNode
            else {
                return
            }
            toggle([node.row.id])
        }

        // A folder opens with two clicks, as everywhere.
        @objc func doubleClick() {
            guard let table, table.clickedRow >= 0, table.clickedColumn > 1, let item = table.item(atRow: table.clickedRow), table.isExpandable(item) else {
                return
            }
            if table.isItemExpanded(item) {
                table.animator().collapseItem(item)
            } else {
                table.animator().expandItem(item)
            }
        }

        // MARK: Menu of a row

        // The rows a menu is about: those chosen if the one pressed is among them, or only that one.
        private var menuRows: [DifferenceNode] {
            guard let table, table.clickedRow >= 0 else {
                return []
            }
            let rows = table.selectedRowIndexes.contains(table.clickedRow) ? table.selectedRowIndexes : [table.clickedRow]
            return rows.compactMap { table.item(atRow: $0) as? DifferenceNode }
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            menu.autoenablesItems = false
            let rows = menuRows
            guard !rows.isEmpty, let marks = current?.marks, let comparison else {
                return
            }
            let markable = rows.map(\.row.id).filter(marks.canMark)
            if !markable.isEmpty {
                let isMarked = markable.allSatisfy { marks[$0] == .on }
                let meanings = Set(markable.map { comparison.differences[$0].meaning(marks.direction) })
                add(isMarked ? String(localized: "Unmark") : Texts.mark(meanings.count == 1 ? meanings.first : nil, marks.direction), to: menu) { [weak self] in
                    self?.toggle(markable)
                }
            }
            guard rows.count == 1, let node = rows.first else {
                return
            }
            let difference = comparison.differences[node.row.id]
            if leaveOut != nil, let name = (difference.local ?? difference.remote)?.name, let list = current?.exclusions.adding(name) {
                let shown = Formatting.isolated(DisplayName.text(for: name.bytes).text)
                add(String(localized: "Leave Out “\(shown)”"), to: menu) { [weak self] in
                    self?.leaveOut?(list)
                }
            }
            if let path = comparison.path(of: difference, on: .local), let folder = current?.local {
                let bytes = path.components.reduce(folder) { $0.appending($1) }.bytes
                menu.addItem(.separator())
                add(String(localized: "Show in Finder"), to: menu) {
                    let url = URL(fileURLWithFileSystemRepresentation: bytes.map { CChar(bitPattern: $0) } + [0], isDirectory: false, relativeTo: nil)
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
        }

        private func add(_ title: String, to menu: NSMenu, _ action: @escaping @MainActor () -> Void) {
            let item = NSMenuItem(title: title, action: #selector(choose), keyEquivalent: "")
            item.target = self
            item.representedObject = MenuAction(action)
            menu.addItem(item)
        }

        @objc private func choose(_ item: NSMenuItem) {
            (item.representedObject as? MenuAction)?.run()
        }

        // MARK: Data source

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            nodes(in: item).count
        }

        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            nodes(in: item)[index]
        }

        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            !nodes(in: item).isEmpty
        }

        private func nodes(in item: Any?) -> DifferenceNodes {
            (item as? DifferenceNode)?.inside ?? nodes
        }

        // MARK: Delegate

        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            guard let tableColumn, let column = Column(rawValue: tableColumn.identifier.rawValue), let node = item as? DifferenceNode,
                  let comparison, let direction = shown?.direction
            else {
                return nil
            }
            let difference = comparison.differences[node.row.id]
            if column == .mark {
                let cell = outlineView.makeView(withIdentifier: column.identifier, owner: self) as? MarkCell ?? MarkCell()
                let id = node.row.id
                cell.onPress = { [weak self] in
                    self?.toggle([id])
                }
                let path = comparison.shownPath(of: difference)
                cell.name = Formatting.isolated((path.folders + [path.name]).joined(separator: "/"))
                let marks = current?.marks
                cell.show(marks?[id] ?? .off, canMark: marks?.canMark(id) ?? false)
                return cell
            }
            let cell = outlineView.makeView(withIdentifier: column.identifier, owner: self) as? DifferenceCell ?? DifferenceCell(column)
            switch column {
            case .mark:
                break
            case .action:
                cell.show(action(of: node.row.id))
            case .name:
                let path = comparison.shownPath(of: difference)
                // Inside a folder that is open, the folder is above.
                let folders = node.isInside ? "" : path.folders.map { Formatting.isolated($0) + "/" }.joined()
                cell.show(Formatting.isolated(path.name), after: folders, icon: Formatting.icon(of: difference, named: path.name))
                cell.toolTip = Formatting.isolated((path.folders + [path.name]).joined(separator: "/"))
            case .difference:
                cell.show(Texts.difference(difference, direction), icon: Texts.warns(of: difference, direction) ? DifferenceCell.warning : nil)
                cell.toolTip = Texts.differenceDetail(difference, direction)
            case .local, .remote:
                let text = Texts.side(column == .local ? .local : .remote, of: difference, node.row)
                cell.show(text)
                cell.toolTip = text == Formatting.missing ? nil : text
            }
            return cell
        }

        func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
            let identifier = NSUserInterfaceItemIdentifier("row")
            let view = outlineView.makeView(withIdentifier: identifier, owner: self) as? DifferenceRowView ?? DifferenceRowView()
            view.identifier = identifier
            view.describe = { [weak self] in
                self?.description(of: item)
            }
            return view
        }

        // The whole row in one sentence, for who does not see it.
        private func description(of item: Any) -> String? {
            guard let node = item as? DifferenceNode, let comparison, let direction = shown?.direction else {
                return nil
            }
            let difference = comparison.differences[node.row.id]
            let path = comparison.shownPath(of: difference)
            var parts = [(path.folders + [path.name]).joined(separator: "/"), Texts.differenceDetail(difference, direction)]
            for (side, title) in [(FolderDifference.Side.local, String(localized: "This Mac")), (.remote, String(localized: "Server"))]
            where (side == .local ? difference.local : difference.remote) != nil {
                parts.append("\(title): \(Texts.side(side, of: difference, node.row))")
            }
            if let marks = current?.marks, marks.canMark(node.row.id) {
                parts.append(Texts.mark(marks[node.row.id]))
                if let action = action(of: node.row.id) {
                    parts.append(action.text)
                }
            }
            return parts.joined(separator: ", ")
        }
    }
}

/// What an item of a menu does, which a menu keeps only as an object.
@MainActor
private final class MenuAction: NSObject {
    let run: @MainActor () -> Void

    init(_ run: @escaping @MainActor () -> Void) {
        self.run = run
    }
}

/// The rows at one level of the outline, each made when it is asked for.
@MainActor
private final class DifferenceNodes {
    private let rows: [ComparisonRow]
    private let areInside: Bool
    private var made: [DifferenceNode?]

    init(_ rows: [ComparisonRow], areInside: Bool) {
        self.rows = rows
        self.areInside = areInside
        made = Array(repeating: nil, count: rows.count)
    }

    var count: Int {
        rows.count
    }

    var isEmpty: Bool {
        rows.isEmpty
    }

    subscript(index: Int) -> DifferenceNode {
        if let node = made[index] {
            return node
        }
        let node = DifferenceNode(rows[index], isInside: areInside)
        made[index] = node
        return node
    }
}

/// A row of the outline, which knows its items by identity.
@MainActor
private final class DifferenceNode: NSObject {
    let row: ComparisonRow
    /// Whether it is inside a folder that has a row of its own.
    let isInside: Bool
    private(set) lazy var inside = DifferenceNodes(row.children, areInside: true)

    init(_ row: ComparisonRow, isInside: Bool) {
        self.row = row
        self.isInside = isInside
    }
}

/// An outline that takes the keys once it is in its window, so that the arrows move in it at once, and passes Escape on.
private final class DifferenceOutlineView: NSOutlineView {
    var onCancel: (() -> Void)?
    var onSpace: (() -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        DispatchQueue.main.async { [weak self] in
            guard let self else {
                return
            }
            window?.makeFirstResponder(self)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onCancel?()
        } else if event.keyCode == 49, event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]) {
            // Held down, it would mark and unmark over and over.
            if !event.isARepeat {
                onSpace?()
            }
        } else {
            super.keyDown(with: event)
        }
    }
}

/// A row that says all of itself to VoiceOver, in a text made only when it is asked for.
private final class DifferenceRowView: NSTableRowView {
    var describe: (() -> String?)?

    override func accessibilityLabel() -> String? {
        describe?() ?? super.accessibilityLabel()
    }
}

extension NSButton {
    /// Makes a box of three states that says what a mark is, and does not take the keys: Space marks the rows chosen.
    fileprivate static func mark() -> NSButton {
        let box = NSButton(checkboxWithTitle: "", target: nil, action: nil)
        box.allowsMixedState = true
        box.refusesFirstResponder = true
        box.imagePosition = .imageOnly
        return box
    }

    fileprivate func show(_ mark: SyncMarks.Mark) {
        state = switch mark {
        case .off: .off
        case .on: .on
        case .mixed: .mixed
        }
    }
}

/// The box that marks a row; a row that cannot be marked has none.
private final class MarkCell: NSTableCellView {
    var onPress: (() -> Void)?

    /// The row it marks, for who does not see it.
    var name = "" {
        didSet { box.cell?.setAccessibilityLabel(name) }
    }

    private let box = NSButton.mark()

    init() {
        super.init(frame: .zero)
        identifier = DifferenceTable.Column.mark.identifier
        box.target = self
        box.action = #selector(press)
        box.translatesAutoresizingMaskIntoConstraints = false
        addSubview(box)
        NSLayoutConstraint.activate([
            box.centerXAnchor.constraint(equalTo: centerXAnchor),
            box.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    func show(_ mark: SyncMarks.Mark, canMark: Bool) {
        box.isHidden = !canMark
        box.show(mark)
    }

    @objc private func press() {
        onPress?()
    }
}

/// A header whose first column has a box that marks everything the table shows.
private final class MarkHeaderView: NSTableHeaderView {
    let box = NSButton.mark()

    override init(frame: NSRect) {
        super.init(frame: frame)
        let title = String(localized: "Mark Everything Shown")
        // What is told of a button is its cell, which does not take the label of the button.
        box.cell?.setAccessibilityLabel(title)
        addSubview(box)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    func show(_ mark: SyncMarks.Mark, canMark: Bool, datesSayNothing: Bool, isAll: Bool) {
        box.isEnabled = canMark
        box.show(mark)
        box.toolTip = isAll && !datesSayNothing
            ? String(localized: "Marks what is new or newer on the side it is copied from; the rest, deletions included, is marked one by one")
            : isAll ? String(localized: "Marks what is new; what is different, and deletions, are marked one by one or with their filter")
            : String(localized: "Mark Everything Shown")
    }

    // A header tells of the titles of its columns and of nothing else it has inside.
    override func accessibilityChildren() -> [Any]? {
        (super.accessibilityChildren() ?? []) + [NSAccessibility.unignoredDescendant(of: box) ?? box]
    }

    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        let isInBox = MainActor.assumeIsolated {
            window.map { box.frame.contains(convert($0.convertPoint(fromScreen: point), from: nil)) } ?? false
        }
        return isInBox ? NSAccessibility.unignoredDescendant(of: box) ?? box : super.accessibilityHitTest(point)
    }

    override func layout() {
        super.layout()
        guard tableView?.numberOfColumns ?? 0 > 0 else {
            return
        }
        let place = headerRect(ofColumn: 0)
        let size = box.fittingSize
        box.frame = NSRect(x: place.midX - size.width / 2, y: place.midY - size.height / 2, width: size.width, height: size.height)
    }
}

/// A cell with an icon, if it has one, and a text whose start can be dimmed: the folder a name is in.
private final class DifferenceCell: NSTableCellView {
    /// The sign of what is worth a second look; what it means is always written beside it.
    static let warning = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)

    private let label = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private let iconWidth: NSLayoutConstraint
    private let gap: NSLayoutConstraint
    private var start = ""
    private var text = ""
    private var tint = NSColor.systemOrange
    private var color = NSColor.labelColor

    init(_ column: DifferenceTable.Column) {
        iconWidth = icon.widthAnchor.constraint(equalToConstant: 0)
        gap = label.leadingAnchor.constraint(equalTo: icon.trailingAnchor)
        super.init(frame: .zero)
        identifier = column.identifier
        label.translatesAutoresizingMaskIntoConstraints = false
        // Names from a server can hold right-to-left letters, which must not turn the line around.
        label.baseWritingDirection = .leftToRight
        // Of a path that does not fit, the name is what matters.
        label.lineBreakMode = column == .name ? .byTruncatingHead : .byTruncatingTail
        if column == .local || column == .remote {
            label.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        }
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setAccessibilityElement(false)
        addSubview(icon)
        addSubview(label)
        textField = label
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.heightAnchor.constraint(equalToConstant: 16),
            iconWidth,
            gap,
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { paint() }
    }

    /// Shows what would be done with a row, or nothing for one that cannot be marked.
    func show(_ action: Texts.RowAction?) {
        let image = action.flatMap(\.symbol).flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        let isLoss = action?.isDeletion == true
        show(
            action?.text ?? "", icon: image, tint: isLoss ? .systemRed : .secondaryLabelColor,
            color: action?.symbol == nil ? .secondaryLabelColor : isLoss ? .systemRed : .labelColor
        )
        toolTip = action?.help
    }

    func show(_ text: String, after start: String = "", icon image: NSImage? = nil, tint: NSColor = .systemOrange, color: NSColor = .labelColor) {
        self.tint = tint
        self.color = color
        self.text = text
        self.start = start
        icon.image = image
        iconWidth.constant = image == nil ? 0 : 16
        gap.constant = image == nil ? 0 : 5
        paint()
    }

    // A text with colors of its own does not change them by itself when its row is selected.
    private func paint() {
        let isSelected = backgroundStyle == .emphasized
        icon.contentTintColor = isSelected ? .alternateSelectedControlTextColor : tint
        guard !start.isEmpty else {
            label.textColor = isSelected ? .alternateSelectedControlTextColor : color
            label.stringValue = text
            return
        }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = label.lineBreakMode
        style.baseWritingDirection = .leftToRight
        var attributes: [NSAttributedString.Key: Any] = [.paragraphStyle: style, .font: label.font ?? .systemFont(ofSize: NSFont.systemFontSize)]
        attributes[.foregroundColor] = isSelected ? NSColor.alternateSelectedControlTextColor.withAlphaComponent(0.7) : .secondaryLabelColor
        let whole = NSMutableAttributedString(string: start, attributes: attributes)
        attributes[.foregroundColor] = isSelected ? NSColor.alternateSelectedControlTextColor : .labelColor
        whole.append(NSAttributedString(string: text, attributes: attributes))
        label.attributedStringValue = whole
    }
}
