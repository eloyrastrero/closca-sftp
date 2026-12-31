// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation

/// Compares a folder of this Mac with one of the server, with everything inside, and writes nothing on either side.
///
/// A folder that was not read whole, on either side, says nothing of what it has inside: it is one difference, `unread`, and
/// there is none below it. What is the same is counted and forgotten, so what it holds grows with the differences
/// and the folders not read yet, and both have a limit.
struct ComparisonWalk {
    /// How much it takes before it stops: the server chooses what it sends.
    struct Limits {
        /// The names read, of both sides.
        var names = 1_000_000
        /// The bytes of the names read, of both sides.
        var nameBytes = 64 * 1_024 * 1_024
        var differences = 100_000
        /// The bytes of what is kept: the differences, their folders and the folders not read yet.
        var keptBytes = 64 * 1_024 * 1_024
        /// The deepest level a folder is read at; the ones compared are level 0.
        var depth = 64
        /// The names of one folder on one side.
        var namesInFolder = 200_000
        /// The bytes of the path of a folder.
        var pathBytes = 16 * 1_024
        /// The bytes each thing kept takes besides its names.
        var perNameCost = 256
        /// The bytes of a path of the server from which its listings are not trusted to say all the names: OpenSSH leaves
        /// out without a word those whose path does not fit in what its system takes, 1024 bytes on some.
        var surePathBytes = 900

        static let standard = Limits()
    }

    /// Why there is no result.
    enum Stop: Error, Equatable {
        case tooManyNames
        case tooManyDifferences
        case connectionLost
        case canceled
        /// One of the two folders compared could not be read whole.
        case unreadableRoot(FolderDifference.Side, FolderDifference.Unread)
    }

    /// How far it has gone.
    struct Progress: Equatable, Sendable {
        var files = 0
        var folders = 0
        /// The folders found and not read yet.
        var foldersPending = 0
    }

    let local: FilePath
    let remote: FilePath
    let exclusions: ExclusionList
    let foldsCase: Bool
    /// Whether it also gives the files with the same size and date, one by one.
    let listsSame: Bool
    let limits: Limits

    /// Creates the comparison of two folders; `foldsCase` says that the disk of this Mac does not tell capitals apart.
    init(
        local: FilePath, remote: FilePath, excluding exclusions: ExclusionList, foldsCase: Bool, listsSame: Bool = false,
        limits: Limits = .standard
    ) {
        self.local = local
        self.remote = remote
        self.exclusions = exclusions
        self.foldsCase = foldsCase
        self.listsSame = listsSame
        self.limits = limits
    }

    /// Compares the two folders, calling `progress` after each one read.
    ///
    /// - Throws: Only `Stop`.
    func run(
        session: SFTPSession, on source: any DirectorySource, stop: StopFlag, progress: (Progress) -> Void = { _ in }
    ) throws -> FolderComparison {
        do {
            let openFolders = try session.limits(giveUp: { stop.isStopped }).comparedFolders
            let listings = RemoteListings(session: session, openFolders: openFolders, giveUp: { stop.isStopped })
            defer { listings.close() }
            let run = ComparisonRun(self, listings: listings, source: source, stop: stop)
            return try run.compare(progress)
        } catch let stop as Stop {
            throw stop
        } catch SFTPError.gaveUp {
            throw Stop.canceled
        } catch {
            throw Stop.connectionLost
        }
    }
}

// A comparison under way, on the thread of its worker.
private final class ComparisonRun {
    private typealias Stop = ComparisonWalk.Stop
    private typealias Unread = FolderDifference.Unread

    // Which sides a folder is on.
    private enum Sides {
        case both, local, remote
    }

    // A folder found: the ones above it stay as long as something below them does.
    private final class Folder {
        let parent: Folder?
        let sides: Sides
        let local: ComparedFile?
        let remote: ComparedFile?
        let depth: Int
        // The bytes of its path on the server, or on this Mac for one that is only there.
        let pathBytes: Int
        // Its position among the folders kept, once there is a difference inside it.
        var index: Int?

        init(parent: Folder?, sides: Sides, local: ComparedFile?, remote: ComparedFile?, depth: Int, pathBytes: Int) {
            self.parent = parent
            self.sides = sides
            self.local = local
            self.remote = remote
            self.depth = depth
            self.pathBytes = pathBytes
        }
    }

    // A folder whose list the server is sending.
    private struct Reading {
        let folder: Folder
        var files: [ComparedFile] = []
        var names: Set<FileName> = []
    }

