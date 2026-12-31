// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation

/// What the runs of a synchronization have done so far, to go on from when it resumes.
struct SyncDone: Sendable {
    /// The folders it made or, if the answer never came, asked to make.
    var folders: Set<RelativePath> = []
    /// The files it copied, by where they are at the destination.
    var copied: Set<RelativePath> = []
    /// What it deleted, or was already gone when its turn came.
    var removed: Set<RelativePath> = []
    /// What it asked to delete and had no answer: it is looked at again when it resumes.
    var unconfirmed: Set<RelativePath> = []
    /// The files that have the date they were to get, and those it asked to give it to and had no answer.
    var dated: Set<RelativePath> = []
    var unconfirmedDates: Set<RelativePath> = []
}

/// Decides each folder and each file of a plan just before it is made or copied, a batch at a time, and never asks anybody.
///
/// In each batch every folder on the way is looked at again on both sides, and what is at the destination has to be what
/// was seen: anything else is left as it is.
struct SyncWalk {
    /// What happens to a file of the plan.
    enum Decision {
        case copy(CopyRequest)
        /// It is there already: a run before this one copied it.
        case done
        case failed(TransferQueue.FailureReason)
    }

    /// What going back to a file whose replacement was cut found.
    enum Repaired {
        /// The old version is in its place.
        case old(DestinationEntry)
        /// Something else has its name, or nothing does and the old version is nowhere.
        case other(DestinationEntry?)
        case missing
    }

    /// The most things looked at before the first of them is touched.
    static let batch = 64

    private let plan: SyncPlan
    private let server: SyncServer
    private let isResuming: Bool
    private let done: SyncDone
    private var folders: SyncFolders
    // The folders that were not made, and why: nothing goes inside them, whatever is there.
    private var refused: [RelativePath: TransferQueue.FailureReason] = [:]

    /// Opens the folder of this Mac, and creates the decisions of a plan.
    ///
    /// - Throws: `SyncPlace.Moved` or `CopyError.local` if the folder of this Mac is another one or cannot be opened.
    init(plan: SyncPlan, session: SFTPSession, resuming: Bool, done: SyncDone, giveUp: @escaping GiveUp) throws {
        self.plan = plan
        self.done = done
        isResuming = resuming
        server = SyncServer(session: session, root: plan.place.resolved, giveUp: giveUp)
        folders = try SyncFolders(plan.place)
    }

    // MARK: Folders

    /// Makes the folders of the plan, the outer ones first; each is told before it is made, and again if it was refused.
    ///
    /// - Throws: `BrowseFailure.connectionLost`, or `SFTPError.gaveUp` once nobody waits any more.
    mutating func makeFolders(
        making: (RelativePath) -> Void, notMade: (RelativePath) -> Void, failed: (RelativePath, TransferQueue.FailureReason) -> Void
    ) throws {
        let byDepth = Dictionary(grouping: plan.folders) { $0.destination.components.count }
        for depth in byDepth.keys.sorted() {
            // None of these is inside another.
            let level = byDepth[depth]!
            for start in stride(from: 0, to: level.count, by: Self.batch) {
                guard !server.giveUp() else {
                    return
                }
                let folders = Array(level[start..<min(level.count, start + Self.batch)])
                let reasons = try plan.direction == .upload
                    ? makeOnServer(folders, making: making, notMade: notMade)
                    : makeHere(folders, making: making, notMade: notMade)
                for (folder, reason) in zip(folders, reasons) {
                    if let reason {
                        refused[folder.destination] = reason
                        failed(folder.destination, reason)
                    }
                }
            }
        }
    }

    private mutating func makeOnServer(
        _ wanted: [SyncPlan.Folder], making: (RelativePath) -> Void, notMade: (RelativePath) -> Void
    ) throws -> [TransferQueue.FailureReason?] {
        self.folders.forget()
        let looks = try server.look(at: wanted.flatMap { SyncServer.way(to: $0.destination) })
        var reasons = [TransferQueue.FailureReason?](repeating: nil, count: wanted.count)
        var toMake: [Int] = []
        for (index, folder) in wanted.enumerated() {
            if let reason = refusal(of: folder.destination) ?? SyncServer.problem(onTheWayTo: folder.destination, looks) {
                reasons[index] = reason
                continue
            }
            do {
                _ = try self.folders.folder(folder.source)
            } catch {
                reasons[index] = SyncFolders.reason(error)
                continue
            }
            switch looks[folder.destination] {
            case .absent:
                toMake.append(index)
            case .refused(let error):
                reasons[index] = .failed(OperationFailure(error))
            case let look where look?.isFolder == true && isOurs(folder.destination):
                break
            default:
                reasons[index] = .changedSinceCompared
            }
        }
        toMake.forEach { making(wanted[$0].destination) }
        try server.send(toMake.map { index in
            let path = wanted[index].destination.path(from: plan.destination).bytes
            return { .makeDirectory(id: $0, path: path, attributes: FileAttributes()) }
        }) { position, answer in
            if case .failure(let refusal) = answer {
                notMade(wanted[toMake[position]].destination)
                reasons[toMake[position]] = .failed(OperationFailure(refusal))
            }
        }
        return reasons
    }

