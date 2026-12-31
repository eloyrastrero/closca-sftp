// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation
import os

/// What one item of the queue copies: names chosen in a folder, which way, and where to.
struct TransferJob: Sendable {
    /// A name chosen, with the kind its row had.
    struct Root: Sendable {
        let name: FileName
        let kind: FileItem.Kind
    }

    let direction: TransferQueue.Direction
    let roots: [Root]
    /// The folder the names were chosen in: of the server for a download, of this Mac for an upload.
    let source: FilePath
    /// The folder they go into.
    let destination: FilePath
    /// For a synchronization, exactly what to do in the two folders: nothing is chosen, walked or asked about.
    var plan: SyncPlan?
}

/// Runs one item of the queue on three workers of its own: one walks what was chosen and decides each file, another copies,
/// and the third counts the totals ahead, for the bar.
///
/// Between the first two is a short list of files to copy: the walk waits while it is full, so a slow
/// listing never stops the data and a large folder never fills the memory. Nothing is ever put
/// over a link or a folder, a file is replaced only as the person decided, and on this Mac nothing
/// replaces what this same copy made: two names APFS takes as one fail as a clash. What happens
/// goes to the main thread at most ten times a second.
final class TransferRun: @unchecked Sendable {
    /// What a run tells the queue, on the main thread, in the order it happens.
    enum Event: Sendable {
        /// The totals changed; the queue takes them with `takeTally()`.
        case tally
        /// A file is already at the destination, and the person decides.
        case asking(TransferQueue.Conflict)
        /// Everything else is done, and the person decides about the files larger than the server listed them.
        case askingOversized(TransferQueue.Oversized)
        /// Everything of a synchronization was copied, and it begins to delete.
        case deleting
        /// The server has not answered for this many seconds; `nil` once it answers again.
        case silent(Int?)
        /// The run ended.
        case ended(End)
    }

    /// How a run ended.
    enum End: Equatable, Sendable {
        case finished, paused, stopped, interrupted
    }

    /// What a run counts as it goes.
    struct Tally: Sendable {
        var progress = TransferQueue.Progress()
        /// The files given to be copied.
        var handedOver = 0
        var done = 0
        var skipped = 0
        var omitted = 0
        /// The first failures, besides the files left missing or halfway on the server.
        var failures: [TransferQueue.Failure] = []
        var failureCount = 0
        /// Uploads written over the old file, because the temporary file could not be used.
        var wroteInPlace = 0
        /// Uploads that replaced the old file in two steps, because the server has no `posix-rename@openssh.com`.
        var withoutAtomicReplace = 0
        /// Uploads that replaced the old file and may have left it on the server, with the name it was set aside with: the first ones.
        var leftBehind: [(name: String, aside: String)] = []
        var leftBehindCount = 0
        /// Downloads of files that grew while they were copied.
        var grew = 0
        /// What a synchronization has tried to delete and could not.
        var deletionsFailed = 0
    }

    /// A file of the server that a copy left missing or halfway: it is told until it is whole again, however many runs that takes.
    struct Damage: Sendable {
        /// A replacement that was cut: the name the old file was set aside with, and how it was, if the server said it.
        struct Cut: Sendable {
            let aside: FileName
            let old: FileAttributes?
        }

        let failure: TransferQueue.Failure
        let cut: Cut?
        // Its place among the others, by when it was found.
        fileprivate let order: Int
        // Whether the old version was seen under its other name with something else in the place of the file.
        fileprivate var keepsAside = false
    }

    // What going back to a file whose replacement was cut found.
    private enum Repair {
        /// What has its name now: the old version, put back or never moved.
        case whole(DestinationEntry)
        /// What has its name now, which is not the old version; `nil` for nothing, nor under the other name.
        case other(DestinationEntry?)
        /// It is missing, and the old version cannot be put back.
        case missing
    }

    // Why a run is told to end before its walk does.
    private enum Halt {
        case pause, stop, lost
    }

    /// The most bytes a file is downloaded up to when the server listed no size, or one of 0, as it does for those of
    /// `/proc`; also how far all the downloads of an item may go past the sizes listed, before the next ones keep to theirs.
    static let unknownSizeLimit: UInt64 = 1 << 30

    /// How much a file may grow past the size it was listed with, at least: a log that is being written is no attack.
    static let growthAllowance: UInt64 = 64 * 1_048_576

    /// The most files set aside to ask about, each with a folder of this Mac open; more than these fail.
    static let oversizedKept = 256

    // A file decided, waiting to be copied.
    private struct Handed {
        let request: CopyRequest
        let relative: RelativePath
        let size: UInt64
    }

    // A file being copied.
    private struct Flight {
        let request: CopyRequest
        let relative: RelativePath
        let size: UInt64
        var confirmed: UInt64 = 0
    }

    /// The most files decided and not yet given to the copy; each may hold a folder of this Mac open.
    static let bufferLimit = 64

    /// How long a stopped run waits for the server to take what it removes.
    static let settleTime = CopyRunner.settleTime

    private let job: TransferJob
    /// The session the run copies over.
    let session: SFTPSession
    private let hostKey: TransferQueue.HostKey
    private let resuming: Bool
    private let silenceNotice: TimeInterval
    private let unknownSizeLimit: UInt64
    // What the runs before this one made on this Mac, as `created`.
    private let inherited: [LocalIdentity: Int]
    private let delivery: BatchDelivery<Event>
    private let walker = Worker(name: "transfer walk")
    private let copier = Worker(name: "transfer copy")
    private let counter = Worker(name: "transfer count")
    private let control = CopyControl()

    // Guards everything below, and wakes whoever waits for it.
    private let condition = NSCondition()
    private var buffer: [Handed] = []
    private var walkEnded = false
    private var halt: Halt?
    private var decision: TransferQueue.Decision?
    private var standing: TransferQueue.Decision?
    private var counts = Tally()
    private var tallyQueued = false
    // What this run made on this Mac, with the key of the path it was made for.
    private var created: [LocalIdentity: Int] = [:]
    private var clashCandidates: [Int: (identity: LocalIdentity, key: Int)] = [:]
    private var damaged: [RelativePath: Damage]
    private var lastDamage: Int
    private var copyEnded = false
    private var left: [CopyRequest] = []
    // The downloads cut at their limit, until the person decides about all of them.
    private var oversized: [Handed] = []
    private var downloadsOversized: Bool?
    private var unlimited: Set<RelativePath>
    private var synced: SyncDone