    // What the names of this Mac of a folder are, or why they cannot be told.
    private enum LocalList {
        case files([ComparedFile])
        case finding(FolderDifference.Finding, FileItem.Kind)
    }

    private struct Kept {
        let parent: Int
        let local: ComparedFile?
        let remote: ComparedFile?
        let finding: FolderDifference.Finding
        let folder: Int?
    }

    private let walk: ComparisonWalk
    private let limits: ComparisonWalk.Limits
    private let listings: RemoteListings
    private let source: any DirectorySource
    private let stop: StopFlag

    // The last found goes first, so that few wait at once.
    private var waitingLocal: [Folder] = []
    private var waitingRemote: [Folder] = []
    private var readings: [Int: Reading] = [:]
    private var lastTag = 0

    private var folders: [ComparedFolder] = []
    private var kept: [Kept] = []
    private var keptBytes = 0
    private var names = 0
    private var nameBytes = 0
    private var sameFiles = 0
    private var excluded = 0
    private var progress = ComparisonWalk.Progress()

    init(_ walk: ComparisonWalk, listings: RemoteListings, source: any DirectorySource, stop: StopFlag) {
        self.walk = walk
        limits = walk.limits
        self.listings = listings
        self.source = source
        self.stop = stop
    }

    func compare(_ report: (ComparisonWalk.Progress) -> Void) throws -> FolderComparison {
        let root = Folder(parent: nil, sides: .both, local: nil, remote: nil, depth: 0, pathBytes: walk.remote.bytes.count)
        root.index = 0
        folders = [ComparedFolder(parent: nil, local: nil, remote: nil)]
        waitingRemote = [root]
        while true {
            while let folder = waitingLocal.popLast() {
                release(folder)
                try readLocalOnly(folder)
                tell(report)
            }
            while listings.hasRoom, let folder = waitingRemote.popLast() {
                release(folder)
                lastTag += 1
                readings[lastTag] = Reading(folder: folder)
                listings.add(path(of: folder, on: .remote), tag: lastTag, isRoot: folder.parent == nil)
            }
            guard let event = try listings.next() else {
                break
            }
            try take(event)
            tell(report)
        }
        try checkStop()
        return ordered()
    }

    private func tell(_ report: (ComparisonWalk.Progress) -> Void) {
        progress.foldersPending = waitingLocal.count + waitingRemote.count + readings.count
        report(progress)
    }

    private func checkStop() throws {
        guard !stop.isStopped else {
            throw Stop.canceled
        }
    }

    // MARK: The server

    private func take(_ event: RemoteListings.Event) throws {
        switch event {
        case .part(let tag, let entries):
            try takePart(entries, tag: tag)
        case .ended(let tag):
            guard let reading = readings.removeValue(forKey: tag) else {
                return
            }
            try finish(reading)
        case .notFolder(let tag, let kind):
            guard let folder = readings.removeValue(forKey: tag)?.folder else {
                return
            }
            guard folder.parent != nil else {
                throw Stop.unreadableRoot(.remote, .failed(.browse(.notADirectory)))
            }
            try keep(folder, kind == .link ? .link : .special, remote: folder.remote?.with(kind: kind))
        case .failed(let tag, let problem):
            guard let folder = readings.removeValue(forKey: tag)?.folder else {
                return
            }
            try keepUnread(folder, .remote, problem)
        }
    }

    private func takePart(_ entries: [DirectoryEntry], tag: Int) throws {
        for entry in entries {
            try count(entry.name)
            guard readings[tag]?.names.insert(entry.name).inserted == true else {
                return try giveUpReading(tag, .repeatedName)
            }
            // The long name goes: it may be a quarter of a megabyte, and nothing here shows it.
            readings[tag]?.files.append(ComparedFile(name: entry.name, attributes: entry.attributes))
        }
        if let reading = readings[tag], reading.files.count > limits.namesInFolder {
            try giveUpReading(tag, .tooLarge)
        }
    }

    // Leaves a folder of the server halfway, with nothing said of what it had given.
    private func giveUpReading(_ tag: Int, _ problem: Unread) throws {
        listings.leave(tag)
        guard let folder = readings.removeValue(forKey: tag)?.folder else {
            return
        }
        try keepUnread(folder, .remote, problem)
    }

    // The list of the server is whole: reads that of this Mac, if it is there too, and compares them.
    private func finish(_ reading: Reading) throws {
        let folder = reading.folder
        guard folder.sides == .both else {
            try keepOneSided(folder)
            return try compare([], reading.files, in: folder)
        }
        switch try readLocal(folder) {
        case .finding(.unread(_, let problem), _):
            try keepUnread(folder, .local, problem)
        case .finding(let finding, let kind):
            try keep(folder, finding, local: folder.local?.with(kind: kind))
        case .files(let files):
            try compare(files, reading.files, in: folder)
        }
    }

