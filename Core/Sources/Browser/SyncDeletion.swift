// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation

/// Deletes what a plan says to delete, and nothing else: no folder is ever given to it to be emptied.
///
/// Just before each batch it looks again at both sides. Something goes only if the source says it has nothing with its
/// name, with "no such file" and in a folder that is still there; if every folder on the way to it at the destination is a
/// folder and not a link; and if it is still what was seen. On the server each file is removed by itself and a folder last,
/// which the server refuses if anything is left in it. On this Mac everything goes to the Trash, a folder at once if it
/// holds exactly what was seen, or else it stays and what was not seen is told, and nothing is deleted on a disk without one.
struct SyncDeletion {
    /// What became of some of the deletions of the plan.
    enum Outcome {
        /// It is not at the destination any more.
        case removed
        case failed(TransferQueue.FailureReason)
    }

    /// The most things looked at before the first of them is deleted.
    static let batch = 64

    /// The most names told of what keeps a folder from being removed.
    static let namesKept = 3

    // The most parts read of a folder that was not removed, to say what is in it.
    private static let partsRead = 8

    let plan: SyncPlan
    let source: FilePath
    let destination: FilePath
    let session: SFTPSession
    /// This Mac, for its Trash.
    let local: any FileOperations
    /// Tells whether to begin nothing more.
    let isHalted: GiveUp
    /// Tells whether to stop waiting for the server to answer what was asked.
    let giveUp: GiveUp

    /// Deletes, a batch at a time, what a run before this one did not, and tells what became of each: positions in `plan.deletions`.
    ///
    /// - Throws: `BrowseFailure.connectionLost`, or `SFTPError.gaveUp` once nobody waits any more.
    func run(removed: Set<RelativePath>, tell: ([Int], Outcome) -> Void) throws {
        switch plan.direction {
        case .upload:
            try removeFromServer(plan.deletions.indices.filter { !removed.contains(plan.deletions[$0].destination) }, tell)
        case .download:
            try moveToTrash(removed, tell)
        }
    }

    // The first name of a path that the source does not have: what is inside it is told by it.
    private func absent(_ deletion: SyncPlan.Deletion) -> RelativePath {
        deletion.absentInSource.prefix(deletion.shared + 1)
    }

    // MARK: On the server

    private func removeFromServer(_ indices: [Int], _ tell: ([Int], Outcome) -> Void) throws {
        let server = SyncServer(session: session, root: destination, giveUp: giveUp)
        // What is left in each folder of the plan, which is then not removed.
        var left: [RelativePath: [FileName]] = [:]
        func conclude(_ index: Int, _ outcome: Outcome) {
            if case .failed = outcome {
                let path = plan.deletions[index].destination
                if left[path.parent, default: []].count < Self.namesKept {
                    left[path.parent, default: []].append(path.components[path.components.count - 1])
                }
            }
            tell([index], outcome)
        }
        // First every file; then the folders, the deepest first, so that none of a batch is inside another.
        let files = indices.filter { !plan.deletions[$0].isFolder }
        let byDepth = Dictionary(grouping: indices.filter { plan.deletions[$0].isFolder }) { plan.deletions[$0].destination.components.count }
        for level in [files] + byDepth.keys.sorted(by: >).map({ byDepth[$0]! }) {
            for start in stride(from: 0, to: level.count, by: Self.batch) {
                let batch = level[start..<min(level.count, start + Self.batch)]
                guard !isHalted() else {
                    return
                }
                let looks = try server.look(at: batch.flatMap { SyncServer.way(to: plan.deletions[$0].destination) })
                let absences = absencesHere(batch)
                var toRemove: [Int] = []
                for index in batch {
                    let deletion = plan.deletions[index]
                    switch SyncServer.standing(of: deletion.destination, deletion.facts, looks) {
                    case .gone:
                        conclude(index, .removed)
                    case .other(let reason):
                        conclude(index, .failed(reason))
                    case .asSeen where absences[absent(deletion)] != true:
                        conclude(index, .failed(.appearedInSource))
                    case .asSeen:
                        if let names = left[deletion.destination] {
                            conclude(index, .failed(.notEmptied(names: names.map(Self.shown))))
                        } else {
                            toRemove.append(index)
                        }
                    }
                }
                // What was told to pause or stop while it looked deletes nothing more.
                guard !isHalted() else {
                    return
                }
                let refusals = try server.send(toRemove.map { index in
                    let path = plan.deletions[index].destination.path(from: destination).bytes
                    return plan.deletions[index].isFolder ? { .removeDirectory(id: $0, path: path) } : { .remove(id: $0, path: path) }
                })
                for (index, refusal) in zip(toRemove, refusals) {
                    switch refusal {
                    case nil, .status(.noSuchFile, _)?:
                        conclude(index, .removed)
                    case let refusal?:
                        let names = plan.deletions[index].isFolder ? names(in: plan.deletions[index].destination) : []
                        conclude(index, .failed(names.isEmpty ? .failed(OperationFailure(refusal)) : .notEmptied(names: names)))
                    }
                }
            }
        }
    }