    // Only on the thread that copies.
    private var flights: [UInt64: Flight] = [:]
    private var lastTag: UInt64 = 0
    private var silent = false

    // How far the downloads of the item have gone past the sizes the server listed them with, in all: those done, by the
    // runs before this one too, and those being copied, but not those the person chose to download whatever they measure.
    private var excess: UInt64

    // This Mac, whose Trash takes what a synchronization deletes here.
    private let local: any FileOperations & Sendable

    /// Creates a run of a job over a session; a run that resumes takes what is already at the destination, the same size and date, as done.
    init(
        job: TransferJob,
        session: SFTPSession,
        hostKey: TransferQueue.HostKey,
        resuming: Bool,
        standing: TransferQueue.Decision?,
        leftovers: [CopyRequest] = [],
        inherited: [LocalIdentity: Int] = [:],
        unlimited: Set<RelativePath> = [],
        damaged: [RelativePath: Damage] = [:],
        excess: UInt64 = 0,
        synced: SyncDone = SyncDone(),
        local: any FileOperations & Sendable = LocalDirectory(),
        silenceNotice: TimeInterval,
        unknownSizeLimit: UInt64 = TransferRun.unknownSizeLimit,
        deliver: @escaping @MainActor @Sendable ([Event]) -> Void
    ) {
        self.job = job
        self.session = session
        self.hostKey = hostKey
        self.resuming = resuming
        self.standing = standing
        left = leftovers
        self.inherited = inherited
        self.unlimited = unlimited
        self.damaged = damaged
        self.excess = excess
        self.synced = synced
        self.local = local
        if let plan = job.plan {
            // A plan says it all: nothing is walked to count it.
            counts.progress.countedFiles = plan.copies.count + plan.dates.count
            counts.progress.countedBytes = plan.copies.reduce(0) { $0.addingClamped($1.from.size ?? 0) }
            counts.progress.deletions = plan.deletions.count
        }
        lastDamage = damaged.values.map(\.order).max() ?? 0
        self.unknownSizeLimit = unknownSizeLimit
        self.silenceNotice = silenceNotice
        delivery = BatchDelivery(deliver: deliver)
    }

    /// Starts the walk, the copy, and the count of the totals.
    func start() {
        let walker = walker
        let copier = copier
        let counter = counter
        Task.detached { [self] in
            _ = try? await walker.run { self.walk() }
        }
        Task.detached { [self] in
            _ = try? await counter.run { self.countAll() }
        }
        Task.detached { [self] in
            _ = try? await copier.run { self.copy() }
        }
    }

    /// Lets what is in flight end and stops, leaving the partial files to go on from.
    func pause() {
        end(.pause)
        control.pause()
    }

    /// Stops at once, removing the partial files of what was being copied.
    func stop() {
        end(.stop)
        control.stop()
    }

    /// Ends as interrupted: the connection is gone.
    func interrupt() {
        end(.lost)
        control.pause()
    }

    /// Answers the question about a file, and with `forAll` the ones to come.
    func decide(_ answer: TransferQueue.Decision, forAll: Bool) {
        condition.withLock {
            decision = answer
            if forAll {
                standing = answer
            }
            condition.broadcast()
        }
    }

    /// Answers the question about the files larger than the server listed them: downloads them all without a limit, or leaves them.
    func decideOversized(_ download: Bool) {
        condition.withLock {
            downloadsOversized = download
            condition.broadcast()
        }
    }

    /// Returns the most bytes a file is downloaded up to, given the size it was listed with: twice that size, or
    /// `growthAllowance` more if that is larger; `unknown` for a file without a size, or with one of 0.
    static func byteLimit(listed: UInt64?, unknown: UInt64 = unknownSizeLimit) -> UInt64 {
        guard let listed, listed > 0 else {
            return unknown
        }
        return listed.addingClamped(max(listed, growthAllowance))
    }

    /// Takes the totals as they are, so that the next change is told again.
    func takeTally() -> Tally {
        condition.withLock {
            tallyQueued = false
            return counts
        }
    }

    /// Whether a file was given to the copy, which is when an item stops preparing.
    var hasHandedOver: Bool {
        condition.withLock { counts.handedOver > 0 }
    }

    /// The decision the person took for every file, to keep when the item resumes.
    var standingDecision: TransferQueue.Decision? {
        condition.withLock { standing }
    }

    /// The copies whose partial files stay: those this run and the runs before it left paused or with the connection
    /// lost, once each, and none this run copied since.
    var leftovers: [CopyRequest] {
        condition.withLock { left }
    }

    /// The files the person chose to download whatever they measure, to keep when the item resumes.
    var downloadedWithoutLimit: Set<RelativePath> {
        condition.withLock { unlimited }
    }

    /// How far the downloads that ended have gone past the sizes listed, to keep when the item resumes.
    var excessSoFar: UInt64 {
        condition.withLock { excess }
    }

    /// The files of the server this run and the runs before it left missing or halfway, and none that is whole again.
    var damage: [RelativePath: Damage] {
        condition.withLock { damaged }
    }

    /// What this run and the runs before it did of a synchronization, to go on from when the item resumes.
    var syncedSoFar: SyncDone {
        condition.withLock { synced }
    }

    /// What this run and the runs before it made on this Mac, so that the next one never replaces it for another name.
    var made: [LocalIdentity: Int] {
        condition.withLock { inherited.merging(created) { $1 } }
    }

    /// Ends the workers once their jobs are done.
    func shutDown() {
        walker.shutDown()
        copier.shutDown()
        counter.shutDown()
    }

    // MARK: Counting ahead

    // Counts the files and bytes of what was chosen, as the walk will find them, without waiting for the copy:
    // the walk that decides goes only a little ahead of it, and the bar needs the totals early. Nothing is kept
    // but the two sums; a lost connection is told by the walk.
    private func countAll() {
        guard job.plan == nil else {
            return
        }
        let source: any DirectorySource = job.direction == .upload
            ? LocalDirectory()
            : RemoteDirectory(session: session, priority: .control)
        var walk = TreeWalk(
            roots: job.roots.map { ($0.name, $0.kind) },
            in: job.source,
            direction: job.direction == .upload ? .upload : .download
        )
        defer { walk.giveUp(on: source) }
        var files = 0
        var bytes: UInt64 = 0
        do {
            while !isCopyOver, let item = try walk.next(on: source) {
                if case .file(_, let row) = item {
                    files += 1
                    bytes = bytes.addingClamped(row.size ?? 0)
                }
            }
        } catch {
            return
        }
        guard !isCopyOver else {
            return
        }
        count {
            $0.progress.countedFiles = files
            $0.progress.countedBytes = bytes
        }
    }