    // MARK: This Mac

    private func readLocalOnly(_ folder: Folder) throws {
        switch try readLocal(folder) {
        case .finding(let finding, let kind):
            try keep(folder, finding, local: folder.local?.with(kind: kind))
        case .files(let files):
            try keepOneSided(folder)
            try compare(files, [], in: folder)
        }
    }

    private func readLocal(_ folder: Folder) throws -> LocalList {
        try checkStop()
        let path = path(of: folder, on: .local)
        var files: [ComparedFile] = []
        var seen: Set<FileName> = []
        do {
            if folder.parent != nil {
                // It was a folder when its own was listed; a link put in its place since is not followed.
                let kind = FileMode.kind(of: try source.linkAttributes(of: path).permissions)
                guard kind == .directory else {
                    return .finding(kind == .link ? .link : .special, kind)
                }
            }
            let cursor = try source.openListing(path)
            defer { source.closeListing(cursor) }
            while let part = try source.readListing(cursor, upTo: TreeWalk.partSize) {
                try checkStop()
                for item in part {
                    try count(item.name)
                    guard seen.insert(item.name).inserted else {
                        return .finding(.unread(.local, .repeatedName), .directory)
                    }
                    files.append(ComparedFile(name: item.name, kind: item.kind, size: item.size, modified: item.modified))
                }
                guard files.count <= limits.namesInFolder else {
                    return .finding(.unread(.local, .tooLarge), .directory)
                }
            }
        } catch let stop as Stop {
            throw stop
        } catch {
            return .finding(.unread(.local, .failed(OperationFailure(error))), .directory)
        }
        return .files(files)
    }

    // MARK: Comparing

    // Compares the whole lists of a folder; one that is on one side only has nothing on the other.
    private func compare(_ local: [ComparedFile], _ remote: [ComparedFile], in folder: Folder) throws {
        let pairs = NameMatch.pairs(local: local.map(\.name), remote: remote.map(\.name), foldsCase: walk.foldsCase)
        let localPath = folder.sides == .remote ? nil : path(of: folder, on: .local)
        let compared = pairs.filter { pair in
            let (here, there) = Self.positions(pair)
            // Left out on one side, it is on both: or what this Mac leaves out would be said to be only on the server.
            let isOut = here.map { isLeftOut(local[$0], in: localPath) } == true || there.map { isLeftOut(remote[$0], in: nil) } == true
            return !isOut
        }
        guard try !mayHideNames(compared, local, in: folder) else {
            return try keepUnread(folder, .remote, .hidden)
        }
        progress.folders += 1
        excluded += pairs.count - compared.count
        var remote = remote
        try askKinds(of: &remote, among: compared, in: folder)
        for pair in compared {
            let (here, there) = Self.positions(pair)
            try look(at: pair, here.map { local[$0] }, there.map { remote[$0] }, in: folder)
        }
    }

    // Tells whether the server may have left out of the list of a folder a name that this Mac has, for the length of its
    // path: it is asked about each, and has to say plainly that it is not there.
    private func mayHideNames(_ pairs: [NameMatch.Pair], _ local: [ComparedFile], in folder: Folder) throws -> Bool {
        guard folder.sides == .both else {
            return false
        }
        let path = path(of: folder, on: .remote)
        let long = pairs.compactMap { pair -> FileName? in
            guard case .onlyLocal(let position) = pair, path.bytes.count + 1 + local[position].name.bytes.count > limits.surePathBytes else {
                return nil
            }
            return local[position].name
        }
        guard !long.isEmpty else {
            return false
        }
        return try listings.look(count: long.count) { path.appending(long[$0]) }.contains { if case .absent = $0 { false } else { true } }
    }

    private static func positions(_ pair: NameMatch.Pair) -> (local: Int?, remote: Int?) {
        switch pair {
        case .both(let local, let remote), .otherCase(let local, let remote): (local, remote)
        case .onlyLocal(let local): (local, nil)
        case .onlyRemote(let remote), .clashes(let remote): (nil, remote)
        }
    }

    // Tells whether a file is never compared; one of this Mac comes with the folder it is in.
    private func isLeftOut(_ file: ComparedFile, in folder: FilePath?) -> Bool {
        ExclusionList.isAlwaysLeftOut(file.name, side: folder == nil ? .remote : .local)
            || walk.exclusions.excludes(file.name, foldsCase: walk.foldsCase)
            || folder.map { file.kind == .file && PartialName.isMarkedPartial(at: $0.appending(file.name).bytes) } == true
    }

