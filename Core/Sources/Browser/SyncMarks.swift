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
        // Whether the direction starts with it marked.
        var startsMarked = false
        let isFolder: Bool
        let isNewer: Bool
        let bytes: UInt64
        var isMarked = false
        // For a folder: the rows inside it, at any depth, that can be marked and that are.
        var markable = 0
        var marked = 0
        // And all those that hold a mark of their own, whether they can have it or not.
        var total = 0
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
        // The rows that hold a mark of their own and can have it, marked or not.
        var markable = 0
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
    // How many rows that hold a mark of their own the direction starts with.
    private var starting = 0

    /// Creates the marks a direction starts with: what is new and, while the dates say something, what is newer in the source;
    /// never what would be deleted.
    public init(_ comparison: FolderComparison, _ direction: SyncDirection) {
        self.init(comparison, direction) { $1 }
    }

    /// Creates the marks of a later result of the same two folders, in the same direction, keeping those there were.
    ///
    /// What is still there stays as it was marked; what is no longer what was marked keeps the mark only if it would start
    /// with it too; and what was not there before starts without one. What was newer in the source loses it when the dates
    /// turn out to say nothing, this time only: the person may mark it after knowing it.
    init(_ comparison: FolderComparison, keeping old: SyncMarks) {
        let marked = old.leaves(comparison) { $0.isMarked }
        let losesDates = comparison.datesSayNothing && !old.comparison.datesSayNothing
        self.init(comparison, old.direction) { difference, isMarked in
            guard let before = marked(difference), !(losesDates && difference.isNewerAtSource(old.direction)) else {
                return false
            }
            return isMarked || before.isSame(as: difference)
        }
    }

    /// Creates the marks of the result there is once what was marked is carried out, in the same two folders and direction.
    ///
    /// They are those the direction starts with, but what the person left without one has none.
    init(_ comparison: FolderComparison, afterCarryingOut old: SyncMarks) {
        let isLeftOut = old.leftOut(of: comparison, made: old.direction)
        self.init(comparison, old.direction) { $1 && !isLeftOut($0) }
    }

    /// Creates the marks of the result of comparing the same two folders again, in the same direction, because the person asked to.
    ///
    /// What was marked stays so while it is the same, and what the person left without a mark has none, also if it is another
    /// one now; everything else has the marks the direction starts with.
    init(_ comparison: FolderComparison, comparingAgain old: SyncMarks) {
        let marked = old.leaves(comparison) { $0.isMarked }
        let isLeftOut = old.leftOut(of: comparison)
        self.init(comparison, old.direction) { difference, isMarked in
            marked(difference)?.isSame(as: difference) == true || isMarked && !isLeftOut(difference)
        }
    }

    // Returns what tells whether a row of a later result is something the person took the mark from, by its path: itself, or
    // a folder above it that was left with nothing marked inside.
    private func leftOut(of later: FolderComparison, made: SyncDirection? = nil) -> (FolderDifference) -> Bool {
        let row = leaves(later, made: made) { $0.startsMarked && !$0.isMarked }
        var starting = [Int](repeating: 0, count: rows.count)
        var emptied: Set<Int> = []
        // Backwards, what is inside a folder comes before it.
        for id in rows.indices.reversed() {
            if rows[id].isLeaf {
                starting[id] = rows[id].startsMarked ? 1 : 0
            }
            if rows[id].parent >= 0 {
                starting[rows[id].parent] += starting[id]
            }
            if let folder = comparison.differences[id].folder, starting[id] > 0, marked(id) == 0 {
                emptied.insert(folder)
            }
        }
        guard !emptied.isEmpty else {
            return { row($0) != nil }
        }
        var isInside: [Bool] = []
        for (folder, known) in zip(later.folders, KnownFolders(comparison.folders).positions(of: later.folders, made: made)) {
            isInside.append(folder.parent.map { isInside[$0] } ?? false || known.map(emptied.contains) ?? false)
        }
        return { [isInside] in
            isInside[$0.parent] || $0.folder.map { isInside[$0] } ?? false || row($0) != nil
        }
    }

    // Returns what finds, for a row of a later result, the one with its path that held a mark of its own here, among those
    // chosen; with none chosen nothing is worked out.
    private func leaves(
        _ later: FolderComparison, made: SyncDirection? = nil, _ isChosen: (Row) -> Bool
    ) -> (FolderDifference) -> FolderDifference? {
        var chosen: [ComparedName: Int] = [:]
        for id in rows.indices where rows[id].isLeaf && isChosen(rows[id]) {
            let row = comparison.differences[id]
            chosen[ComparedName(folder: row.parent, local: row.local?.name, remote: row.remote?.name)] = id
        }
        guard !chosen.isEmpty else {
            return { _ in nil }
        }
        let folders = KnownFolders(comparison.folders).positions(of: later.folders, made: made)
        return { [differences = comparison.differences] row in
            folders[row.parent].flatMap { chosen[ComparedName(folder: $0, local: row.local?.name, remote: row.remote?.name)] }.map { differences[$0] }
        }
    }

    // `choice` tells whether a row that holds a mark of its own is marked, from whether it starts so in the direction.
    private init(_ comparison: FolderComparison, _ direction: SyncDirection, choice: (FolderDifference, Bool) -> Bool) {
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
            let isKnown = row.isFolder || Self.isKnown(looked) && (meaning != .changed || Self.isKnown(difference.destination(direction)))
            row.canMark = meaning != .notCompared && isKnown && !refused.contains(id)
            let isMarked = meaning == .new || meaning == .changed && !comparison.datesSayNothing && difference.isNewerAtSource(direction)
            row.startsMarked = row.canMark && isMarked
            row.isMarked = row.canMark && choice(difference, isMarked)
            rows.append(row)
        }
        // Backwards, what is inside a folder comes before it.
        for id in rows.indices.reversed() {
            if !rows[id].isLeaf {
                rows[id].canMark = rows[id].markable > 0
                rows[id].isMarked = false
            }
            if rows[id].isLeaf, rows[id].canMark {
                sum(rows[id].meaning) { $0.markable += 1 }
                starting += rows[id].startsMarked ? 1 : 0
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
                rows[parent].total += rows[id].isLeaf ? 1 : rows[id].total
            }
        }
    }

    // Whether enough is said of a file to know it again.
    private static func isKnown(_ file: ComparedFile?) -> Bool {
        file.map { SyncPlan.Facts($0).isKnown && $0.kind == .file } ?? false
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

    /// How much of what a folder has inside is marked, or `nil` if it is all of it or none, or it is no folder with something inside.
    ///
    /// What cannot be marked counts too: with a link inside, a folder is never deleted whole.
    public func part(of id: Int) -> (marked: Int, of: Int)? {
        guard rows.indices.contains(id), !rows[id].isLeaf, rows[id].marked > 0, rows[id].marked < rows[id].total else {
            return nil
        }
        return (rows[id].marked, rows[id].total)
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

    /// Marks what can be marked of some rows or, if all of it is marked already, takes its marks away.
    public mutating func toggle(_ ids: [Int]) {
        let markable = ids.filter(canMark)
        let on = !markable.allSatisfy { self[$0] == .on }
        for id in markable {
            set(id, on)
        }
    }

    /// Tells whether anything a filter lets through can be marked.
    public func canMark(_ filter: ComparisonFilter) -> Bool {
        sums(filter).contains { $0.markable > 0 }
    }

    /// The mark of everything a filter lets through that can be marked, taken together.
    public subscript(filter: ComparisonFilter) -> Mark {
        let sums = sums(filter)
        let marked = sums.reduce(0) { $0 + $1.files + $1.folders }
        return marked == 0 ? .off : marked == sums.reduce(0) { $0 + $1.markable } ? .on : .mixed
    }

    /// Marks everything a filter lets through that can be marked, or takes its marks away, whatever a closed folder hides.
    public mutating func set(_ filter: ComparisonFilter, _ on: Bool) {
        for id in rows.indices where rows[id].isLeaf && filter.shows(rows[id].meaning) {
            set(id, on)
        }
    }

    // What the mark of everything is about: when the dates say nothing and all there is to mark is what is different on both
    // sides, that, as with its own filter. Otherwise nothing could be marked at once, and the filters do not show.
    private func meant(_ filter: ComparisonFilter) -> ComparisonFilter {
        filter == .all && comparison.datesSayNothing && new.markable == 0 && deleted.markable == 0 ? .changed : filter
    }

    /// Tells whether `toggle` leaves something a filter lets through to be marked by itself, or with another filter.
    public func isSelective(_ filter: ComparisonFilter) -> Bool {
        meant(filter) == .all
    }

    /// Marks everything a filter lets through or, if nothing is left to mark, takes its marks away.
    ///
    /// Of everything there is, it marks only what the direction starts with: what would be deleted or is newer where it would be
    /// written over is marked by itself, or with the filter of its kind, and never in passing.
    public mutating func toggle(_ filter: ComparisonFilter) {
        let filter = meant(filter)
        guard filter == .all else {
            return set(filter, self[filter] != .on)
        }
        let left = rows.indices.filter { rows[$0].isLeaf && rows[$0].startsMarked && !rows[$0].isMarked }
        guard !left.isEmpty else {
            return set(.all, false)
        }
        for id in left {
            set(id, true)
        }
    }

    /// Tells whether `toggle` would change anything.
    public func canToggle(_ filter: ComparisonFilter) -> Bool {
        let filter = meant(filter)
        return filter == .all ? starting > 0 || self[.all] != .off : canMark(filter)
    }

    /// What is marked, whatever a filter or a closed folder hides of it.
    public var totals: Totals {
        Totals(new: new.count, replaced: replaced.count, deleted: deleted.count, replacedNewer: replacedNewer)
    }

    /// The rows marked by themselves, by path: files, and folders with nothing inside.
    var markedLeaves: [Int] {
        rows.indices.filter { rows[$0].isLeaf && rows[$0].isMarked }
    }

    private func markable(_ id: Int) -> Int {
        rows[id].isLeaf ? (rows[id].canMark ? 1 : 0) : rows[id].markable
    }

    private func marked(_ id: Int) -> Int {
        rows[id].isLeaf ? (rows[id].isMarked ? 1 : 0) : rows[id].marked
    }

    private func sums(_ filter: ComparisonFilter) -> [Sum] {
        [(SyncMeaning.new, new), (.changed, replaced), (.extra, deleted)].filter { filter.shows($0.0) }.map(\.1)
    }

    private mutating func sum(_ meaning: SyncMeaning, _ change: (inout Sum) -> Void) {
        switch meaning {
        case .new: change(&new)
        case .changed: change(&replaced)
        case .extra: change(&deleted)
        case .notCompared: break
        }
    }

    private mutating func add(_ row: Row, _ on: Bool) {
        sum(row.meaning) { Self.add(row, on, to: &$0) }
        if row.meaning == .changed, row.isNewer {
            replacedNewer += on ? 1 : -1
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
