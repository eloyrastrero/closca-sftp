// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation

/// Gives files of the destination the date of the source, each only if it is still what was seen and is not reached through a link.
///
/// What the server says it did is not taken for done: each file is looked at again, and has the date or fails.
struct SyncDates {
    /// What became of a date of the plan.
    enum Outcome {
        /// The file has it.
        case set
        /// The server was asked to set it and did not answer.
        case unconfirmed
        case failed(TransferQueue.FailureReason)
    }

    let plan: SyncPlan
    let session: SFTPSession
    /// Tells whether to begin nothing more.
    let isHalted: GiveUp
    /// Tells whether to stop waiting for the server to answer what was asked.
    let giveUp: GiveUp

    /// Sets the dates, a batch at a time, and tells what became of each: positions in `plan.dates`.
    ///
    /// - Throws: `BrowseFailure.connectionLost`, or `SFTPError.gaveUp` once nobody waits any more.
    func run(tell: (Int, Outcome) -> Void) throws {
        for start in stride(from: 0, to: plan.dates.count, by: SyncDeletion.batch) {
            guard !isHalted() else {
                return
            }
            let batch = start..<min(plan.dates.count, start + SyncDeletion.batch)
            switch plan.direction {
            case .upload: try setOnServer(batch, tell)
            case .download: setHere(batch, tell)
            }
        }
    }

    // What the file is once it has the date: found so, there is nothing to do.
    private static func after(_ change: SyncPlan.DateChange) -> SyncPlan.Facts {
        SyncPlan.Facts(kind: change.facts.kind, size: change.facts.size, modified: change.modified)
    }

    private func setOnServer(_ batch: Range<Int>, _ tell: (Int, Outcome) -> Void) throws {
        let server = SyncServer(session: session, root: plan.destination, giveUp: giveUp)
        let batch = batch.filter { index in
            guard plan.place.isOpenForEditing(plan.dates[index].destination) else {
                return true
            }
            tell(index, .failed(.openForEditing))
            return false
        }
        let looks = try server.look(at: batch.flatMap { SyncServer.way(to: plan.dates[$0].destination) })
        var toSet: [(index: Int, times: FileAttributes.Times)] = []
        for index in batch {
            let change = plan.dates[index]
            guard change.facts.kind == .file else {
                tell(index, .failed(.changedSinceCompared))
                continue
            }
            if case .asSeen = SyncServer.standing(of: change.destination, Self.after(change), looks) {
                tell(index, .set)
                continue
            }
            switch SyncServer.standing(of: change.destination, change.facts, looks) {
            case .asSeen:
                var accessed: UInt32?
                if case .found(let attributes)? = looks[change.destination] {
                    accessed = attributes.times?.accessed
                }
                toSet.append((index, .init(accessed: accessed ?? change.modified, modified: change.modified)))
            case .gone:
                tell(index, .failed(.changedSinceCompared))
            case .other(let reason):
                tell(index, .failed(reason))
            }
        }
        guard !isHalted() else {
            return
        }
        // The standard request follows a link: the extension does not, if one took the place of the file just now.
        let hasExtension = session.supports("lsetstat@openssh.com", version: "1")
        // Opened for editing while it looked, it keeps its date.
        toSet.removeAll { set in
            guard plan.place.isOpenForEditing(plan.dates[set.index].destination) else {
                return false
            }
            tell(set.index, .failed(.openForEditing))
            return true
        }
        // Those the server said it had set, until they are seen with the date.
        var toCheck: [Int] = []
        do {
            try send(toSet, hasExtension, server, tell) { toCheck.append($0) }
            try check(toCheck, server, tell)
        } catch {
            toCheck.forEach { tell($0, .unconfirmed) }
            throw error
        }
    }

    // Asks for the dates, telling what became of each but for those the server says it set, which go to `answered`.
    private func send(
        _ toSet: [(index: Int, times: FileAttributes.Times)], _ hasExtension: Bool, _ server: SyncServer, _ tell: (Int, Outcome) -> Void,
        answered: (Int) -> Void
    ) throws {
        try server.send(toSet.map { set in
            let path = plan.dates[set.index].destination.path(from: plan.destination).bytes
            let attributes = FileAttributes(times: set.times)
            return hasExtension
                ? { .linkSetStat(id: $0, path: path, attributes: attributes) }
                : { .setStat(id: $0, path: path, attributes: attributes) }
        }, unanswered: { positions in
            positions.forEach { tell(toSet[$0].index, .unconfirmed) }
        }, answered: { position, answer in
            switch answer {
            case .success: answered(toSet[position].index)
            case .failure(let refusal): tell(toSet[position].index, .failed(.failed(OperationFailure(refusal))))
            }
        })
    }

    // Looks at the files the server said it gave a date, and tells whether each has it.
    private func check(_ indices: [Int], _ server: SyncServer, _ tell: (Int, Outcome) -> Void) throws {
        let looks = try server.look(at: indices.map { plan.dates[$0].destination })
        for index in indices {
            let change = plan.dates[index]
            switch looks[change.destination] {
            case .found(let attributes) where SyncPlan.Facts(attributes) == Self.after(change):
                tell(index, .set)
            case .found(let attributes) where FileMode.kind(of: attributes.permissions) == .file && attributes.size == change.facts.size:
                tell(index, .failed(.dateNotSet))
            case .refused(let error):
                tell(index, .failed(.failed(OperationFailure(error))))
            case .found, .absent, nil:
                tell(index, .failed(.changedSinceCompared))
            }
        }
    }

    private func setHere(_ batch: Range<Int>, _ tell: (Int, Outcome) -> Void) {
        var folders: SyncFolders
        do {
            folders = try SyncFolders(plan.place)
        } catch {
            return batch.forEach { tell($0, .failed(SyncFolders.reason(error))) }
        }
        for index in batch {
            let change = plan.dates[index]
            guard change.facts.kind == .file else {
                tell(index, .failed(.changedSinceCompared))
                continue
            }
            if case .asSeen = folders.standing(of: change.destination, Self.after(change)).0 {
                tell(index, .set)
                continue
            }
            let (standing, folder) = folders.standing(of: change.destination, change.facts)
            switch standing {
            case .asSeen:
                do {
                    try folder?.setModified(change.modified, of: change.destination.components[change.destination.components.count - 1])
                    tell(index, .set)
                } catch {
                    tell(index, .failed(SyncFolders.reason(error)))
                }
            case .gone:
                tell(index, .failed(.changedSinceCompared))
            case .other(let reason):
                tell(index, .failed(reason))
            }
        }
    }
}