    // Asks what the names listed without their kind are; one the server says nothing of stays without it.
    private func askKinds(of remote: inout [ComparedFile], among pairs: [NameMatch.Pair], in folder: Folder) throws {
        let unknown = pairs.compactMap { Self.positions($0).remote }.filter { remote[$0].kind == .unknown }
        guard !unknown.isEmpty else {
            return
        }
        let path = path(of: folder, on: .remote)
        let files = remote
        for (position, look) in zip(unknown, try listings.look(count: unknown.count) { path.appending(files[unknown[$0]].name) }) {
            if case .found(let attributes) = look {
                remote[position] = ComparedFile(name: files[position].name, attributes: attributes)
            }
        }
    }

    private func look(at pair: NameMatch.Pair, _ local: ComparedFile?, _ remote: ComparedFile?, in folder: Folder) throws {
        let kinds = [local?.kind, remote?.kind].compactMap(\.self)
        progress.files += kinds.contains(.file) ? 1 : 0
        switch pair {
        case .otherCase:
            return try keep(.otherCase, local, remote, in: folder)
        case .clashes:
            return try keep(.clashes, local, remote, in: folder)
        case .both, .onlyLocal, .onlyRemote:
            break
        }
        if kinds.contains(.link) {
            return try keep(.link, local, remote, in: folder)
        }
        if kinds.contains(.other) || kinds.contains(.unknown) {
            return try keep(.special, local, remote, in: folder)
        }
        switch (local, remote) {
        case (let local?, let remote?):
            guard local.kind == remote.kind else {
                return try keep(.otherKind, local, remote, in: folder)
            }
            if local.kind == .directory {
                try enter(.both, local, remote, in: folder)
            } else if let finding = FolderDifference.finding(local: local, remote: remote) {
                try keep(finding, local, remote, in: folder)
            } else {
                sameFiles += 1
                if walk.listsSame {
                    try keep(.unchecked, local, remote, in: folder)
                }
            }
        case (let local?, nil):
            if local.kind == .directory {
                try enter(.local, local, nil, in: folder)
            } else {
                try keep(.onlyLocal, local, nil, in: folder)
            }
        case (nil, let remote?):
            if remote.kind == .directory {
                try enter(.remote, nil, remote, in: folder)
            } else {
                try keep(.onlyRemote, nil, remote, in: folder)
            }
        case (nil, nil):
            break
        }
    }

    // Leaves a folder to be read in its turn, unless it is too deep.
    private func enter(_ sides: Sides, _ local: ComparedFile?, _ remote: ComparedFile?, in parent: Folder) throws {
        let name = (remote ?? local)?.name.bytes.count ?? 0
        let above = parent.parent == nil && sides == .local ? walk.local.bytes.count : parent.pathBytes
        let folder = Folder(
            parent: parent, sides: sides, local: local, remote: remote, depth: parent.depth + 1, pathBytes: above + 1 + name
        )
        guard folder.depth <= limits.depth, folder.pathBytes <= limits.pathBytes else {
            return try keepUnread(folder, sides == .local ? .local : .remote, .tooDeep)
        }
        keptBytes += cost(of: local, remote)
        guard keptBytes <= limits.keptBytes else {
            throw Stop.tooManyNames
        }
        if sides == .local {
            waitingLocal.append(folder)
        } else {
            waitingRemote.append(folder)
        }
    }

    // MARK: What is kept

    private func cost(of local: ComparedFile?, _ remote: ComparedFile?) -> Int {
        limits.perNameCost + (local?.name.bytes.count ?? 0) + (remote?.name.bytes.count ?? 0)
    }

    // Takes a folder that waited out of what is kept.
    private func release(_ folder: Folder) {
        if folder.parent != nil {
            keptBytes -= cost(of: folder.local, folder.remote)
        }
    }

    private func count(_ name: FileName) throws {
        names += 1
        nameBytes += name.bytes.count
        guard names <= limits.names, nameBytes <= limits.nameBytes else {
            throw Stop.tooManyNames
        }
    }

    // Keeps a folder that is on one side only, and was read whole, as a difference; what is inside it hangs from it.
    private func keepOneSided(_ folder: Folder) throws {
        guard let parent = folder.parent else {
            return
        }
        let index = try index(of: folder)
        try keep(folder.sides == .local ? .onlyLocal : .onlyRemote, folder.local, folder.remote, in: parent, folder: index)
    }