    private mutating func makeHere(
        _ wanted: [SyncPlan.Folder], making: (RelativePath) -> Void, notMade: (RelativePath) -> Void
    ) throws -> [TransferQueue.FailureReason?] {
        folders.forget()
        let looks = try server.look(at: wanted.flatMap { SyncServer.way(to: $0.source) })
        return wanted.map { folder in
            if let reason = refusal(of: folder.destination) ?? SyncServer.problem(onTheWayTo: folder.source, looks) {
                return reason
            }
            guard looks[folder.source]?.isFolder == true else {
                return .changedSinceCompared
            }
            let name = folder.destination.components[folder.destination.components.count - 1]
            do {
                let parent = try folders.folder(folder.destination.parent)
                if let existing = try parent.entry(named: name) {
                    return existing.kind == .folder && isOurs(folder.destination) ? nil : .changedSinceCompared
                }
                making(folder.destination)
                do {
                    try parent.folder(named: name, creating: true).quarantine()
                } catch {
                    notMade(folder.destination)
                    throw error
                }
                return nil
            } catch {
                return SyncFolders.reason(error)
            }
        }
    }

    // Whether a run before this one made the folder.
    private func isOurs(_ folder: RelativePath) -> Bool {
        isResuming && done.folders.contains(folder)
    }

    // Why the folder of the plan something is in was not made, if it was not.
    private func refusal(of path: RelativePath) -> TransferQueue.FailureReason? {
        guard !refused.isEmpty else {
            return nil
        }
        return SyncServer.way(to: path).lazy.compactMap { refused[$0] }.first
    }

    // MARK: Files

    /// Decides some of the files of the plan, `batch` at most, looking again at every folder on the way to them.
    ///
    /// `repair` goes back to a file whose replacement a run before this one left cut, and returns `nil` for any other.
    ///
    /// - Throws: `BrowseFailure.connectionLost`, or `SFTPError.gaveUp` once nobody waits any more.
    mutating func decide(_ range: Range<Int>, repair: (RelativePath) throws -> Repaired?) throws -> [Decision] {
        let copies = plan.copies[range]
        folders.forget()
        let waiting = copies.filter { !done.copied.contains($0.destination) }
        let looks = try server.look(at: waiting.flatMap { copy in
            plan.direction == .upload ? SyncServer.way(to: copy.destination) : SyncServer.way(to: copy.source).dropLast()
        })
        return try copies.map { copy in
            guard !done.copied.contains(copy.destination) else {
                return .done
            }
            if let reason = refusal(of: copy.destination)
                ?? SyncServer.problem(onTheWayTo: plan.direction == .upload ? copy.destination : copy.source, looks) {
                return .failed(reason)
            }
            if plan.direction == .upload, plan.place.isOpenForEditing(copy.destination) {
                return .failed(.openForEditing)
            }
            let name = copy.destination.components[copy.destination.components.count - 1]
            let folder: LocalFolder
            var existing: DestinationEntry?
            do {
                folder = try folders.folder(plan.direction == .upload ? copy.source.parent : copy.destination.parent)
                if plan.direction == .download {
                    existing = try folder.entry(named: name).map(DestinationEntry.init)
                }
            } catch {
                return .failed(SyncFolders.reason(error))
            }
            if plan.direction == .upload {
                switch looks[copy.destination] {
                case .found(let attributes):
                    existing = DestinationEntry(attributes)
                case .refused(let error):
                    return .failed(.failed(OperationFailure(error)))
                case .absent, nil:
                    break
                }
            }
            var replacing = copy.replacing
            switch try repair(copy.destination) {
            case .old(let found):
                existing = found
            case .other(let found):
                existing = found
                // Nothing is there, nor the old version anywhere: the file is made again, over nothing.
                replacing = found == nil ? nil : replacing
            case .missing:
                return .failed(.changedSinceCompared)
            case nil:
                break
            }
            return decide(copy, folder, existing, replacing)
        }
    }

    private func decide(_ copy: SyncPlan.Copy, _ folder: LocalFolder, _ existing: DestinationEntry?, _ replacing: SyncPlan.Facts?) -> Decision {
        let now = existing.map { SyncPlan.Facts(kind: $0.kind, size: $0.size, modified: $0.modified) }
        // Of a file that had the size and date of the original before, with another content, they say nothing.
        if isResuming, copy.from.isKnown, now == copy.from, copy.replacing != copy.from {
            return .done
        }
        let isUpload = plan.direction == .upload
        var request = CopyRequest(
            direction: isUpload ? .upload : .download,
            remoteFolder: (isUpload ? copy.destination : copy.source).parent.path(from: plan.place.resolved).bytes,
            remoteName: (isUpload ? copy.destination : copy.source).components.last!,
            localFolder: folder,
            localName: (isUpload ? copy.source : copy.destination).components.last!,
            resume: true
        )
        request.expectedSource = Self.attributes(copy.from)
        if isUpload {
            // Opened while it is sent, it is left as it is at the last moment.
            request.isDestinationInUse = { [place = plan.place, path = copy.destination] in place.isOpenForEditing(path) }
        }
        // The original has to have this size once open: one that says it is empty and is not is cut at its first byte.
        request.byteLimit = isUpload ? nil : copy.from.size
        switch (existing, replacing) {
        case (nil, nil):
            return .copy(request)
        case (let existing?, let replacing?) where replacing.isKnown && replacing.isStill(SyncPlan.Facts(kind: existing.kind, size: existing.size, modified: existing.modified)):
            request.replacing = existing.identity.map { .local($0) } ?? .remote
            request.expectedDestination = Self.attributes(replacing)
            request.resume = isResuming
            return .copy(request)
        default:
            return .failed(.changedSinceCompared)
        }
    }

    private static func attributes(_ facts: SyncPlan.Facts) -> FileAttributes {
        FileAttributes(size: facts.size, times: facts.modified.map { .init(accessed: $0, modified: $0) })
    }
}
