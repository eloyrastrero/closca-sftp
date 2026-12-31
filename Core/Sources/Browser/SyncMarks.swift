// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// Which differences of a comparison are to be carried out, for one direction.
///
/// There is no way to turn the marks of a direction into those of the other: what is new for one is what would be deleted
/// for the other, so changing direction starts again.
public struct SyncMarks: Equatable, Sendable {
    /// The mark of a row; that of a folder with something inside comes from what can be marked inside it.
    public enum Mark: Sendable {
        case off, on, mixed
    }

    /// Files, folders with nothing inside, and the bytes of the files.
    public struct Count: Equatable, Sendable {
        public var files = 0
        public var folders = 0
        public var bytes: UInt64 = 0

        /// Tells whether there is nothing.
        public var isEmpty: Bool {
            files == 0 && folders == 0
        }
    }

    /// What is marked, by what would be done with it.
    public struct Totals: Equatable, Sendable {
        /// What would be made.
        public var new = Count()
        /// What would be written over, with the bytes that would be copied.
        public var replaced = Count()
        public var deleted = Count()
        /// How many of the files replaced have a later date than the one that takes their place.
        public var replacedNewer = 0

        /// Tells whether nothing is marked.
        public var isEmpty: Bool {
            new.isEmpty && replaced.isEmpty && deleted.isEmpty
        }
    }

    // What a row is for the marks.
    private struct Row: Equatable, Sendable {
        let meaning: SyncMeaning
        // The row of the folder it hangs from, or -1.
        let parent: Int
        // The first row after what it has inside.
        var end: Int
        // Whether it holds a mark of its own: anything but a folder with something inside.
        var isLeaf = true
        var canMark = false
        let isFolder: Bool
        let isNewer: Bool
        let bytes: UInt64
        var isMarked = false
        // For a folder: the rows inside it, at any depth, that can be marked and that are.
        var markable = 0
        var marked = 0
    }

    // Adds sizes a server may have made up without losing count: how many times it went past the largest value is kept.
    private struct Bytes: Equatable, Sendable {
        var low: UInt64 = 0
        var carries = 0

        var clamped: UInt64 {
            carries > 0 ? .max : low
        }

        mutating func change(_ bytes: UInt64, adding: Bool) {
            let (result, overflow) = adding ? low.addingReportingOverflow(bytes) : low.subtractingReportingOverflow(bytes)
            low = result
            carries += overflow ? (adding ? 1 : -1) : 0
        }
    }

    // What is marked of one meaning.
    private struct Sum: Equatable, Sendable {
        var files = 0
        var folders = 0
        var bytes = Bytes()

        var count: Count {
            Count(files: files, folders: folders, bytes: bytes.clamped)
        }
    }

    /// What the marks are of: a plan is made from it and from no other.
    public let comparison: FolderComparison
    public let direction: SyncDirection
    private var rows: [Row] = []
    private var new = Sum()
    private var replaced = Sum()
    private var deleted = Sum()
    private var replacedNewer = 0

    /// Creates the marks a direction starts with: what is new and what is newer in the source, and never what would be deleted.
    public init(_ comparison: FolderComparison, _ direction: SyncDirection) {
        self.comparison = comparison
        self.direction = direction
        var rowOfFolder: [Int: Int] = [:]
        // The rows whose name, or that of a folder above that would have to be made, cannot be made at the destination.
        var refused: Set<Int> = []
        rows.reserveCapacity(comparison.differences.count)
        for (id, difference) in comparison.differences.enumerated() {
            let meaning = difference.meaning(direction)
            let parent = rowOfFolder[difference.parent] ?? -1
            if let folder = difference.folder {
                rowOfFolder[folder] = id
            }
            let isCopied = meaning == .new || meaning == .changed
            if refused.contains(parent) || difference.refusal(direction) != nil {
                refused.insert(id)
            }
            // What is written and what is deleted are looked at again before: what is not known now could not be.
            let looked = isCopied ? difference.source(direction) : difference.destination(direction)
            var row = Row(
                meaning: meaning, parent: parent, end: id + 1, isFolder: difference.folder != nil,
                isNewer: difference.isNewerAtDestination(direction), bytes: looked?.size ?? 0
            )
            let isKnown = row.isFolder || (looked?.kind == .file && looked?.size != nil && looked?.modified != nil)
            row.canMark = meaning != .notCompared && isKnown && !refused.contains(id)
            row.isMarked = row.canMark && (meaning == .new || meaning == .changed && difference.isNewerAtSource(direction))
            rows.append(row)
        }
        // Backwards, what is inside a folder comes before it.
        for id in rows.indices.reversed() {
            if !rows[id].isLeaf {
                rows[id].canMark = rows[id].markable > 0
                rows[id].isMarked = false
            }
            if rows[id].isLeaf, rows[id].isMarked {
                add(rows[id], true)
            }
            let parent = rows[id].parent
            if parent >= 0 {
                rows[parent].isLeaf = false
                rows[parent].end = max(rows[parent].end, rows[id].end)
                rows[parent].markable += markable(id)
                rows[parent].marked += marked(id)
            }
        }
    }

