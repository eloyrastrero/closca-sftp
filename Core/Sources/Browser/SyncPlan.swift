// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core

/// What to do, in order, to make one side like the other: only what the person saw and marked.
///
/// Every path is inside the folder compared of its side, written as that side writes it.
public struct SyncPlan: Equatable, Sendable {
    /// What was seen of a file or a folder, which it has to be still when its turn comes.
    public struct Facts: Equatable, Sendable {
        public let kind: FileItem.Kind
        public let size: UInt64?
        /// The time of the last change, in seconds since 1970 UTC.
        public let modified: UInt32?

        init(kind: FileItem.Kind, size: UInt64?, modified: UInt32?) {
            self.kind = kind
            self.size = size
            self.modified = modified
        }

        init(_ file: ComparedFile) {
            self.init(kind: file.kind, size: file.size, modified: file.modified)
        }

        init(_ attributes: FileAttributes) {
            self.init(kind: FileMode.kind(of: attributes.permissions), size: attributes.size, modified: attributes.times?.modified)
        }

        init(_ entry: LocalEntry) {
            let entry = DestinationEntry(entry)
            self.init(kind: entry.kind, size: entry.size, modified: entry.modified)
        }

        /// Tells whether something is still what was seen: a folder, or a file with the same size and date.
        ///
        /// The date of a folder does not count: it changes when something inside it is deleted.
        func isStill(_ now: Facts) -> Bool {
            switch kind {
            case .directory: now.kind == .directory
            case .file: now == self
            case .link, .other, .unknown: false
            }
        }

        /// Tells whether it says enough to know the same thing again.
        var isKnown: Bool {
            kind == .directory || (kind == .file && size != nil && modified != nil)
        }
    }

    /// A folder to make.
    public struct Folder: Equatable, Sendable {
        public let source: RelativePath
        public let destination: RelativePath
    }

    /// A file to copy.
    public struct Copy: Equatable, Sendable {
        public let source: RelativePath
        public let destination: RelativePath
        /// What was seen of the file in the source.
        public let from: Facts
        /// What was seen of the file it takes the place of; `nil` when nothing had its name.
        public let replacing: Facts?
    }

    /// Something to delete at the destination.
    public struct Deletion: Equatable, Sendable {
        public let destination: RelativePath
        /// The same path as the source writes it, where there has to be nothing still.
        public let absentInSource: RelativePath
        /// How many folders of the path, from the outermost, are on both sides: the name after them is what the source does not have.
        public let shared: Int
        public let facts: Facts
        public let isFolder: Bool
        /// For a folder, how many of the deletions just before it are of what it has inside.
        public let inside: Int
    }

    /// A file of the destination that gets the date of the source.
    public struct DateChange: Equatable, Sendable {
        public let destination: RelativePath
        /// What was seen of the file.
        public let facts: Facts
        /// The date it gets, in seconds since 1970 UTC.
        public let modified: UInt32
    }

    public let direction: SyncDirection
    /// Where it is carried out, and nowhere else.
    public let place: SyncPlace
    /// The folders to make, each before those inside it.
    public private(set) var folders: [Folder] = []
    public private(set) var copies: [Copy] = []
    /// What to delete, each folder after what is inside it.
    public private(set) var deletions: [Deletion] = []
    public private(set) var dates: [DateChange] = []

    /// Tells whether there is nothing to do.
    public var isEmpty: Bool {
        folders.isEmpty && copies.isEmpty && deletions.isEmpty && dates.isEmpty
    }

    /// Tells whether it only sets dates.
    var isOnlyDates: Bool {
        !dates.isEmpty && folders.isEmpty && copies.isEmpty && deletions.isEmpty
    }

    /// The folder copied from: that of this Mac, or that of the server as it was resolved.
    var source: FilePath {
        direction == .upload ? place.local : place.resolved
    }

    /// The folder that is made like it.
    var destination: FilePath {
        direction == .upload ? place.resolved : place.local
    }