    private func keepUnread(_ folder: Folder, _ side: FolderDifference.Side, _ problem: Unread) throws {
        try keep(folder, .unread(side, problem))
    }

    // Keeps a folder that is not entered as a difference of the one it is in.
    private func keep(_ folder: Folder, _ finding: FolderDifference.Finding, local: ComparedFile? = nil, remote: ComparedFile? = nil) throws {
        guard let parent = folder.parent else {
            if case .unread(let side, let problem) = finding {
                throw Stop.unreadableRoot(side, problem)
            }
            return
        }
        try keep(finding, local ?? folder.local, remote ?? folder.remote, in: parent)
    }

    private func keep(
        _ finding: FolderDifference.Finding, _ local: ComparedFile?, _ remote: ComparedFile?, in parent: Folder, folder: Int? = nil
    ) throws {
        kept.append(Kept(parent: try index(of: parent), local: local, remote: remote, finding: finding, folder: folder))
        try keepBytes(cost(of: local, remote))
        guard kept.count <= limits.differences else {
            throw tooMuchKept
        }
    }

    // The position of a folder among those kept, which it and the ones above it take the first time.
    private func index(of folder: Folder) throws -> Int {
        if let index = folder.index {
            return index
        }
        let parent = try folder.parent.map(index)
        folders.append(ComparedFolder(parent: parent, local: folder.local?.name, remote: folder.remote?.name))
        folder.index = folders.count - 1
        try keepBytes(cost(of: folder.local, folder.remote))
        return folders.count - 1
    }

    private func keepBytes(_ bytes: Int) throws {
        keptBytes += bytes
        guard keptBytes <= limits.keptBytes else {
            throw tooMuchKept
        }
    }

    // What is kept is not only differences when the files that look the same are kept too.
    private var tooMuchKept: Stop {
        walk.listsSame ? .tooManyNames : .tooManyDifferences
    }

    private func path(of folder: Folder, on side: FolderDifference.Side) -> FilePath {
        var names: [FileName] = []
        var next = folder
        while let parent = next.parent {
            if let file = side == .local ? next.local : next.remote {
                names.append(file.name)
            }
            next = parent
        }
        return names.reversed().reduce(side == .local ? walk.local : walk.remote) { $0.appending($1) }
    }

    // MARK: The order

    // Gives the result by path, name by name and by their bytes, however the answers came: each folder before what is inside it.
    private func ordered() -> FolderComparison {
        var inside = [[(name: [UInt8], difference: Int?, folder: Int?)]](repeating: [], count: folders.count)
        let ofDifferences = Set(kept.compactMap(\.folder))
        for (index, difference) in kept.enumerated() {
            inside[difference.parent].append(((difference.local ?? difference.remote)?.name.bytes ?? [], index, difference.folder))
        }
        for (index, folder) in folders.enumerated() {
            if let parent = folder.parent, !ofDifferences.contains(index) {
                inside[parent].append(((folder.local ?? folder.remote)?.bytes ?? [], nil, index))
            }
        }
        for index in inside.indices {
            inside[index].sort { $0.name.lexicographicallyPrecedes($1.name) }
        }
        var orderedFolders = [ComparedFolder(parent: nil, local: nil, remote: nil)]
        var differences: [FolderDifference] = []
        var unchecked: [FolderDifference] = []
        // The folders being gone through: where each was, where it goes, and how far it has gone.
        var levels = [(old: 0, new: 0, position: 0)]
        while let level = levels.last {
            guard level.position < inside[level.old].count else {
                levels.removeLast()
                continue
            }
            levels[levels.count - 1].position += 1
            let entry = inside[level.old][level.position]
            let folder = entry.folder.map { old in
                orderedFolders.append(ComparedFolder(parent: level.new, local: folders[old].local, remote: folders[old].remote))
                levels.append((old, orderedFolders.count - 1, 0))
                return orderedFolders.count - 1
            }
            if let index = entry.difference {
                let found = kept[index]
                let difference = FolderDifference(
                    id: differences.count, parent: level.new, local: found.local, remote: found.remote, finding: found.finding, folder: folder
                )
                if found.finding == .unchecked {
                    unchecked.append(difference)
                } else {
                    differences.append(difference)
                }
            }
        }
        return FolderComparison(
            folders: orderedFolders, differences: differences, sameFiles: sameFiles, filesSeen: progress.files,
            foldersSeen: progress.folders, excluded: excluded, unchecked: unchecked
        )
    }
}