    // MARK: Walking

    private func walk() {
        do {
            if let plan = job.plan {
                try walk(plan)
            } else {
                try walkAll()
            }
        } catch SFTPError.gaveUp {
            // The run was told to end while it waited for the server.
        } catch {
            // Only a lost connection ends a walk early.
            end(.lost)
        }
        condition.withLock {
            walkEnded = true
            // Only a walk that was not told to end found every file.
            if halt == nil {
                counts.progress.walkFinished = true
                queueTally()
            }
            condition.broadcast()
        }
    }

    // Walks what was chosen and decides each file, until the end or until the run is told to end.
    private func walkAll() throws {
        let source: any DirectorySource
        let index: DestinationIndex
        var folders: [RelativePath: LocalFolder] = [:]
        switch job.direction {
        case .upload:
            guard let root = openRoot(job.source) else {
                return
            }
            source = LocalDirectory()
            index = DestinationIndex(remote: session, at: job.destination)
            folders[RelativePath([])] = root
        case .download:
            guard let root = openRoot(job.destination) else {
                return
            }
            source = RemoteDirectory(session: session, priority: .control)
            index = DestinationIndex(local: root)
            folders[RelativePath([])] = root
        }
        var walk = TreeWalk(
            roots: job.roots.map { ($0.name, $0.kind) },
            in: job.source,
            direction: job.direction == .upload ? .upload : .download
        )
        defer { walk.giveUp(on: source) }
        while !isHalted, let item = try walk.next(on: source) {
            switch item {
            case .folder(let relative):
                if try !make(relative, index: index, folders: &folders) {
                    walk.leave(relative, on: source)
                }
            case .file(let relative, let row):
                try decide(relative, row, index: index, folders: folders)
            case .skipped(let relative, let reason):
                if let failure = Self.reason(reason) {
                    fail(relative, failure)
                } else {
                    count { $0.omitted += 1 }
                }
            }
        }
    }

    // Makes the folders of a plan and decides each of its files, until the end or until the run is told to end.
    private func walk(_ plan: SyncPlan) throws {
        guard !plan.folders.isEmpty || !plan.copies.isEmpty else {
            return
        }
        guard try isInPlace(plan) else {
            return
        }
        var walk: SyncWalk
        do {
            walk = try SyncWalk(
                plan: plan, session: session, resuming: resuming, done: syncedSoFar, giveUp: { [self] in isHalted }
            )
        } catch {
            return failWhole(plan.place.local, SyncFolders.reason(error))
        }
        try walk.makeFolders(
            making: { folder in _ = condition.withLock { synced.folders.insert(folder) } },
            notMade: { folder in _ = condition.withLock { synced.folders.remove(folder) } },
            failed: fail
        )
        for start in stride(from: 0, to: plan.copies.count, by: SyncWalk.batch) {
            guard !isHalted else {
                return
            }
            let range = start..<min(plan.copies.count, start + SyncWalk.batch)
            for (copy, decision) in zip(plan.copies[range], try walk.decide(range, repair: repaired)) {
                count { $0.progress.filesKnown += 1 }
                switch decision {
                case .copy(let request):
                    hand(request, copy.destination, size: copy.from.size ?? 0)
                case .done:
                    condition.withLock {
                        synced.copied.insert(copy.destination)
                        mend(copy.destination)
                    }
                    countDone(copy.from.size ?? 0)
                case .failed(let reason):
                    settle(copy.destination, reason, size: copy.from.size)
                }
            }
        }
    }

    // Tells whether the two folders of a plan are still the ones compared; if not, all of it fails at once with why.
    private func isInPlace(_ plan: SyncPlan) throws -> Bool {
        guard let (folder, reason) = try plan.place.problem(session: session, hostKey: hostKey, giveUp: { [self] in isHalted }) else {
            return true
        }
        failWhole(folder, reason)
        return false
    }

    // Fails a plan as one thing: nothing else of it is tried.
    private func failWhole(_ folder: FilePath, _ reason: TransferQueue.FailureReason) {
        condition.withLock {
            counts.failures.append(TransferQueue.Failure(name: folder.displayText, reason: reason))
            counts.failureCount += 1
            queueTally()
        }
    }

    // Goes back to a file of a plan whose replacement a run before this one left cut; `nil` for any other.
    private func repaired(_ relative: RelativePath) throws -> SyncWalk.Repaired? {
        guard let cut = condition.withLock({ damaged[relative]?.cut }) else {
            return nil
        }
        do {
            return switch try repair(relative, cut) {
            case .whole(let found): .old(found)
            case .other(let found): .other(found)
            case .missing: .missing
            }
        } catch {
            if OperationFailure(error) == .browse(.connectionLost) {
                throw BrowseFailure.connectionLost
            }
            return .missing
        }
    }

    // Counts a file a run before this one copied.
    private func countDone(_ size: UInt64) {
        count {
            $0.done += 1
            $0.progress.filesDone += 1
            $0.progress.knownBytes = $0.progress.knownBytes.addingClamped(size)
            $0.progress.confirmedBytes = $0.progress.confirmedBytes.addingClamped(size)
        }
    }

    // Opens the folder a person chose on this Mac; if it cannot be opened, every name chosen fails with why.
    private func openRoot(_ path: FilePath) -> LocalFolder? {
        do {
            return try LocalFolder(opening: path.bytes)
        } catch {
            for root in job.roots {
                fail(RelativePath([root.name]), Self.reason(error))
            }
            return nil
        }
    }

