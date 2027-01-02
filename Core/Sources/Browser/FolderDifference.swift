// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core

/// What is known of a name on one side of a comparison.
public struct ComparedFile: Equatable, Sendable {
    /// The name as this side writes it.
    public let name: FileName
    public let kind: FileItem.Kind
    /// The size in bytes, if this side says it.
    public let size: UInt64?
    /// The time of the last change, in seconds since 1970 UTC, if this side says it.
    public let modified: UInt32?

    /// Creates what is known of a name.
    public init(name: FileName, kind: FileItem.Kind, size: UInt64? = nil, modified: UInt32? = nil) {
        self.name = name
        self.kind = kind
        self.size = size
        self.modified = modified
    }

    init(name: FileName, attributes: FileAttributes) {
        self.init(name: name, kind: FileMode.kind(of: attributes.permissions), size: attributes.size, modified: attributes.times?.modified)
    }

    /// Returns the same file with another kind, once something better than its listing has said it.
    func with(kind: FileItem.Kind) -> ComparedFile {
        ComparedFile(name: name, kind: kind, size: size, modified: modified)
    }
}

/// Which side is made like the other.
public enum SyncDirection: Sendable, CaseIterable {
    case upload, download
}

/// What a difference means for a direction.
public enum SyncMeaning: Sendable, CaseIterable {
    /// It is only on the side that is copied from.
    case new
    case changed
    /// It is only on the side that would be written.
    case extra
    /// Nothing is said of what it holds, and nothing would be done with it.
    case notCompared
}

/// Something that is not the same in the two folders compared.
public struct FolderDifference: Equatable, Sendable, Identifiable {
    /// A side of the comparison.
    public typealias Side = NewName.Side

    /// Why a folder says nothing of what it has inside.
    public enum Unread: Equatable, Sendable {
        case failed(OperationFailure)
        /// The listing ended without an error, and nothing shows that what it listed is all there is.
        case hidden
        /// The same name came twice.
        case repeatedName
        /// It is below the deepest level a comparison goes to, or its path is longer than any system takes.
        case tooDeep
        /// It has more names than a comparison takes of one folder.
        case tooLarge
    }

    /// What is not the same.
    public enum Finding: Equatable, Sendable {
        case onlyLocal, onlyRemote
        case size
        /// The same size and another date.
        case date
        /// The same size and date, and another content: both were read.
        case content
        /// The same size and date, and nobody has looked at the contents; only in `FolderComparison.unchecked`, never among the differences.
        case unchecked
        /// The size or the date of one side is not known.
        case unknown
        /// A file on one side and a folder on the other.
        case otherKind
        /// This Mac takes both names for the same one, and the server does not.
        case otherCase
        /// On this Mac it would have the name of another one of the same folder.
        case clashes
        case link
        /// A named pipe, a socket, a device, or something whose kind cannot be read.
        case special
        case unread(Side, Unread)
    }

    /// Its position in the result.
    public let id: Int
    /// The folder it is in, a position in `FolderComparison.folders`.
    public let parent: Int
    public let local: ComparedFile?
    public let remote: ComparedFile?
    public let finding: Finding
    /// For a folder that is on one side only, its position in `FolderComparison.folders`: what is inside it hangs from there.
    public let folder: Int?

    /// Compares two files by size and date; `nil` when both are the same, which does not say that what they hold is.
    static func finding(local: ComparedFile, remote: ComparedFile) -> Finding? {
        if let here = local.size, let there = remote.size, here != there {
            return .size
        }
        guard local.size != nil, remote.size != nil, let here = local.modified, let there = remote.modified else {
            return .unknown
        }
        return here == there ? nil : .date
    }

    /// Returns the same files with another finding and another position.
    func with(finding: Finding? = nil, id: Int) -> FolderDifference {
        FolderDifference(id: id, parent: parent, local: local, remote: remote, finding: finding ?? self.finding, folder: folder)
    }

    /// Tells whether the same was seen of both sides, wherever it is in its result.
    func isSame(as other: FolderDifference) -> Bool {
        finding == other.finding && local == other.local && remote == other.remote
    }

    /// Tells what it means when one side is made like the other.
    public func meaning(_ direction: SyncDirection) -> SyncMeaning {
        switch finding {
        case .onlyLocal: direction == .upload ? .new : .extra
        case .onlyRemote: direction == .download ? .new : .extra
        case .size, .date, .content, .unknown: .changed
        case .unchecked, .otherKind, .otherCase, .clashes, .link, .special, .unread: .notCompared
        }
    }

    /// The side with the later date of a file that is on both, or `nil` if they are the same or something of it is not known.
    public var newerSide: Side? {
        guard finding == .size || finding == .date, let here = local?.modified, let there = remote?.modified, here != there else {
            return nil
        }
        return here > there ? .local : .remote
    }