    /// Tells whether a row can be marked; a folder with something inside, whether anything inside it can.
    public func canMark(_ id: Int) -> Bool {
        rows.indices.contains(id) && rows[id].canMark
    }

    /// The mark of a row, `off` for one that cannot be marked.
    public subscript(id: Int) -> Mark {
        guard rows.indices.contains(id) else {
            return .off
        }
        let row = rows[id]
        guard !row.isLeaf else {
            return row.isMarked ? .on : .off
        }
        return row.marked == 0 ? .off : row.marked == row.markable ? .on : .mixed
    }

    /// Marks a row or takes its mark away; for a folder, everything inside it that can be marked.
    public mutating func set(_ id: Int, _ on: Bool) {
        guard canMark(id) else {
            return
        }
        let before = marked(id)
        for inside in id..<rows[id].end {
            if rows[inside].isLeaf {
                if rows[inside].canMark, rows[inside].isMarked != on {
                    rows[inside].isMarked = on
                    add(rows[inside], on)
                }
            } else {
                rows[inside].marked = on ? rows[inside].markable : 0
            }
        }
        let change = marked(id) - before
        var above = rows[id].parent
        while above >= 0 {
            rows[above].marked += change
            above = rows[above].parent
        }
    }

    /// What is marked, whatever a filter or a closed folder hides of it.
    public var totals: Totals {
        Totals(new: new.count, replaced: replaced.count, deleted: deleted.count, replacedNewer: replacedNewer)
    }

    private func markable(_ id: Int) -> Int {
        rows[id].isLeaf ? (rows[id].canMark ? 1 : 0) : rows[id].markable
    }

    private func marked(_ id: Int) -> Int {
        rows[id].isLeaf ? (rows[id].isMarked ? 1 : 0) : rows[id].marked
    }

    private mutating func add(_ row: Row, _ on: Bool) {
        switch row.meaning {
        case .new:
            Self.add(row, on, to: &new)
        case .changed:
            Self.add(row, on, to: &replaced)
            replacedNewer += row.isNewer ? (on ? 1 : -1) : 0
        case .extra:
            Self.add(row, on, to: &deleted)
        case .notCompared:
            break
        }
    }

    private static func add(_ row: Row, _ on: Bool, to sum: inout Sum) {
        let one = on ? 1 : -1
        if row.isFolder {
            sum.folders += one
        } else {
            sum.files += one
            sum.bytes.change(row.bytes, adding: on)
        }
    }
}

extension FolderDifference {
    /// What is known of it on the side that is copied from.
    func source(_ direction: SyncDirection) -> ComparedFile? {
        direction == .upload ? local : remote
    }

    /// What is known of it on the side that would be written.
    func destination(_ direction: SyncDirection) -> ComparedFile? {
        direction == .upload ? remote : local
    }

    /// Tells whether the side that is copied from has the later date; never of a file about which something is not known.
    func isNewerAtSource(_ direction: SyncDirection) -> Bool {
        guard finding == .size || finding == .date, let source = source(direction)?.modified, let destination = destination(direction)?.modified else {
            return false
        }
        return source > destination
    }
}