    // Makes a folder at the destination, or takes the one there; returns whether what is inside goes on.
    private func make(_ relative: RelativePath, index: DestinationIndex, folders: inout [RelativePath: LocalFolder]) throws -> Bool {
        let name = relative.components[relative.components.count - 1]
        let parent = RelativePath(Array(relative.components.dropLast()))
        // Only the folders on the way to this one stay open.
        folders = folders.filter { relative.components.starts(with: $0.key.components) }
        guard let parentFolder = folders[parent] else {
            return false
        }
        switch job.direction {
        case .upload:
            let existing: DestinationEntry?
            do {
                existing = try index.entry(name, in: parent)
            } catch {
                return try failed(relative, error)
            }
            switch existing?.kind {
            case nil:
                do {
                    try session.makeDirectory(destination(of: relative).bytes, priority: .control)
                    // Nothing is in a folder just made: it is not listed.
                    index.markEmpty(relative)
                } catch {
                    return try failed(relative, error)
                }
            case .directory:
                // Some servers list a link with the attributes of what it points to: only LSTAT tells a folder from a link to one.
                let looked: FileAttributes
                do {
                    looked = try session.linkAttributes(of: destination(of: relative).bytes, priority: .control)
                } catch {
                    return try failed(relative, error)
                }
                switch FileMode.kind(of: looked.permissions) {
                case .directory:
                    break
                case .link:
                    return refuse(relative, .destinationIsLink)
                case .file, .other, .unknown:
                    return refuse(relative, .destinationIsFile)
                }
            case .link:
                return refuse(relative, .destinationIsLink)
            case .file, .other, .unknown:
                return refuse(relative, .destinationIsFile)
            }
            do {
                // A link chosen directly is followed once, as the walk did to list it; no other link ever is.
                folders[relative] = relative.components.count == 1 && isChosenLink(name)
                    ? try LocalFolder(opening: job.source.appending(name).bytes)
                    : try parentFolder.folder(named: name, creating: false)
            } catch {
                return try failed(relative, error)
            }
        case .download:
            let existing: LocalEntry?
            do {
                existing = try parentFolder.entry(named: name)
            } catch {
                return try failed(relative, error)
            }
            if let existing {
                if isCreated(existing.identity, forOther: relative) {
                    return refuse(relative, .nameClash)
                }
                switch existing.kind {
                case .folder:
                    break
                case .link:
                    return refuse(relative, .destinationIsLink)
                case .file, .other:
                    return refuse(relative, .destinationIsFile)
                }
            }
            do {
                let folder = try parentFolder.folder(named: name, creating: existing == nil)
                if existing == nil {
                    folder.quarantine()
                    if let made = try parentFolder.entry(named: name) {
                        condition.withLock { created[made.identity] = relative.hashValue }
                    }
                }
                folders[relative] = folder
            } catch {
                return try failed(relative, error)
            }
        }
        return true
    }

    // Tells whether a name was chosen as a symbolic link, which is followed once.
    private func isChosenLink(_ name: FileName) -> Bool {
        job.roots.contains { $0.name == name && $0.kind == .link }
    }

    // Decides what happens to a file the walk found, and hands it to the copy unless it is left as it is.
    private func decide(_ relative: RelativePath, _ row: FileItem, index: DestinationIndex, folders: [RelativePath: LocalFolder]) throws {
        let name = row.name
        let parent = RelativePath(Array(relative.components.dropLast()))
        count { $0.progress.filesKnown += 1 }
        guard let folder = folders[parent] else {
            return settle(relative, .failed(.browse(.notFound)), size: row.size)
        }
        let existing: DestinationEntry?
        // Whether something took the place of a file that was missing: no decision taken before is about it.
        var isUnexpected = false
        // Whether the old version is back in its place, so that the temporary file is one to go on from as any other.
        var isBack = false
        do {
            if let cut = condition.withLock({ damaged[relative]?.cut }) {
                switch try repair(relative, cut) {
                case .whole(let found):
                    existing = found
                    isBack = true
                case .other(let found):
                    existing = found
                    isUnexpected = found != nil
                case .missing:
                    return settle(relative, .destinationChanged, size: row.size)
                }
            } else {
                existing = try index.entry(name, in: parent)
            }
        } catch {
            if OperationFailure(error) == .browse(.connectionLost) {
                throw BrowseFailure.connectionLost
            }
            return settle(relative, Self.reason(error), size: row.size)
        }
        var request = CopyRequest(
            direction: job.direction == .upload ? .upload : .download,
            remoteFolder: job.direction == .upload ? destination(of: parent).bytes : source(of: parent).bytes,
            remoteName: name,
            localFolder: folder,
            localName: name,
            resume: true,
            followsLink: relative.components.count == 1 && isChosenLink(name)
        )
        if job.direction == .download, !condition.withLock({ unlimited.contains(relative) }) {
            request.byteLimit = Self.byteLimit(listed: row.size, unknown: unknownSizeLimit)
        }
        if isBack {
            condition.withLock { leave(request) }
        }
        guard let existing else {
            return hand(request, relative, size: row.size ?? 0)
        }
        switch existing.kind {
        case .link:
            return settle(relative, .destinationIsLink, size: row.size)
        case .directory:
            return settle(relative, .destinationIsFolder, size: row.size)
        case .other, .unknown:
            return settle(relative, .destinationExists, size: row.size)
        case .file:
            break
        }
        if let identity = existing.identity, isCreated(identity, forOther: relative) {
            return settle(relative, .nameClash, size: row.size)
        }
        // This Mac always tells a size, so one side always has it: two unknown sizes never pass for the same.
        let same = existing.size == row.size && existing.modified == row.modified
        if resuming, same {
            // Copied by the run before this one: what this copy did is not done again.
            condition.withLock { mend(relative) }
            return countDone(row.size ?? 0)
        }
        guard let answer = ask(about: row, existing: existing, in: parent, request: request, always: isUnexpected) else {
            return
        }
        switch answer {
        case .skip:
            return count {
                $0.skipped += 1
                $0.progress.filesDone += 1
                $0.progress.passedBytes = $0.progress.passedBytes.addingClamped(row.size ?? 0)
            }
        case .replaceIfChanged where same:
            return count {
                $0.skipped += 1
                $0.progress.filesDone += 1
                $0.progress.passedBytes = $0.progress.passedBytes.addingClamped(row.size ?? 0)
            }
        case .cancel:
            return stop()
        case .replace, .replaceIfChanged:
            request.resume = resuming
        case .continueCopy:
            request.resume = true
        }
        request.replacing = existing.identity.map { .local($0) } ?? .remote
        // Only the file as it was seen is replaced; a side that does not say a size and a date is not held to them.
        if let size = existing.size, let modified = existing.modified {
            request.expectedDestination = FileAttributes(size: size, times: .init(accessed: modified, modified: modified))
        }
        hand(request, relative, size: row.size ?? 0)
    }

