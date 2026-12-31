// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Browser
import SwiftUI

/// The differences of a comparison in an `NSOutlineView`: a folder that is on one side only is a row that opens.
///
/// There can be a hundred thousand: the text of a row is made when the row shows, and the rows are read again only when
/// the result, the direction or the filter change.
struct DifferenceTable: NSViewRepresentable {
    /// What the rows shown depend on.
    struct Key: Equatable {
        let run: Int
        let direction: SyncDirection
        let filter: ComparisonFilter
    }

    let model: ComparisonModel
    let key: Key
    let close: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSScrollView {
        let coordinator = context.coordinator
        let table = DifferenceOutlineView()
        table.style = .fullWidth
        table.usesAlternatingRowBackgroundColors = true
        table.usesAutomaticRowHeights = false
        table.allowsMultipleSelection = false
        table.allowsColumnReordering = false
        // Typing would make the text of every row, one after another, to look for a name.
        table.allowsTypeSelect = false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        for column in Column.allCases {
            table.addTableColumn(column.makeTableColumn())
        }
        table.outlineTableColumn = table.tableColumns.first
        table.autoresizesOutlineColumn = false
        table.dataSource = coordinator
        table.delegate = coordinator
        table.setAccessibilityLabel(String(localized: "Differences"))
        coordinator.table = table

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
        context.coordinator.update(model, key)
    }

    enum Column: String, CaseIterable {
        case name, difference, local, remote

        var identifier: NSUserInterfaceItemIdentifier {
            NSUserInterfaceItemIdentifier(rawValue)
        }

        @MainActor
        func makeTableColumn() -> NSTableColumn {
            let column = NSTableColumn(identifier: identifier)
            switch self {
            case .name:
                column.title = String(localized: "Name")
                column.width = 220
                column.minWidth = 100
            case .difference:
                column.title = String(localized: "Difference")
                column.width = 360
                column.minWidth = 190
            case .local:
                column.title = String(localized: "This Mac")
                column.width = 185
                column.minWidth = 90
                // A size and a date take the same room however wide the table is: the rest goes to the other two.
                column.resizingMask = .userResizingMask
            case .remote:
                column.title = String(localized: "Server")
                column.width = 185
                column.minWidth = 90
                column.resizingMask = .userResizingMask
            }
            return column
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
        weak var table: NSOutlineView?
        private var shown: Key?
        private var comparison: FolderComparison?
        private var nodes = DifferenceNodes([], areInside: false)

        func update(_ model: ComparisonModel, _ key: Key) {
            guard key != shown, let table, case .done(let comparison) = model.state else {
                return
            }
            shown = key
            self.comparison = comparison
            nodes = DifferenceNodes(model.rows(key.filter), areInside: false)
            table.reloadData()
            if !nodes.isEmpty {
                table.scrollRowToVisible(0)
            }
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
            let cell = outlineView.makeView(withIdentifier: column.identifier, owner: self) as? DifferenceCell ?? DifferenceCell(column)
            switch column {
            case .name:
                let path = comparison.shownPath(of: difference)
                // Inside a folder that is open, the folder is above.
                let folders = node.isInside ? "" : path.folders.map { Formatting.isolated($0) + "/" }.joined()
                cell.show(Formatting.isolated(path.name), after: folders, icon: Formatting.icon(of: difference, named: path.name))
                cell.toolTip = Formatting.isolated((path.folders + [path.name]).joined(separator: "/"))
            case .difference:
                let text = Texts.difference(difference, direction)
                cell.show(text, icon: Texts.warns(of: difference, direction) ? DifferenceCell.warning : nil)
                cell.toolTip = text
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
            var parts = [(path.folders + [path.name]).joined(separator: "/"), Texts.difference(difference, direction)]
            for (side, title) in [(FolderDifference.Side.local, String(localized: "This Mac")), (.remote, String(localized: "Server"))]
            where (side == .local ? difference.local : difference.remote) != nil {
                parts.append("\(title): \(Texts.side(side, of: difference, node.row))")
            }
            return parts.joined(separator: ", ")
        }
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

    func show(_ text: String, after start: String = "", icon image: NSImage? = nil) {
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
        icon.contentTintColor = isSelected ? .alternateSelectedControlTextColor : .systemOrange
        guard !start.isEmpty else {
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
