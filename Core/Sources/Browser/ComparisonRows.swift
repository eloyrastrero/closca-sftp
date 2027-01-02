// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Dispatch

/// The differences a filter lets through.
public enum ComparisonFilter: Sendable, CaseIterable {
    case all, new, changed, extra, notCompared

    func shows(_ meaning: SyncMeaning) -> Bool {
        switch self {
        case .all: true
        case .new: meaning == .new
        case .changed: meaning == .changed
        case .extra: meaning == .extra
        case .notCompared: meaning == .notCompared
        }
    }
}

/// The differences a person asks to see, by where things are: what it shows does not depend on the direction.
public enum ComparisonScope: Sendable, CaseIterable {
    case all, onlyLocal, onlyRemote, different, notCompared

    /// The filter that lets the same through when one side is made like the other.
    public func filter(_ direction: SyncDirection) -> ComparisonFilter {
        switch self {
        case .all: .all
        case .onlyLocal: direction == .upload ? .new : .extra
        case .onlyRemote: direction == .upload ? .extra : .new
        case .different: .changed
        case .notCompared: .notCompared
        }
    }
}

/// A row of a comparison: a folder that is on one side only, with what it has inside, or a difference by itself.
public struct ComparisonRow: Equatable, Sendable, Identifiable {
    /// The position of its difference in `FolderComparison.differences`.
    public let id: Int
    /// The files of the folder that are on that side only, at any depth, whatever the filter lets through; 1 for a file.
    public let files: Int
    /// The bytes those files say they have.
    public let bytes: UInt64
    /// What the filter lets through of what is directly inside it.
    public let children: [ComparisonRow]
}

/// The rows of a comparison for each direction and filter, and how many things each has.
///
/// It is worked out once, off the main thread: a hundred thousand differences would freeze the window.
struct ComparisonRows: Sendable {
    private struct Key: Hashable {
        let direction: SyncDirection
        let filter: ComparisonFilter
    }

    private var rows: [Key: [ComparisonRow]] = [:]
    private var counts: [Key: Int] = [:]

    /// What there is to read to look at the contents of the files with another date or size.
    let listed: ContentSelection.Total
    /// What there is to read to look at the contents of the files with the same size and date, if they were listed.
    let same: ContentSelection.Total

    /// Works out every row of a comparison.
    init(_ comparison: FolderComparison) {
        dispatchPrecondition(condition: .notOnQueue(.main))
        listed = ContentSelection(comparison, includingSame: false).total
        same = ContentSelection.Total(comparison.unchecked)
        // By folder: the files that are inside it at any depth, and whether it has anything.
        var files = [Int](repeating: 0, count: comparison.folders.count)
        var bytes = [UInt64](repeating: 0, count: comparison.folders.count)
        var hasSomething = [Bool](repeating: false, count: comparison.folders.count)
        // Backwards, what is inside a folder comes before it.
        for difference in comparison.differences.reversed() {
            let (count, size) = Self.weight(of: difference, files, bytes)
            files[difference.parent] += count
            bytes[difference.parent] = bytes[difference.parent].addingClamped(size)
            hasSomething[difference.parent] = true
        }
        for direction in SyncDirection.allCases {
            for difference in comparison.differences where difference.folder.map({ !hasSomething[$0] }) ?? true {
                let meaning = difference.meaning(direction)
                for filter in ComparisonFilter.allCases where filter.shows(meaning) {
                    counts[Key(direction: direction, filter: filter), default: 0] += 1
                }
            }
            for filter in ComparisonFilter.allCases {
                rows[Key(direction: direction, filter: filter)] = Self.rows(comparison, direction, filter, files, bytes)
            }
        }
    }

    /// The rows a filter lets through, by path.
    func rows(_ filter: ComparisonFilter, _ direction: SyncDirection) -> [ComparisonRow] {
        rows[Key(direction: direction, filter: filter)] ?? []
    }

    /// How many files, empty folders and things not compared a filter lets through; a folder counts by what it has inside.
    func count(_ filter: ComparisonFilter, _ direction: SyncDirection) -> Int {
        counts[Key(direction: direction, filter: filter)] ?? 0
    }

    // The files on one side only a difference stands for, and their bytes.
    private static func weight(of difference: FolderDifference, _ files: [Int], _ bytes: [UInt64]) -> (files: Int, bytes: UInt64) {
        if let folder = difference.folder {
            return (files[folder], bytes[folder])
        }
        switch difference.finding {
        case .onlyLocal, .onlyRemote:
            return (1, (difference.local ?? difference.remote)?.size ?? 0)
        default:
            return (0, 0)
        }
    }

    private static func rows(
        _ comparison: FolderComparison, _ direction: SyncDirection, _ filter: ComparisonFilter, _ files: [Int], _ bytes: [UInt64]
    ) -> [ComparisonRow] {
        let shown = comparison.differences.map { filter.shows($0.meaning(direction)) }
        // The folders that have a row of their own, which what is inside them hangs from.
        var hasRow = [Bool](repeating: false, count: comparison.folders.count)
        for difference in comparison.differences {
            if let folder = difference.folder {
                hasRow[folder] = shown[difference.id]
            }
        }
        var inside = [[ComparisonRow]](repeating: [], count: comparison.folders.count)
        var top: [ComparisonRow] = []
        for difference in comparison.differences.reversed() where shown[difference.id] {
            let (count, size) = weight(of: difference, files, bytes)
            var children: [ComparisonRow] = []
            if let folder = difference.folder {
                swap(&children, &inside[folder])
                children.reverse()
            }
            let row = ComparisonRow(id: difference.id, files: count, bytes: size, children: children)
            if hasRow[difference.parent] {
                inside[difference.parent].append(row)
            } else {
                top.append(row)
            }
        }
        return top.reversed()
    }
}