    // Looks at a file whose replacement was cut and, if it is missing, puts the old version back, so that it is replaced
    // as any other, keeping its permissions and its owner. Nothing is removed, and nothing is renamed over what has the
    // name or from what is not the old version; a RENAME that is refused is looked at again, since another copy may have
    // done the same.
    //
    // - Throws: An error of the session.
    private func repair(_ relative: RelativePath, _ cut: Damage.Cut) throws -> Repair {
        let path = destination(of: relative)
        let aside = path.parent.appending(cut.aside)
        for isLast in [false, true] {
            if let found = try look(at: path) {
                if let old = cut.old, Self.isFile(found, as: old) {
                    condition.withLock { mend(relative) }
                    return .whole(DestinationEntry(found))
                }
                let keepsAside = try look(at: aside) != nil
                condition.withLock { damaged[relative]?.keepsAside = keepsAside }
                return .other(DestinationEntry(found))
            }
            guard !isLast else {
                break
            }
            guard let found = try look(at: aside) else {
                return .other(nil)
            }
            guard Self.isFile(found, as: cut.old), !isHalted else {
                break
            }
            do {
                try session.rename(aside.bytes, to: path.bytes)
            } catch SFTPError.status {
                continue
            }
            condition.withLock { mend(relative) }
            return .whole(DestinationEntry(found))
        }
        return .missing
    }

    // Asks for the attributes of a path of the server itself, `nil` if nothing has it.
    private func look(at path: FilePath) throws -> FileAttributes? {
        do {
            return try session.linkAttributes(of: path.bytes, priority: .control)
        } catch SFTPError.status(.noSuchFile, _) {
            return nil
        }
    }

    // Tells whether something of the server is a regular file with the size and the date of another, if those are known.
    private static func isFile(_ found: FileAttributes, as old: FileAttributes?) -> Bool {
        FileMode.kind(of: found.permissions) == .file
            && old.map { $0.size == found.size && $0.times?.modified == found.times?.modified } ?? true
    }

    // Asks the person about a file already at the destination, unless a decision for every file was taken and this one is
    // not to be asked about always; `nil` once the run ends.
    private func ask(
        about row: FileItem, existing: DestinationEntry, in parent: RelativePath, request: CopyRequest, always: Bool
    ) -> TransferQueue.Decision? {
        if !always, let standing = condition.withLock({ standing }) {
            return standing
        }
        let conflict = TransferQueue.Conflict(
            name: row.displayName,
            folder: destination(of: parent).displayText,
            existing: TransferQueue.FileFacts(size: existing.size, seconds: existing.modified),
            incoming: TransferQueue.FileFacts(size: row.size, seconds: row.modified),
            canContinue: request.hasPartial(size: row.size, modified: row.modified, on: session)
        )
        condition.withLock { decision = nil }
        delivery.add([.asking(conflict)])
        condition.lock()
        defer { condition.unlock() }
        while decision == nil, halt == nil {
            condition.wait()
        }
        return decision
    }

    // Puts a file in the list for the copy, waiting while the list is full.
    private func hand(_ request: CopyRequest, _ relative: RelativePath, size: UInt64) {
        condition.lock()
        while buffer.count >= Self.bufferLimit, halt == nil {
            condition.wait()
        }
        // Once the run is told to end, what is added here is never taken.
        buffer.append(Handed(request: request, relative: relative, size: size))
        counts.progress.knownBytes = counts.progress.knownBytes.addingClamped(size)
        queueTally()
        condition.broadcast()
        condition.unlock()
    }

    // Fails a folder the walk gave, and returns that what is inside does not go on; a lost connection is thrown.
    private func failed(_ relative: RelativePath, _ error: any Error) throws -> Bool {
        if OperationFailure(error) == .browse(.connectionLost) {
            throw BrowseFailure.connectionLost
        }
        return refuse(relative, Self.reason(error))
    }

    private func refuse(_ relative: RelativePath, _ reason: TransferQueue.FailureReason) -> Bool {
        fail(relative, reason)
        return false
    }

    // Fails a file the walk found: it counts as ended, and its bytes as dealt with.
    private func settle(_ relative: RelativePath, _ reason: TransferQueue.FailureReason, size: UInt64?) {
        fail(relative, reason)
        count {
            $0.progress.filesDone += 1
            $0.progress.passedBytes = $0.progress.passedBytes.addingClamped(size ?? 0)
        }
    }

    private func source(of relative: RelativePath) -> FilePath {
        relative.components.reduce(job.source) { $0.appending($1) }
    }

    private func destination(of relative: RelativePath) -> FilePath {
        relative.components.reduce(job.destination) { $0.appending($1) }
    }

    // MARK: Copying

    private func copy() {
        guard let limits = askLimits() else {
            return finish()
        }
        // The files open on the server are shared with the editing lane, which keeps a few for itself.
        let runner = CopyRunner(session: session, limits: limits.leavingRoomForEditing, silenceNotice: silenceNotice)
        repeat {
            runner.run(supply: supply, control: control) { event in
                handle(event)
            }
            // A copy can end well, or with a failure of its own, over a conversation that broke meanwhile.
            if runner.lostConnection {
                end(.lost)
            }
        } while takesOversized()
        if let plan = job.plan {
            finish(plan)
        }
        finish()
    }

    // MARK: Deleting

    // Does what a plan leaves for the end, on the thread that copies: only if every file of it was copied, nothing failed
    // and nobody told the run to end. Otherwise nothing is deleted.
    private func finish(_ plan: SyncPlan) {
        let isWhole = condition.withLock {
            halt == nil && counts.failureCount == 0 && damaged.isEmpty && counts.done == plan.copies.count
        }
        guard isWhole, !plan.deletions.isEmpty || !plan.dates.isEmpty else {
            return
        }
        // A pause waits for the answer to what was asked; a stop, only for a moment.
        let deadline = OSAllocatedUnfairLock<DispatchTime?>(initialState: nil)
        let giveUp: GiveUp = { [self] in
            switch condition.withLock({ halt }) {
            case nil, .pause: false
            case .lost: true
            case .stop: DispatchTime.now() > deadline.withLock { limit in
                limit = limit ?? .now() + Self.settleTime
                return limit!
            }
            }
        }
        let isHalted: GiveUp = { [self] in self.isHalted }
        do {
            // Copying may have taken hours: the folders are looked at again.
            guard try isInPlace(plan) else {
                return
            }
            if !plan.deletions.isEmpty {
                delivery.add([.deleting])
                let deletion = SyncDeletion(
                    plan: plan, session: session, local: local, isHalted: isHalted, giveUp: giveUp
                )
                try deletion.run(removed: syncedSoFar.removed) { deleted($0, $1, of: plan) }
            }
            if !plan.dates.isEmpty {
                try SyncDates(plan: plan, session: session, isHalted: isHalted, giveUp: giveUp).run { dated(plan.dates[$0].destination, $1) }
            }
        } catch SFTPError.gaveUp {
            // The run was told to end while it waited for the server.
        } catch {
            end(.lost)
        }
    }