    /// Creates a plan from its parts, for the tests.
    init(_ direction: SyncDirection, at place: SyncPlace, folders: [Folder] = [], copies: [Copy] = [], deletions: [Deletion] = [], dates: [DateChange] = []) {
        self.direction = direction
        self.place = place
        self.folders = folders
        self.copies = copies
        self.deletions = deletions
        self.dates = dates
    }

    /// Creates the plan of what is marked, in the direction of the marks, where their comparison was made.
    public init(_ marks: SyncMarks, at place: SyncPlace) {
        direction = marks.direction
        self.place = place
        let comparison = marks.comparison
        let paths = FolderPaths(comparison, direction)
        for difference in comparison.differences where marks[difference.id] != .off {
            guard let source = difference.source(direction) else {
                continue
            }
            let from = paths.source[difference.parent].appending(source.name)
            switch difference.meaning(direction) {
            case .new where difference.folder != nil:
                folders.append(Folder(source: from, destination: paths.destination[difference.parent].appending(source.name)))
            case .new, .changed:
                let replaced = difference.destination(direction)
                copies.append(Copy(
                    source: from, destination: paths.destination[difference.parent].appending(replaced?.name ?? source.name),
                    from: Facts(source), replacing: replaced.map(Facts.init)
                ))
            case .extra, .notCompared:
                break
            }
        }
        // Backwards, what is inside a folder comes before it.
        var isWhole = [Bool](repeating: true, count: comparison.folders.count)
        var inside = [Int](repeating: 0, count: comparison.folders.count)
        for difference in comparison.differences.reversed() {
            guard difference.meaning(direction) == .extra, marks[difference.id] != .off, let file = difference.destination(direction),
                  difference.folder.map({ isWhole[$0] }) ?? true else {
                isWhole[difference.parent] = false
                inside[difference.parent] += difference.folder.map { inside[$0] } ?? 0
                continue
            }
            let within = difference.folder.map { inside[$0] } ?? 0
            deletions.append(Deletion(
                destination: paths.destination[difference.parent].appending(file.name),
                absentInSource: paths.source[difference.parent].appending(file.name),
                shared: paths.shared[difference.parent], facts: Facts(file), isFolder: difference.folder != nil, inside: within
            ))
            inside[difference.parent] += within + 1
        }
    }

    /// Creates a plan that only gives the files of the destination the date of the source: those with the same size and another date.
    ///
    /// The differences are of the comparison, or were before their contents turned out to be the same.
    public init(settingDatesOf differences: [FolderDifference], in comparison: FolderComparison, at place: SyncPlace, _ direction: SyncDirection) {
        self.direction = direction
        self.place = place
        let paths = FolderPaths(comparison, direction)
        dates = differences.compactMap { difference in
            guard difference.finding == .date, let file = difference.destination(direction), file.kind == .file,
                  let modified = difference.source(direction)?.modified else {
                return nil
            }
            return DateChange(destination: paths.destination[difference.parent].appending(file.name), facts: Facts(file), modified: modified)
        }
    }

    // The path of each folder of a comparison on both sides; one that is on one side only has on the other the name it would have.
    private struct FolderPaths {
        var source: [RelativePath] = []
        var destination: [RelativePath] = []
        // How many folders of the path are on both sides.
        var shared: [Int] = []

        init(_ comparison: FolderComparison, _ direction: SyncDirection) {
            for folder in comparison.folders {
                let (here, there) = direction == .upload ? (folder.local, folder.remote) : (folder.remote, folder.local)
                guard let parent = folder.parent, let inSource = here ?? there, let inDestination = there ?? here else {
                    source.append(RelativePath([]))
                    destination.append(RelativePath([]))
                    shared.append(0)
                    continue
                }
                source.append(source[parent].appending(inSource))
                destination.append(destination[parent].appending(inDestination))
                shared.append(shared[parent] + (here != nil && there != nil ? 1 : 0))
            }
        }
    }
}