    // Tells, for the names of this Mac a batch depends on, whether nothing has them, in a folder that is still there and
    // is no link; anything else, a refusal included, is no.
    private func absencesHere(_ batch: ArraySlice<Int>) -> [RelativePath: Bool] {
        guard var folders = try? SyncFolders(source) else {
            return [:]
        }
        var absences: [RelativePath: Bool] = [:]
        for index in batch {
            let path = absent(plan.deletions[index])
            guard absences[path] == nil else {
                continue
            }
            do {
                absences[path] = try folders.folder(path.parent).entry(named: path.components[path.components.count - 1]) == nil
            } catch {
                absences[path] = false
            }
        }
        return absences
    }

    // The first names of what is left in a folder of the server, as they are shown; none if it cannot be listed.
    private func names(in folder: RelativePath) -> [String] {
        guard var cursor = try? session.openDirectory(folder.path(from: destination).bytes, priority: .control, giveUp: giveUp) else {
            return []
        }
        var names: [String] = []
        for _ in 0..<Self.partsRead where names.count < Self.namesKept {
            guard let part = try? session.readDirectory(&cursor, priority: .control, giveUp: giveUp) else {
                break
            }
            names += part.prefix(Self.namesKept - names.count).map { Self.shown($0.name) }
        }
        session.closeDirectoryWithoutWaiting(cursor, priority: .control)
        return names
    }

    private static func shown(_ name: FileName) -> String {
        DisplayName.text(for: name.bytes).text
    }

    // MARK: On this Mac

    // Moves to the Trash each folder that goes whole, and each file that is in none of them.
    private func moveToTrash(_ removed: Set<RelativePath>, _ tell: ([Int], Outcome) -> Void) throws {
        let server = SyncServer(session: session, root: source, giveUp: giveUp)
        var units: [Range<Int>] = []
        var end = plan.deletions.count
        // Backwards, a folder comes before what it has inside.
        while end > 0 {
            let start = end - 1 - plan.deletions[end - 1].inside
            if !removed.contains(plan.deletions[end - 1].destination) {
                units.append(start..<end)
            }
            end = start
        }
        for start in stride(from: 0, to: units.count, by: Self.batch) {
            let batch = units[start..<min(units.count, start + Self.batch)]
            guard !isHalted() else {
                return
            }
            let looks = try server.look(at: batch.flatMap { SyncServer.way(to: absent(plan.deletions[$0.upperBound - 1])) })
            for unit in batch {
                guard !isHalted() else {
                    return
                }
                let path = absent(plan.deletions[unit.upperBound - 1])
                var isAbsent = false
                if SyncServer.leads(to: path, looks), case .absent? = looks[path] {
                    isAbsent = true
                }
                tell(Array(unit), trash(unit, isAbsent: isAbsent))
            }
        }
    }

    private func trash(_ unit: Range<Int>, isAbsent: Bool) -> Outcome {
        let deletion = plan.deletions[unit.upperBound - 1]
        var folders: SyncFolders
        do {
            // Opened again for each: the folders on the way are looked at just before.
            folders = try SyncFolders(destination)
        } catch {
            return .failed(SyncFolders.reason(error))
        }
        let (standing, parent) = folders.standing(of: deletion.destination, deletion.facts)
        switch standing {
        case .gone:
            return .removed
        case .other(let reason):
            return .failed(reason)
        case .asSeen:
            break
        }
        guard isAbsent else {
            return .failed(.appearedInSource)
        }
        do {
            if deletion.isFolder, let parent {
                let folder = try parent.folder(named: deletion.destination.components[deletion.destination.components.count - 1], creating: false)
                var expected: [RelativePath: SyncPlan.Facts] = [:]
                for inside in plan.deletions[unit].dropLast() {
                    expected[inside.destination] = inside.facts
                }
                var unseen: [String] = []
                guard try Self.holdsWhatWasSeen(folder, RelativePath([]), in: deletion.destination, &expected, &unseen), expected.isEmpty else {
                    return .failed(.changedSinceCompared)
                }
                guard unseen.isEmpty else {
                    return .failed(.notEmptied(names: unseen))
                }
            }
            switch try local.moveToTrash(deletion.destination.path(from: destination)) {
            case .trashed:
                return .removed
            case .noTrash:
                return .failed(.noTrash)
            }
        } catch {
            return .failed(SyncFolders.reason(error))
        }
    }

    // Tells whether what was seen inside a folder, at any depth, is still what was seen, and takes out what it finds. What
    // was not seen goes to `unseen`, the first ones, by its path inside the folder: all but what the Finder leaves everywhere.
    private static func holdsWhatWasSeen(
        _ folder: LocalFolder, _ inside: RelativePath, in path: RelativePath, _ expected: inout [RelativePath: SyncPlan.Facts], _ unseen: inout [String]
    ) throws -> Bool {
        var folders: [FileName] = []
        var isSame = true
        try folder.forEachEntry { name, entry in
            let found = inside.appending(name)
            if let facts = expected.removeValue(forKey: RelativePath(path.components + found.components)) {
                isSame = isSame && facts.isKnown && facts.isStill(SyncPlan.Facts(entry))
                if entry.kind == .folder {
                    folders.append(name)
                }
            } else if entry.kind != .file || !ExclusionList.isAlwaysLeftOut(name, side: .local), unseen.count < namesKept {
                unseen.append(found.components.map(shown).joined(separator: "/"))
            }
        }
        for name in folders where isSame {
            isSame = try holdsWhatWasSeen(folder.folder(named: name, creating: false), inside.appending(name), in: path, &expected, &unseen)
        }
        return isSame
    }
}