    private func deleted(_ indices: [Int], _ outcome: SyncDeletion.Outcome, of plan: SyncPlan) {
        condition.withLock {
            switch outcome {
            case .removed:
                synced.removed.formUnion(indices.map { plan.deletions[$0].destination })
                synced.unconfirmed.subtract(indices.map { plan.deletions[$0].destination })
            case .unconfirmed:
                synced.unconfirmed.formUnion(indices.map { plan.deletions[$0].destination })
            case .failed(let reason):
                synced.unconfirmed.subtract(indices.map { plan.deletions[$0].destination })
                counts.deletionsFailed += indices.count
                record(plan.deletions[indices[indices.count - 1]].destination, reason, existing: nil)
            }
            counts.progress.deletionsDone = synced.removed.count + counts.deletionsFailed
            queueTally()
        }
    }

    private func dated(_ file: RelativePath, _ outcome: SyncDates.Outcome) {
        count { $0.progress.filesKnown += 1 }
        condition.withLock { _ = synced.unconfirmedDates.remove(file) }
        switch outcome {
        case .set:
            condition.withLock { _ = synced.dated.insert(file) }
            count { $0.progress.filesDone += 1 }
        case .unconfirmed:
            condition.withLock { _ = synced.unconfirmedDates.insert(file) }
        case .failed(let reason):
            condition.withLock { _ = synced.dated.remove(file) }
            settle(file, reason, size: nil)
        }
    }

