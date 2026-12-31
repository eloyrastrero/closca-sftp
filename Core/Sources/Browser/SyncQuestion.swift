// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// Something carrying out some marks does, with how many files and empty folders it does it to.
public enum SyncAction: Equatable, Sendable {
    /// Copies what the destination does not have.
    case add(Int)
    case replace(Int)
    case delete(Int)
}

extension SyncMarks.Totals {
    /// What carrying them out does, in the order it is said; empty when nothing is marked.
    public var actions: [SyncAction] {
        var actions: [SyncAction] = []
        for (count, action) in [(new, SyncAction.add), (replaced, SyncAction.replace), (deleted, SyncAction.delete)] where !count.isEmpty {
            actions.append(action(count.files + count.folders))
        }
        return actions
    }
}

/// What the person is asked before some marks are carried out: about what would be deleted, and what would be written over
/// having a later date than what takes its place.
public struct SyncQuestion: Equatable, Sendable {
    /// Some of the things asked about, by the paths they are shown with, and how many there are.
    public struct Names: Equatable, Sendable {
        public fileprivate(set) var first: [String] = []
        public fileprivate(set) var count = 0

        /// How many are not among the first ones.
        public var more: Int {
            count - first.count
        }

        fileprivate mutating func add(_ path: @autoclosure () -> String) {
            count += 1
            if first.count < SyncQuestion.namesKept {
                first.append(path())
            }
        }
    }

    /// The most paths kept of each kind.
    public static let namesKept = 5

    /// What saying yes does, which the button to confirm says.
    public enum Confirmation: Equatable, Sendable {
        /// It copies, over something or not, and deletes.
        case copyAndDelete
        case delete
        /// It deletes nothing, and writes over something newer.
        case replace
    }

    public let direction: SyncDirection
    public let confirmation: Confirmation
    /// The files and empty folders that would be deleted.
    public private(set) var deleted = Names()
    /// The files that would be written over and are newer than what takes their place.
    public private(set) var newer = Names()

    /// Says what to ask before some marks are carried out, or returns `nil` when there is nothing to ask.
    public init?(_ marks: SyncMarks) {
        let totals = marks.totals
        guard !totals.deleted.isEmpty || totals.replacedNewer > 0 else {
            return nil
        }
        direction = marks.direction
        confirmation = totals.deleted.isEmpty ? .replace : totals.new.isEmpty && totals.replaced.isEmpty ? .delete : .copyAndDelete
        for id in marks.markedLeaves {
            let difference = marks.comparison.differences[id]
            var path: String {
                let path = marks.comparison.shownPath(of: difference)
                return (path.folders + [path.name]).joined(separator: "/")
            }
            if difference.meaning(direction) == .extra {
                deleted.add(path)
            } else if difference.isNewerAtDestination(direction) {
                newer.add(path)
            }
        }
    }
}