    /// Tells whether the side that would be written has the later date; never of a file about which something is not known.
    public func isNewerAtDestination(_ direction: SyncDirection) -> Bool {
        newerSide == (direction == .upload ? .remote : .local)
    }

    /// Why its name cannot be copied that way, if it cannot: what this Mac does not take, or what the app marks.
    public func refusal(_ direction: SyncDirection) -> SkipReason? {
        switch direction {
        case .upload: local.flatMap { DisplayName.text(for: $0.name.bytes).isSuspicious ? .suspiciousName : nil }
        case .download: remote.flatMap { MacName.refusal(of: $0.name) }
        }
    }
}

/// A folder with something different inside, as each side writes it; one that is on one side only has no name on the other.
public struct ComparedFolder: Equatable, Sendable {
    /// The folder it is in, a position in `FolderComparison.folders`; the first one, the root, has none and no names.
    public let parent: Int?
    public let local: FileName?
    public let remote: FileName?
}

/// What tells a name of a comparison from every other one of it: the folder it is in and how each side writes it.
struct ComparedName: Hashable {
    /// The position of the folder.
    let folder: Int
    let local: FileName?
    let remote: FileName?
}

/// The folders of a comparison by their names, to find in it those of a later one of the same two folders.
struct KnownFolders: Sendable {
    private var positions: [ComparedName: Int] = [:]

    /// Takes the folders of a comparison.
    init(_ folders: [ComparedFolder]) {
        for (index, folder) in folders.enumerated() {
            if let parent = folder.parent {
                positions[ComparedName(folder: parent, local: folder.local, remote: folder.remote)] = index
            }
        }
    }

    /// Returns the position each folder of the later comparison had in this one, or `nil` for one that was not there.
    ///
    /// With `made`, one that is on both sides now is also the one that was only on the side copied from in that direction.
    func positions(of later: [ComparedFolder], made: SyncDirection? = nil) -> [Int?] {
        var found: [Int?] = []
        found.reserveCapacity(later.count)
        for folder in later {
            guard let parent = folder.parent else {
                found.append(0)
                continue
            }
            found.append(found[parent].flatMap { parent in
                let same = positions[ComparedName(folder: parent, local: folder.local, remote: folder.remote)]
                guard same == nil, let made, folder.local != nil, folder.remote != nil else {
                    return same
                }
                return positions[ComparedName(
                    folder: parent, local: made == .upload ? folder.local : nil, remote: made == .upload ? nil : folder.remote
                )]
            })
        }
        return found
    }
}

/// What is not the same in two folders, by path, each folder before what is inside it.
public struct FolderComparison: Equatable, Sendable {
    public let folders: [ComparedFolder]
    public let differences: [FolderDifference]
    /// The files with the same size and date on both sides, whose contents nobody has looked at.
    public let sameFiles: Int
    /// The files found, those on both sides counted once.
    public let filesSeen: Int
    /// The folders read, the two compared among them and those on both sides counted once.
    public let foldersSeen: Int
    /// The names left out, by the list or always, those on both sides counted once.
    public let excluded: Int
    /// The files with another date whose contents were read and are the same; they are no longer among the differences.
    public internal(set) var identical: [FolderDifference] = []
    /// What each of them was on this Mac when it was read, by its `id`.
    var identicalVersions: [Int: LocalVersion] = [:]
    /// The files of another size whose contents were read and are the same text with other line endings.
    ///
    /// They are no longer among the differences, so nothing can be marked of them; and they are not identical, so nothing is
    /// said of their dates.
    public internal(set) var sameText: [FolderDifference] = []
    /// What each of them was on this Mac when it was read, by its `id`.
    var sameTextVersions: [Int: LocalVersion] = [:]
    /// Whether most of the files with another date or size were the same once read.
    ///
    /// The later date then says when a side was copied, as that of a clone does, and not which one has the last change.
    public internal(set) var datesSayNothing = false
    /// How many files with the same size and date were read and are the same.
    public internal(set) var identicalSame = 0
    /// The files with the same size and date, by path, if the comparison was asked to list them; `sameFiles` counts them too.
    ///
    /// Their `id` is how many differences go before them by path.
    var unchecked: [FolderDifference] = []

    /// How many files have to be the same for their dates to say nothing: a few may have been saved with nothing changed.
    static let fewestToDistrustDates = 10

    /// Tells whether every file with the same size and date is listed.
    var listsSame: Bool {
        unchecked.count == sameFiles
    }

    /// Returns the path of a difference inside the folder compared, as one side writes it, or `nil` if it is not there.
    public func path(of difference: FolderDifference, on side: FolderDifference.Side) -> RelativePath? {
        guard let name = (side == .local ? difference.local : difference.remote)?.name else {
            return nil
        }
        var names = [name]
        var next = folders[difference.parent]
        while let parent = next.parent {
            guard let name = side == .local ? next.local : next.remote else {
                return nil
            }
            names.append(name)
            next = folders[parent]
        }
        return RelativePath(names.reversed())
    }
}