    // Asks once about the files set aside, everything else being done, and tells whether they are to be copied now,
    // back in the list and without a limit; those left count as failures. The run ending first answers nothing.
    private func takesOversized() -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard halt == nil, !oversized.isEmpty else {
            return false
        }
        delivery.add([.askingOversized(TransferQueue.Oversized(
            names: oversized.prefix(TransferQueue.Oversized.namesKept).map { Self.shown($0.relative) }, count: oversized.count
        ))])
        while downloadsOversized == nil, halt == nil {
            condition.wait()
        }
        guard halt == nil, let downloads = downloadsOversized else {
            return false
        }
        let asked = oversized
        oversized = []
        guard downloads else {
            for file in asked {
                let key = Self.key(file.request)
                if left.contains(where: { Self.key($0) == key }) {
                    // What a run before this one brought of it is not gone on from any more.
                    file.request.removePartial(on: nil)
                    left.removeAll { Self.key($0) == key }
                }
                failed(file, .largerThanListed, existing: nil)
            }
            return false
        }
        for file in asked {
            var request = file.request
            request.byteLimit = nil
            unlimited.insert(file.relative)
            buffer.append(Handed(request: request, relative: file.relative, size: file.size))
        }
        return true
    }

    // Asks the server for its limits on a thread of its own, so that a server that does not answer never keeps a stop
    // waiting; `nil` once the run is told to end first, or the connection is lost.
    private func askLimits() -> SFTPLimits? {
        let answer = Latch<Result<SFTPLimits, any Error>>()
        let session = session
        Thread {
            answer.set(Result { try session.limits() })
        }.start()
        while true {
            if let result = answer.wait(until: Date().addingTimeInterval(0.05)) {
                guard let limits = try? result.get() else {
                    end(.lost)
                    return nil
                }
                return limits
            }
            if isHalted {
                return nil
            }
        }
    }

    // Gives the copy the next file decided, `later` while the walk has none ready, and the end once it ended.
    private func supply() -> CopyRunner.Supply {
        condition.lock()
        defer { condition.unlock() }
        while true {
            if halt != nil {
                return .end
            }
            if !buffer.isEmpty {
                // A file to replace that this copy made meanwhile is not replaced: the copy checks the identity it was decided on.
                let next = buffer.removeFirst()
                condition.broadcast()
                var request = next.request
                if excess > unknownSizeLimit, request.byteLimit != nil {
                    request.byteLimit = next.size
                }
                lastTag += 1
                flights[lastTag] = Flight(request: request, relative: next.relative, size: next.size)
                counts.handedOver += 1
                queueTally()
                return .copy(request, tag: lastTag)
            }
            if walkEnded {
                return .end
            }
            if !flights.isEmpty {
                return .later
            }
            condition.wait()
        }
    }

    // Counts what the copy tells; on the thread that copies.
    private func handle(_ event: CopyRunner.Event) {
        if case .silent(let seconds) = event {
            silent = true
            delivery.add([.silent(seconds)])
            return
        }
        if silent {
            silent = false
            delivery.add([.silent(nil)])
        }
        switch event {
        case .progress(let tag, let confirmed):
            guard var flight = flights[tag] else {
                return
            }
            let before = flight.confirmed
            flight.confirmed = confirmed
            flights[tag] = flight
            countExcess(of: flight, from: before, to: confirmed)
            // What a copy counted before is in the total, so the total never goes below zero.
            count { $0.progress.confirmedBytes = $0.progress.confirmedBytes.subtractingClamped(before).addingClamped(confirmed) }
        case .finished(let tag, let result):
            guard let flight = flights.removeValue(forKey: tag) else {
                return
            }
            finished(flight, result)
        case .partial(let tag, let identity):
            // A partial file this copy writes is something it made: the walk never offers to replace it.
            if let flight = flights[tag] {
                condition.withLock { created[identity] = flight.relative.hashValue }
            }
        case .started, .silent, .serverUntouched:
            // The size the walk found is counted; a copy that measures another one corrects it when it ends.
            break
        }
    }

    // Counts how far a download is past the size it was listed with, as its bytes go from one number to another.
    private func countExcess(of flight: Flight, from before: UInt64, to now: UInt64) {
        guard flight.request.byteLimit != nil else {
            return
        }
        condition.withLock {
            excess = excess.subtractingClamped(before.subtractingClamped(flight.size)).addingClamped(now.subtractingClamped(flight.size))
        }
    }

    private func finished(_ flight: Flight, _ result: Result<CopyOutcome, CopyError>) {
        // Only what is done stays counted: a file that failed is not here, and one to go on from is counted when it goes on.
        countExcess(of: flight, from: flight.confirmed, to: (try? result.get())?.bytes ?? 0)
        switch result {
        case .success(let outcome):
            count {
                $0.done += 1
                $0.progress.filesDone += 1
                $0.progress.confirmedBytes = $0.progress.confirmedBytes.subtractingClamped(flight.confirmed).addingClamped(outcome.bytes)
                $0.progress.knownBytes = $0.progress.knownBytes.subtractingClamped(flight.size).addingClamped(outcome.bytes)
                $0.wroteInPlace += outcome.wroteInPlace ? 1 : 0
                $0.withoutAtomicReplace += outcome.withoutAtomicReplace ? 1 : 0
                $0.grew += outcome.grew ? 1 : 0
                // Copied now: a run before this one may have left it halfway, and nothing of that is left.
                let key = Self.key(flight.request)
                left.removeAll { Self.key($0) == key }
            }
            condition.withLock {
                if job.plan != nil {
                    synced.copied.insert(flight.relative)
                }
                mend(flight.relative)
                if let aside = outcome.leftBehind {
                    leftBehind(flight.relative, aside)
                }
            }
        case .failure(.stopped):
            condition.withLock { leave(flight.request) }
        case .failure(.remote(let error)) where !Self.isRefusal(error):
            condition.withLock { leave(flight.request) }
            end(.lost)
        // A synchronization asks nothing halfway.
        case .failure(.tooLarge) where job.plan == nil && condition.withLock({ setAside(flight) }):
            break
        case .failure(let error):
            // What has the name may be what this same copy made: it is told once the run ends.
            var existing: LocalIdentity?
            if flight.request.direction == .download, error == .destinationExists || error == .destinationChanged {
                existing = (try? flight.request.localFolder.entry(named: flight.request.localName))?.identity
            }
            condition.withLock {
                let reason = job.plan != nil && Self.tellsAChange(error) ? .changedSinceCompared : Self.reason(error)
                if case .replaceCut(let aside, _) = error {
                    // Its temporary file may be the only one with the new version: nothing removes it.
                    let key = Self.key(flight.request)
                    left.removeAll { Self.key($0) == key }
                    harm(flight.relative, reason, cut: .init(aside: aside, old: flight.request.expectedDestination))
                } else if reason.damagesDestination {
                    harm(flight.relative, reason, cut: nil)
                }
                counts.progress.confirmedBytes = counts.progress.confirmedBytes.subtractingClamped(flight.confirmed)
                failed(Handed(request: flight.request, relative: flight.relative, size: flight.size), reason, existing: existing)
            }
        }
    }

    // Keeps a download cut at its limit to ask about it at the end, unless there are too many: nothing of it was kept.
    // With the lock held.
    private func setAside(_ flight: Flight) -> Bool {
        guard oversized.count < Self.oversizedKept else {
            return false
        }
        oversized.append(Handed(request: flight.request, relative: flight.relative, size: flight.size))
        counts.progress.confirmedBytes = counts.progress.confirmedBytes.subtractingClamped(flight.confirmed)
        queueTally()
        return true
    }

    // Counts a file given to the copy as failed, and its bytes as dealt with. With the lock held.
    private func failed(_ file: Handed, _ reason: TransferQueue.FailureReason, existing: LocalIdentity?) {
        record(file.relative, reason, existing: existing)
        counts.progress.filesDone += 1
        counts.progress.knownBytes = counts.progress.knownBytes.subtractingClamped(file.size)
        counts.progress.passedBytes = counts.progress.passedBytes.addingClamped(file.size)
        queueTally()
    }

    // Ends the run once the copy returned: the walk is told to stop, and how it ended goes to the queue.
    private func finish() {
        let ended: End = condition.withLock {
            copyEnded = true
            return switch halt {
            case .stop:
                .stopped
            case .lost:
                .interrupted
            case .pause:
                .paused
            case nil:
                .finished
            }
        }
        if ended == .stopped {
            settle()
        }
        delivery.add([.tally, .ended(ended)])
    }

    // Waits, for a short while, until the server has taken what a stopped copy sent last: what it removes comes before.
    private func settle() {
        let inbox = ReplyInbox()
        let folder = job.direction == .upload ? job.destination.bytes : job.source.bytes
        session.send({ .linkStat(id: $0, path: folder) }, priority: .control, to: inbox, tag: 0)
        _ = inbox.next(until: .now() + Self.settleTime)
    }

    // MARK: Counting

    private var isHalted: Bool {
        condition.withLock { halt != nil }
    }

    // Whether the copy has ended, or was told to: nobody needs the count any more.
    private var isCopyOver: Bool {
        condition.withLock { copyEnded || halt != nil }
    }

    private func isCreated(_ identity: LocalIdentity, forOther relative: RelativePath) -> Bool {
        condition.withLock { isMade(identity, forOther: relative.hashValue) }
    }

    // Tells whether something of this Mac was made by this run, or by one before it for another path: what a run before
    // made for this same path is the very file or folder this one goes on with. With the lock held.
    private func isMade(_ identity: LocalIdentity, forOther key: Int) -> Bool {
        created[identity] != nil || inherited[identity].map { $0 != key } ?? false
    }

    // Tells the run to end; stopping wins over anything, and a lost connection over a pause.
    private func end(_ reason: Halt) {
        condition.withLock {
            switch (halt, reason) {
            case (nil, _), (_, .stop), (.pause, .lost):
                halt = reason
            default:
                break
            }
            condition.broadcast()
        }
    }

    private func count(_ change: (inout Tally) -> Void) {
        condition.withLock {
            change(&counts)
            queueTally()
        }
    }

    // Asks for the totals to reach the queue; one request waits at a time. With the lock held.
    private func queueTally() {
        guard !tallyQueued else {
            return
        }
        tallyQueued = true
        delivery.add([.tally])
    }

    private func fail(_ relative: RelativePath, _ reason: TransferQueue.FailureReason) {
        condition.withLock {
            record(relative, reason, existing: nil)
            queueTally()
        }
    }

    // Keeps a file of the server that was left missing or halfway, to be told until it is whole. With the lock held.
    private func harm(_ relative: RelativePath, _ reason: TransferQueue.FailureReason, cut: Damage.Cut?) {
        mend(relative)
        lastDamage += 1
        damaged[relative] = Damage(failure: TransferQueue.Failure(name: Self.shown(relative), reason: reason), cut: cut, order: lastDamage)
    }

    // Forgets that a file of the server was left missing or halfway: it is whole, or was left so again. An old version of
    // it that stays there under another name is told. With the lock held.
    private func mend(_ relative: RelativePath) {
        if let damage = damaged.removeValue(forKey: relative), damage.keepsAside, let cut = damage.cut {
            leftBehind(relative, cut.aside)
        }
    }

    // Counts an old version that stays on the server, and keeps its name among the first ones. With the lock held.
    private func leftBehind(_ relative: RelativePath, _ aside: FileName) {
        counts.leftBehindCount += 1
        if counts.leftBehind.count < TransferQueue.failuresKept {
            counts.leftBehind.append((Self.shown(relative), Self.shown(RelativePath([aside]))))
        }
    }

    // Keeps a failure among the first ones and counts it, unless the file was left missing or halfway, which is told
    // already. With the lock held.
    private func record(_ relative: RelativePath, _ reason: TransferQueue.FailureReason, existing: LocalIdentity?) {
        guard damaged[relative] == nil else {
            return
        }
        if counts.failures.count < TransferQueue.failuresKept {
            if let existing {
                clashCandidates[counts.failures.count] = (existing, relative.hashValue)
            }
            counts.failures.append(TransferQueue.Failure(name: Self.shown(relative), reason: reason))
        }
        counts.failureCount += 1
    }

    /// The report of the run, once it ended, with what was left missing or halfway on the server first, all of it: a file refused because something had its name is a clash if that something is what this copy made.
    func report(stopped: Bool, lostConnection: Bool) -> TransferQueue.Report {
        condition.withLock {
            var failures = counts.failures
            for (index, candidate) in clashCandidates where isMade(candidate.identity, forOther: candidate.key) {
                failures[index] = TransferQueue.Failure(name: failures[index].name, reason: .nameClash)
            }
            return TransferQueue.Report(
                // Stopped before it went again through what the runs before it copied, it counts it all the same.
                done: stopped && job.plan != nil ? synced.copied.count : counts.done,
                skipped: counts.skipped,
                omitted: counts.omitted,
                failures: Self.failures(of: damaged) + failures,
                failureCount: damaged.count + counts.failureCount,
                stopped: stopped,
                lostConnection: lostConnection,
                deleted: synced.removed.count,
                pendingDeletions: (job.plan?.deletions.count ?? 0) - synced.removed.count - synced.unconfirmed.count - counts.deletionsFailed,
                unconfirmedDeletions: synced.unconfirmed.count,
                datesSet: synced.dated.count,
                unconfirmedDates: synced.unconfirmedDates.count
            )
        }
    }

    /// The failures of the files left missing or halfway on the server, in the order they were found.
    static func failures(of damage: [RelativePath: Damage]) -> [TransferQueue.Failure] {
        damage.values.sorted { $0.order < $1.order }.map(\.failure)
    }

    private static func shown(_ relative: RelativePath) -> String {
        relative.components.map { DisplayName.text(for: $0.bytes).text }.joined(separator: "/")
    }

    // Tells a refusal of the server, after which the session goes on, from a broken conversation.
    private static func isRefusal(_ error: SFTPError) -> Bool {
        if case .status = error {
            return true
        }
        return false
    }

    // Keeps a copy whose partial file stays, once: a run before may have left the same file, with a folder of this Mac open.
    private func leave(_ request: CopyRequest) {
        let key = Self.key(request)
        left.removeAll { Self.key($0) == key }
        left.append(request)
    }

    // What tells a copy from another: its direction and the paths of its file on both sides.
    private static func key(_ request: CopyRequest) -> [UInt8] {
        let remote = request.remoteFolder + [0x2F] + request.remoteName.bytes
        let local = request.localFolder.path + [0x2F] + request.localName.bytes
        return [request.direction == .download ? 0 : 1] + remote + [0] + local
    }

    // Tells whether a copy failed because one of the two sides is not what was seen when they were compared.
    private static func tellsAChange(_ error: CopyError) -> Bool {
        switch error {
        case .sourceChanged, .sourceShrank, .notRegularFile, .destinationExists, .destinationChanged, .destinationIsFolder, .destinationIsLink,
             .local(ENOENT), .remote(.status(.noSuchFile, _)):
            true
        default:
            false
        }
    }

    /// Tells why the walk left something out, or `nil` for what is left out without being a failure.
    static func reason(_ reason: SkipReason) -> TransferQueue.FailureReason? {
        switch reason {
        case .excluded:
            nil
        case .link:
            .link
        case .special:
            .special
        case .suspiciousName:
            .suspiciousName
        case .notAllowedOnMac:
            .notAllowedOnMac
        case .tooDeep:
            .tooDeep
        case .failed(let failure):
            .failed(failure)
        }
    }

    /// What a download of a server that sends its file a few bytes at a time says, for the log and the report.
    static let stallText = "the server sends the file a few bytes at a time"

    /// Tells why a copy of one file failed.
    static func reason(_ error: CopyError) -> TransferQueue.FailureReason {
        switch error {
        case .notRegularFile:
            .notRegularFile
        case .sourceShrank:
            .sourceShrank
        case .sourceChanged:
            .sourceChanged
        case .noSpace:
            .noSpace
        case .sizeMismatch:
            .sizeMismatch
        case .destinationExists:
            .destinationExists
        case .destinationIsFolder:
            .destinationIsFolder
        case .destinationIsLink:
            .destinationIsLink
        case .destinationChanged:
            .destinationChanged
        case .destinationInUse:
            .openForEditing
        case .partialReplaced:
            .partialReplaced
        case .tooLarge:
            .largerThanListed
        case .serverStalls:
            .failed(.browse(.other(stallText)))
        case .local(let code):
            .failed(OperationFailure(POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)))
        case .remote(let error):
            .failed(OperationFailure(error))
        case .leftHalfway:
            .leftHalfway
        case .failedHalfway(let error):
            .failedHalfway(reason(error))
        case .replaceCut(let old, let new):
            .replaceCut(old: shown(RelativePath([old])), new: shown(RelativePath([new])))
        case .stopped:
            // Not reached: a paused or stopped copy is no failure.
            .failed(.browse(.other("stopped")))
        }
    }

    private static func reason(_ error: any Error) -> TransferQueue.FailureReason {
        if let error = error as? CopyError {
            return reason(error)
        }
        return .failed(OperationFailure(error))
    }
}

extension UInt64 {
    /// Adds without going past the largest value: the sizes of a server may be made up, and an overflow would end the app.
    func addingClamped(_ other: UInt64) -> UInt64 {
        let (sum, overflow) = addingReportingOverflow(other)
        return overflow ? .max : sum
    }

    /// Subtracts without going below zero.
    func subtractingClamped(_ other: UInt64) -> UInt64 {
        self > other ? self - other : 0
    }
}

extension TransferQueue.FileFacts {
    /// What is known of a file, with its date in seconds since 1970.
    init(size: UInt64?, seconds: UInt32?) {
        self.init(size: size, modified: seconds.map { Date(timeIntervalSince1970: TimeInterval($0)) })
    }
}
