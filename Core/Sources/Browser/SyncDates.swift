// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation

/// Gives files of the destination the date of the source, each only if it is still what was seen and is not reached through a link.
struct SyncDates {
    let plan: SyncPlan
    let destination: FilePath
    let session: SFTPSession
    /// Tells whether to begin nothing more.
    let isHalted: GiveUp
    /// Tells whether to stop waiting for the server to answer what was asked.
    let giveUp: GiveUp

    /// Sets the dates, a batch at a time, and tells why each was not set, or `nil`: positions in `plan.dates`.
    ///
    /// - Throws: `BrowseFailure.connectionLost`, or `SFTPError.gaveUp` once nobody waits any more.
    func run(tell: (Int, TransferQueue.FailureReason?) -> Void) throws {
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

    private func setOnServer(_ batch: Range<Int>, _ tell: (Int, TransferQueue.FailureReason?) -> Void) throws {
        let server = SyncServer(session: session, root: destination, giveUp: giveUp)
        let looks = try server.look(at: batch.flatMap { SyncServer.way(to: plan.dates[$0].destination) })
        var toSet: [(index: Int, times: FileAttributes.Times)] = []
        for index in batch {
            let change = plan.dates[index]
            guard change.facts.kind == .file else {
                tell(index, .changedSinceCompared)
                continue
            }
            if case .asSeen = SyncServer.standing(of: change.destination, Self.after(change), looks) {
                tell(index, nil)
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
                tell(index, .changedSinceCompared)
            case .other(let reason):
                tell(index, reason)
            }
        }
        guard !isHalted() else {
            return
        }
        // The standard request follows a link: the extension does not, if one took the place of the file just now.
        let hasExtension = session.supports("lsetstat@openssh.com", version: "1")
        let refusals = try server.send(toSet.map { set in
            let path = plan.dates[set.index].destination.path(from: destination).bytes
            let attributes = FileAttributes(times: set.times)
            return hasExtension
                ? { .linkSetStat(id: $0, path: path, attributes: attributes) }
                : { .setStat(id: $0, path: path, attributes: attributes) }
        })
        for (set, refusal) in zip(toSet, refusals) {
            tell(set.index, refusal.map { .failed(OperationFailure($0)) })
        }
    }

    private func setHere(_ batch: Range<Int>, _ tell: (Int, TransferQueue.FailureReason?) -> Void) {
        var folders: SyncFolders
        do {
            folders = try SyncFolders(destination)
        } catch {
            return batch.forEach { tell($0, SyncFolders.reason(error)) }
        }
        for index in batch {
            let change = plan.dates[index]
            guard change.facts.kind == .file else {
                tell(index, .changedSinceCompared)
                continue
            }
            if case .asSeen = folders.standing(of: change.destination, Self.after(change)).0 {
                tell(index, nil)
                continue
            }
            let (standing, folder) = folders.standing(of: change.destination, change.facts)
            switch standing {
            case .asSeen:
                do {
                    try folder?.setModified(change.modified, of: change.destination.components[change.destination.components.count - 1])
                    tell(index, nil)
                } catch {
                    tell(index, SyncFolders.reason(error))
                }
            case .gone:
                tell(index, .changedSinceCompared)
            case .other(let reason):
                tell(index, reason)
            }
        }
    }
}
