// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation
import os

/// The copies of a window between this Mac and the server, one item after another, each with many files at once.
@MainActor
@Observable
public final class TransferQueue {
    public typealias ID = Int

    /// Which way an item copies.
    public enum Direction: Sendable {
        case download, upload
    }

    /// What an item does.
    public enum Kind: Sendable {
        /// Copies what was chosen, whole folders included.
        case copy
        /// Carries out what was marked in a comparison.
        case synchronize
        /// Gives files the date of the ones they were compared with.
        case setDates
    }

    /// What is known of a file: its size and the date it last changed.
    public struct FileFacts: Equatable, Sendable {
        public let size: UInt64?
        public let modified: Date?
    }

    /// A file of the copy that is already at the destination, which the person decides about.
    public struct Conflict: Equatable, Sendable {
        /// Its name, as it is shown.
        public let name: String
        /// The folder of the destination it is in, as it is shown.
        public let folder: String
        public let existing: FileFacts
        public let incoming: FileFacts
        /// Whether a partial file of ours is there to go on from.
        public let canContinue: Bool

        /// Tells whether both files have the size and the date that replacing if changed looks at, so that it would leave this one.
        public var looksSame: Bool {
            existing == incoming
        }
    }

    /// The files of a download that turned out much larger than the server listed them, which the person decides about at once.
    public struct Oversized: Equatable, Sendable {
        /// The most names kept.
        public static let namesKept = 5

        /// The paths of the first ones inside what was chosen, as they are shown.
        public let names: [String]
        public let count: Int
    }

    /// What the person decides about a file that is already at the destination.
    public enum Decision: Equatable, Sendable {
        case replace
        /// Replaces it only if its size or its date is not that of the new one.
        case replaceIfChanged
        case skip
        /// Replaces it, going on from the partial file of ours.
        case continueCopy
        /// Stops the whole item; what was copied stays.
        case cancel
    }

    /// How far an item has gone.
    public struct Progress: Equatable, Sendable {
        /// The bytes the destination confirmed: written on this Mac, or answered OK by the server.
        public var confirmedBytes: UInt64 = 0
        /// The bytes of the files known so far that are being copied.
        public var knownBytes: UInt64 = 0
        /// The files that ended: copied, skipped or failed.
        public var filesDone = 0
        /// The files the walk has found so far.
        public var filesKnown = 0
        /// Whether the walk has found every file, so that the totals are final.
        public var walkFinished = false
        /// The bytes confirmed per second in the last seconds, once there is something to tell.
        public var bytesPerSecond: Double?
        /// The seconds left, once the totals are known and there is a speed.
        public var secondsLeft: Double?
        /// The files of everything chosen, counted ahead of the walk that decides them; `nil` until the count ends.
        public var countedFiles: Int?
        /// The bytes of everything chosen, counted ahead of the walk that decides them; `nil` until the count ends.
        public var countedBytes: UInt64?
        /// The bytes of the files that ended without being copied: skipped, left as they were, or failed.
        public var passedBytes: UInt64 = 0
        /// How many things a synchronization is to delete once everything is copied.
        public var deletions = 0
        /// How many of them are dealt with: deleted, or not without failing.
        public var deletionsDone = 0

        /// The bytes dealt with: confirmed, and those of the files that ended without being copied.
        public var doneBytes: UInt64 {
            confirmedBytes.addingClamped(passedBytes)
        }

        /// The files of everything chosen: those the walk found once it ended, which is exact, or else those counted ahead.
        public var totalFiles: Int? {
            walkFinished ? filesKnown : countedFiles
        }

        /// The bytes of everything chosen: those the walk found once it ended, which is exact, or else those counted ahead.
        public var totalBytes: UInt64? {
            walkFinished ? knownBytes.addingClamped(passedBytes) : countedBytes
        }

        /// How much is done, from 0 to 1, once the totals are known: by bytes, or by files when there are no bytes.
        public var fraction: Double? {
            guard let totalBytes, let totalFiles else {
                return nil
            }
            guard totalBytes > 0 else {
                return totalFiles > 0 ? min(1, Double(filesDone) / Double(totalFiles)) : nil
            }
            return min(1, Double(doneBytes) / Double(totalBytes))
        }

        /// The bytes left to deal with, once the totals are known.
        public var remainingBytes: UInt64? {
            totalBytes.map { $0.subtractingClamped(doneBytes) }
        }
    }

    /// Why something of an item was not copied.
    public enum FailureReason: Equatable, Sendable {
        /// A symbolic link inside a folder: it is never followed.
        case link
        /// A named pipe, a socket or a device.
        case special
        /// A name the app marks as suspicious: it makes no such names.
        case suspiciousName
        /// A name this Mac does not take.
        case notAllowedOnMac
        /// A folder deeper than a copy goes.
        case tooDeep
        /// On this Mac it would have the name of something else this copy made.
        case nameClash
        /// A symbolic link has the name at the destination: it is never followed or replaced.
        case destinationIsLink
        /// A folder has the name at the destination, and a file never replaces a folder.
        case destinationIsFolder
        /// A file has the name at the destination of a folder, and a folder never replaces a file.
        case destinationIsFile
        /// Something appeared at the destination while the file was copied.
        case destinationExists
        /// The file at the destination is not the one the person chose to replace.
        case destinationChanged
        /// Something else took the name of the partial or temporary file while it was written, so the copy was not put in place.
        case partialReplaced
        /// The file is much larger than the server listed it, and was left where it is.
        case largerThanListed
        /// The source is not a regular file any more.
        case notRegularFile
        /// The file of the server ended before the size it had at the start.
        case sourceShrank
        /// The original changed while it was read.
        case sourceChanged
        /// It is not what was seen when the two folders were compared, or is not reached as it was: it was left as it is.
        case changedSinceCompared
        /// It was not deleted: the source has something with its name, or did not say that it has nothing.
        case appearedInSource
        /// The folder was not removed, because these names are still in it: the first ones, as they are shown.
        case notEmptied(names: [String])
        /// It was not deleted: its disk has no Trash.
        case noTrash
        /// One of the two folders is no longer the one that was compared: nothing was done.
        case placeChanged
        /// The server said it had given the file the date, and the file does not have it.
        case dateNotSet
        /// The file of the server is open for editing in a window of the app: it was left as it is.
        case openForEditing
        /// The disk of this Mac has no room for the file.
        case noSpace
        /// The copy does not measure what the original did.
        case sizeMismatch
        /// The copy was cut while it replaced the file, which may be missing on the server: the old version may have one
        /// of these names there, and the new one the other.
        case replaceCut(old: String, new: String)
        /// The copy was stopped, or the connection was lost, while it wrote over the file, which is halfway on the server.
        case leftHalfway
        /// The copy failed for this reason while it wrote over the file, which is halfway on the server.
        indirect case failedHalfway(FailureReason)
        /// The server or this Mac refused, or what was wanted could not be read.
        case failed(OperationFailure)

        /// Whether it leaves the file of the server missing or halfway, which is told even if the item is stopped later.
        var damagesDestination: Bool {
            switch self {
            case .replaceCut, .leftHalfway, .failedHalfway:
                true
            default:
                false
            }
        }
    }

    /// Something of an item that was not copied, and why.
    public struct Failure: Equatable, Sendable {
        /// Its path inside what was chosen, as it is shown.
        public let name: String
        public let reason: FailureReason
    }

    /// How a run of an item ended.
    public struct Report: Equatable, Sendable {
        /// The files copied.
        public let done: Int
        /// The files left as they were at the destination, as the person decided.
        public let skipped: Int
        /// The files the Mac leaves on disks that are not its own, which are not uploaded.
        public let omitted: Int
        /// The files left missing or halfway on the server, all of them, and then the first of the other failures, `failuresKept` at most.
        public let failures: [Failure]
        public let failureCount: Int
        public let stopped: Bool
        public let lostConnection: Bool
        /// What a synchronization deleted, or found gone.
        public internal(set) var deleted = 0
        /// What a synchronization did not try to delete, because something was not copied or because it ended before.
        public internal(set) var pendingDeletions = 0
        /// What a synchronization asked the server to delete without having an answer: it may be gone or not.
        public internal(set) var unconfirmedDeletions = 0
        /// The files that were given the date of the source, or had it already.
        public internal(set) var datesSet = 0
        /// The files the server was asked to give a date without having an answer.
        public internal(set) var unconfirmedDates = 0
    }

    /// Where an item stands.
    public enum State: Equatable, Sendable {
        /// Waits for its turn.
        case waiting
        /// Walks what was chosen; nothing is being copied yet.
        case preparing
        case copying
        /// Everything of a synchronization is copied, and it deletes.
        case deleting
        /// Waits for the person to decide about a file that is already at the destination.
        case deciding(Conflict)
        /// Everything else is done, and it waits for the person to decide about the files larger than the server listed them.
        case askingOversized(Oversized)
        /// Lets what is in flight end before it stops.
        case pausing
        case paused
        /// The connection was lost; it goes on with the same server once connected again.
        case interrupted
        case finished(Report)
        case stopped(Report)
    }

    /// One item of the queue: what one copy chose.
    public struct Item: Identifiable, Equatable, Sendable {
        public let id: ID
        public let kind: Kind
        public let direction: Direction
        /// The name of what was chosen, when it was one thing; otherwise the first of them.
        public let title: String
        /// How many things were chosen.
        public let count: Int
        /// The folder copied from, as it is shown.
        public let from: String
        /// The folder copied to, as it is shown.
        public let to: String
        public var state: State
        public var progress: Progress
    }

    /// The most failures kept, and written to the log, for one item, besides the files left missing or halfway on the server.
    public nonisolated static let failuresKept = 20

    /// The most seconds closing waits for a run to end or for its partial files to go, with a server that does not answer.
    static let closingTime: TimeInterval = 3

    /// How many seconds of progress the speed is measured over.
    static let speedWindow: TimeInterval = 5

    public private(set) var items: [Item] = []

    /// The seconds the server has not answered while an item waits for it, once that passes `CopyRunner.silenceNotice`.
    public private(set) var silentFor: Int?

    /// Whether the list of copies is on screen, which whoever draws it says: a failure is seen while it is.
    public var isShown = false {
        didSet {
            if isShown {
                seenFailures.formUnion(items.filter(Self.endedWithFailures).map(\.id))
            }
        }
    }

    /// How many copies ended with something not copied and have not been on screen since.
    public var unseenFailureCount: Int {
        items.count { Self.endedWithFailures($0) && !seenFailures.contains($0.id) }
    }

    // The items that ended with failures and were on screen after.
    private var seenFailures: Set<ID> = []

    private static func endedWithFailures(_ item: Item) -> Bool {
        switch item.state {
        case .finished(let report), .stopped(let report):
            report.failureCount > 0
        default:
            false
        }
    }

    /// Tells whether something waits, runs, waits for a decision or is paused, which closing would leave halfway.
    public var isBusy: Bool {
        items.contains {
            switch $0.state {
            case .waiting, .preparing, .copying, .deleting, .deciding, .askingOversized, .pausing, .paused:
                true
            case .interrupted, .finished, .stopped:
                false
            }
        }
    }

    /// Tells whether something waits, runs or waits for a decision, which disconnecting would interrupt; a paused item stays paused.
    public var hasCopyUnderway: Bool {
        items.contains {
            switch $0.state {
            case .waiting, .preparing, .copying, .deleting, .deciding, .askingOversized, .pausing:
                true
            case .paused, .interrupted, .finished, .stopped:
                false
            }
        }
    }

    /// The item that runs now: it walks, copies, asks about a file or lets what is in flight end.
    public var current: Item? {
        items.first {
            switch $0.state {
            case .preparing, .copying, .deleting, .deciding, .askingOversized, .pausing:
                true
            case .waiting, .paused, .interrupted, .finished, .stopped:
                false
            }
        }
    }

    /// Tells whether an item can be put back in its turn: a paused one always, an interrupted one once connected to its server again.
    public func canResume(_ item: ID) -> Bool {
        switch state(of: item) {
        case .paused:
            true
        case .interrupted:
            session != nil && entries[item]?.server == server
        default:
            false
        }
    }

    /// Tells whether an item the lost connection interrupted can go on, connected to its server again.
    public var canResumeInterrupted: Bool {
        items.contains { $0.state == .interrupted && canResume($0.id) }
    }

    /// The server a copy belongs to: the account `ssh` went to once the configuration was read, and those of the
    /// servers on the way, if it went through any. Two places written alike that resolve to other accounts are other servers.
    struct Server: Hashable, Sendable {
        let account: ServerAccount
        let jumps: [ServerAccount]
    }

    /// What tells the server of a connection from another one with the same account: the key it presented.
    enum HostKey: Hashable, Sendable {
        case presented(PresentedHostKey)
        /// The connection did not learn it, so it is the server of no other connection.
        case unknown(UUID)

        /// Takes the key of a connection, once for each.
        init(_ key: PresentedHostKey?) {
            self = key.map(Self.presented) ?? .unknown(UUID())
        }
    }

    // What the queue keeps of an item besides what it shows.
    private struct Entry {
        let job: TransferJob
        /// The server the item belongs to.
        let server: Server
        /// The decision taken for every file, kept when the item resumes.
        var standing: Decision?
        /// Whether a run of it ended before finishing, so that the next one takes what it copied as done.
        var resuming = false
        /// The copies that ended paused or with the connection lost, whose partial files stay.
        var leftovers: [CopyRequest] = []
        /// What its runs made on this Mac, with the key of the path it was made for.
        var made: [LocalIdentity: Int] = [:]
        /// The files the person chose to download whatever they measure.
        var unlimited: Set<RelativePath> = []
        /// How far its downloads have gone past the sizes the server listed them with.
        var excess: UInt64 = 0
        /// What its runs did of a synchronization.
        var synced = SyncDone()
        /// The files of the server its runs left missing or halfway, until they are whole again.
        var damage: [RelativePath: TransferRun.Damage] = [:]
        /// Whom to tell once it finishes, however many runs it takes.
        var whenFinished: (@MainActor (ID, Report) -> Void)?
    }

    @ObservationIgnored private let local: PaneModel
    @ObservationIgnored private let remote: PaneModel
    @ObservationIgnored private let log: @MainActor (String) -> Void
    @ObservationIgnored private let silenceNotice: TimeInterval
    @ObservationIgnored private let unknownSizeLimit: UInt64
    @ObservationIgnored private let localDirectory: any FileOperations & Sendable
    @ObservationIgnored private var entries: [ID: Entry] = [:]
    @ObservationIgnored private var running: (id: ID, run: TransferRun)?
    // Watched, so that what can resume shows again once connected to the server of an item.
    private var session: SFTPSession?
    private var server: Server?
    @ObservationIgnored private var hostKey = HostKey(nil)
    @ObservationIgnored private var lastID = 0
    @ObservationIgnored private var samples: [(time: UInt64, bytes: UInt64)] = []
    @ObservationIgnored private var idle: [CheckedContinuation<Void, Never>] = []

    /// Creates a queue whose copies refresh these panes and write to this log.
    public convenience init(local: PaneModel, remote: PaneModel, log: @escaping @MainActor (String) -> Void) {
        self.init(local: local, remote: remote, log: log, silenceNotice: CopyRunner.silenceNotice)
    }

    // Takes how long a silence is and how much is downloaded of a file without a size, so that a test can make them short.
    init(
        local: PaneModel, remote: PaneModel, log: @escaping @MainActor (String) -> Void, silenceNotice: TimeInterval,
        unknownSizeLimit: UInt64 = TransferRun.unknownSizeLimit, localDirectory: any FileOperations & Sendable = LocalDirectory()
    ) {
        self.local = local
        self.remote = remote
        self.log = log
        self.silenceNotice = silenceNotice
        self.unknownSizeLimit = unknownSizeLimit
        self.localDirectory = localDirectory
    }

    // MARK: Adding

    /// Adds an item that downloads rows of a folder of the server into a folder of this Mac; `nil` without a connection.
    public func download(_ rows: [FileItem], from folder: FilePath, to localFolder: FilePath) -> ID? {
        add(.download, rows, from: folder, to: localFolder)
    }

    /// Adds an item that uploads rows of a folder of this Mac into a folder of the server; `nil` without a connection.
    public func upload(_ rows: [FileItem], from localFolder: FilePath, to folder: FilePath) -> ID? {
        add(.upload, rows, from: localFolder, to: folder)
    }

    private func add(_ direction: Direction, _ rows: [FileItem], from source: FilePath, to target: FilePath) -> ID? {
        guard session != nil, let server, let first = rows.first else {
            return nil
        }
        var seen: Set<FileName> = []
        let roots = rows.filter { seen.insert($0.name).inserted }.map { TransferJob.Root(name: $0.name, kind: $0.kind) }
        lastID += 1
        let job = TransferJob(direction: direction, roots: roots, source: source, destination: target)
        entries[lastID] = Entry(job: job, server: server)
        items.append(Item(
            id: lastID, kind: .copy, direction: direction, title: first.displayName, count: roots.count,
            from: source.displayText, to: target.displayText, state: .waiting, progress: Progress()
        ))
        schedule()
        return lastID
    }

    /// Adds an item that carries out a plan in the folders it was made for, which it says itself; `nil` for an empty plan,
    /// if this is not connected to its server, or if the folder of the server is reached through a link it does not resolve.
    ///
    /// It copies first and deletes after, only if nothing failed, and never asks: what is not as it was seen fails.
    /// `whenFinished` is told once it did all it could, with failures or without them, and never if it is stopped.
    func synchronize(_ plan: SyncPlan, whenFinished: (@MainActor (ID, Report) -> Void)? = nil) -> ID? {
        guard session != nil, let server, server == plan.place.server, !plan.place.hasLink, !plan.isEmpty else {
            return nil
        }
        // It is shown with the paths of the window, and carried out with the one the server resolved.
        let isUpload = plan.direction == .upload
        let (source, target) = isUpload ? (plan.place.local, plan.place.remote) : (plan.place.remote, plan.place.local)
        lastID += 1
        let direction: Direction = isUpload ? .upload : .download
        entries[lastID] = Entry(
            job: TransferJob(direction: direction, roots: [], source: plan.source, destination: plan.destination, plan: plan), server: server
        )
        entries[lastID]?.whenFinished = whenFinished
        items.append(Item(
            id: lastID, kind: plan.isOnlyDates ? .setDates : .synchronize, direction: direction,
            title: source.lastComponent.map { DisplayName.text(for: $0.bytes).text } ?? source.displayText,
            count: plan.folders.count + plan.copies.count + plan.deletions.count + plan.dates.count,
            from: source.displayText, to: target.displayText, state: .waiting, progress: Progress()
        ))
        schedule()
        return lastID
    }

    // MARK: What the person does

    /// Decides about the file an item asks about, and, with `forAll`, about the rest of that item.
    public func decide(_ decision: Decision, forAll: Bool, item: ID) {
        guard let running, running.id == item, case .deciding = state(of: item) else {
            return
        }
        running.run.decide(decision, forAll: forAll)
        set(item, running.run.hasHandedOver ? .copying : .preparing)
    }

    /// Decides about the files an item found larger than the server listed them: downloads them all without a limit, or leaves them.
    public func decideOversized(_ download: Bool, item: ID) {
        guard let running, running.id == item, case .askingOversized = state(of: item) else {
            return
        }
        running.run.decideOversized(download)
        set(item, .copying)
    }

    /// Lets what is in flight end and stops, leaving the partial files to go on from; an item that waits does not start.
    public func pause(_ item: ID) {
        switch state(of: item) {
        case .preparing, .copying, .deleting, .deciding, .askingOversized:
            running?.run.pause()
            set(item, .pausing)
        case .waiting:
            set(item, .paused)
        default:
            break
        }
    }

    /// Puts a paused item back in its turn, or an interrupted one when connected to its server again; it goes on from where it was.
    public func resume(_ item: ID) {
        switch state(of: item) {
        case .paused:
            set(item, .waiting)
        case .interrupted where session != nil && entries[item]?.server == server:
            set(item, .waiting)
        default:
            return
        }
        schedule()
    }

    /// Stops an item at once, removing its partial files; what was copied stays.
    public func stop(_ item: ID) {
        switch state(of: item) {
        case .preparing, .copying, .deleting, .deciding, .askingOversized, .pausing:
            running?.run.stop()
        case .waiting, .paused, .interrupted:
            let leftovers = entries[item]?.leftovers ?? []
            let damage = TransferRun.failures(of: entries[item]?.damage ?? [:])
            entries[item]?.leftovers = []
            let synced = entries[item]?.synced ?? SyncDone()
            let deletions = entries[item]?.job.plan?.deletions.count ?? 0
            set(item, .stopped(Report(
                done: synced.copied.count, skipped: 0, omitted: 0, failures: damage, failureCount: damage.count, stopped: true, lostConnection: false,
                deleted: synced.removed.count, pendingDeletions: deletions - synced.removed.count - synced.unconfirmed.count,
                unconfirmedDeletions: synced.unconfirmed.count, datesSet: synced.dated.count, unconfirmedDates: synced.unconfirmedDates.count
            )))
            removeLeftovers(leftovers, of: item)
        default:
            break
        }
    }

    /// How many copies of an item left a partial file that stays, for the tests.
    func leftoverCount(of id: ID) -> Int {
        entries[id]?.leftovers.count ?? 0
    }

    /// Takes out an item that is not running; the partial files it left stay, as when the app quits.
    public func remove(_ item: ID) {
        guard running?.id != item, let index = items.firstIndex(where: { $0.id == item }) else {
            return
        }
        items.remove(at: index)
        entries[item] = nil
        seenFailures.remove(item)
    }

    /// Moves an item that is not running up or down the queue.
    public func move(_ item: ID, by offset: Int) {
        guard running?.id != item, let index = items.firstIndex(where: { $0.id == item }) else {
            return
        }
        let moved = items.remove(at: index)
        items.insert(moved, at: min(max(0, index + offset), items.count))
    }

    /// Takes out the items that finished or were stopped.
    public func clearFinished() {
        for item in items {
            switch item.state {
            case .finished, .stopped:
                remove(item.id)
            default:
                break
            }
        }
    }

    /// Puts back in their turn the items the lost connection interrupted, when connected to the same server again.
    public func resumeInterrupted() {
        guard session != nil else {
            return
        }
        for item in items where item.state == .interrupted && entries[item.id]?.server == server {
            set(item.id, .waiting)
        }
        schedule()
    }

    // MARK: The connection

    /// Takes the session of a connection just made to a server; what waited for another server is interrupted.
    ///
    /// Without the key it presented, no plan made on another connection is carried out on it.
    func connected(_ session: SFTPSession, server: Server, hostKey: HostKey = HostKey(nil)) {
        self.session = session
        self.hostKey = hostKey
        self.server = server
        for item in items where item.state == .waiting && entries[item.id]?.server != server {
            set(item.id, .interrupted)
        }
        schedule()
    }

    /// Lets go of the session of a connection that ended; what runs or waits is interrupted.
    func connectionLost() {
        session = nil
        running?.run.interrupt()
        for item in items where item.state == .waiting {
            set(item.id, .interrupted)
        }
    }

    /// Ends what runs as a lost connection ends it and returns once nothing runs: nothing more starts, and every
    /// partial file stays, to go on from when the same files are copied again.
    func close() async {
        // With no session, the end of the run starts nothing that waits. A second barrier: a run that ends as a lost
        // connection lets go of the queue's session itself.
        session = nil
        server = nil
        running?.run.interrupt()
        if running != nil {
            // A server that does not answer never keeps a window from closing: past a few seconds the disconnection ends what is left.
            Task {
                try? await Task.sleep(for: .seconds(Self.closingTime))
                self.resumeIdle()
            }
            await withCheckedContinuation { idle.append($0) }
        }
        // Partial files a stop removes, from before the window closed, go first.
        if let removing {
            await Self.wait(for: removing, atMost: Self.closingTime)
        }
    }

    // Lets whoever waits for nothing to run go on.
    private func resumeIdle() {
        let waiting = idle
        idle = []
        for continuation in waiting {
            continuation.resume()
        }
    }

    // Waits for a task, but no longer than this many seconds.
    private static func wait(for task: Task<Void, Never>, atMost seconds: TimeInterval) async {
        let resumed = OSAllocatedUnfairLock(initialState: false)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resume = {
                if resumed.withLock({ done in defer { done = true }; return !done }) {
                    continuation.resume()
                }
            }
            Task {
                await task.value
                resume()
            }
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                resume()
            }
        }
    }

    // MARK: Running

    // Starts the first item that waits for the server connected, when nothing runs.
    private func schedule() {
        guard running == nil, let session, let server,
              let next = items.first(where: { $0.state == .waiting && entries[$0.id]?.server == server }),
              let entry = entries[next.id] else {
            return
        }
        let id = next.id
        // The run is known to its deliveries only once it is made.
        let made = MadeRun()
        let run = TransferRun(
            job: entry.job,
            session: session,
            hostKey: hostKey,
            resuming: entry.resuming,
            standing: entry.standing,
            leftovers: entry.leftovers,
            inherited: entry.made,
            unlimited: entry.unlimited,
            damaged: entry.damage,
            excess: entry.excess,
            synced: entry.synced,
            local: localDirectory,
            silenceNotice: silenceNotice,
            unknownSizeLimit: unknownSizeLimit
        ) { [weak self] events in
            guard let self, let run = made.run else {
                return
            }
            take(events, of: id, from: run)
        }
        made.run = run
        running = (id, run)
        samples = []
        set(id, .preparing)
        update(id) { $0.progress = Progress() }
        let verb = entry.job.direction == .upload ? "Upload" : "Download"
        let what = entry.job.plan.map(Self.logText) ?? Self.items(entry.job.roots.count)
        log((entry.resuming ? "Resume: " + verb.lowercased() : verb) + " " + what + " to " + LogText.quoted(entry.job.destination.displayText))
        run.start()
    }

    private func take(_ events: [TransferRun.Event], of id: ID, from run: TransferRun) {
        guard let running, running.run === run else {
            return
        }
        for event in events {
            switch event {
            case .tally:
                let tally = run.takeTally()
                showProgress(tally, of: id)
                if state(of: id) == .preparing, tally.handedOver > 0 {
                    set(id, .copying)
                }
            case .asking(let conflict):
                switch state(of: id) {
                case .preparing, .copying:
                    set(id, .deciding(conflict))
                default:
                    break
                }
            case .askingOversized(let files):
                switch state(of: id) {
                case .preparing, .copying:
                    set(id, .askingOversized(files))
                default:
                    break
                }
            case .deleting:
                switch state(of: id) {
                case .preparing, .copying:
                    set(id, .deleting)
                default:
                    break
                }
            case .silent(let seconds):
                silentFor = seconds
            case .ended(let end):
                ended(id, run, end)
            }
        }
    }

    private func showProgress(_ tally: TransferRun.Tally, of id: ID) {
        let progress = Self.timed(tally.progress, samples: &samples, now: DispatchTime.now().uptimeNanoseconds)
        update(id) { $0.progress = progress }
    }

    /// Adds the speed of the last seconds and, once the totals are known, the time left, keeping the samples of progress it measures with.
    ///
    /// A speed needs half a second of samples; samples older than `speedWindow` are dropped.
    static func timed(_ progress: Progress, samples: inout [(time: UInt64, bytes: UInt64)], now: UInt64) -> Progress {
        var timed = progress
        samples.append((now, progress.confirmedBytes))
        samples.removeAll { now - $0.time > UInt64(speedWindow * 1_000_000_000) }
        guard let first = samples.first, now - first.time >= 500_000_000, progress.confirmedBytes >= first.bytes else {
            return timed
        }
        let speed = Double(progress.confirmedBytes - first.bytes) / (Double(now - first.time) / 1_000_000_000)
        timed.bytesPerSecond = speed
        if speed > 0, let remaining = progress.remainingBytes {
            timed.secondsLeft = Double(remaining) / speed
        }
        return timed
    }

    private func ended(_ id: ID, _ run: TransferRun, _ end: TransferRun.End) {
        running = nil
        silentFor = nil
        run.shutDown()
        let report = run.report(stopped: end == .stopped, lostConnection: end == .interrupted)
        let tally = run.takeTally()
        if let standing = run.standingDecision {
            entries[id]?.standing = standing
        }
        // The run started with what the runs before it left, and kept only what is still left.
        entries[id]?.leftovers = run.leftovers
        entries[id]?.unlimited = run.downloadedWithoutLimit
        entries[id]?.made = end == .paused || end == .interrupted ? run.made : [:]
        entries[id]?.damage = run.damage
        entries[id]?.excess = run.excessSoFar
        entries[id]?.synced = run.syncedSoFar
        let job = entries[id]?.job
        switch end {
        case .finished:
            entries[id]?.leftovers = []
            entries[id]?.resuming = false
            set(id, .finished(report))
        case .stopped:
            let leftovers = entries[id]?.leftovers ?? []
            entries[id]?.leftovers = []
            set(id, .stopped(report))
            removeLeftovers(leftovers, of: id)
        case .paused:
            entries[id]?.resuming = true
            set(id, .paused)
        case .interrupted:
            entries[id]?.resuming = true
            // The session is gone: nothing more starts on it. A connection made since is another one.
            if session === run.session {
                session = nil
            }
            set(id, .interrupted)
        }
        if isShown {
            seenFailures.insert(id)
        }
        if let job {
            write(report, tally, of: job, end: end)
            if report.done > 0 || report.deleted > 0 || end == .finished {
                refresh(job)
            }
        }
        resumeIdle()
        schedule()
        if end == .finished {
            entries[id]?.whenFinished?(id, report)
        }
    }

    // Removes the partial files an item left, one removal after another, on a worker of their own, with the session of its server if it is connected.
    @ObservationIgnored private var removing: Task<Void, Never>?

    private func removeLeftovers(_ leftovers: [CopyRequest], of id: ID) {
        guard !leftovers.isEmpty else {
            return
        }
        let session = entries[id]?.server == server ? session : nil
        let previous = removing
        removing = Task {
            await previous?.value
            let worker = Worker(name: "transfer cleanup")
            _ = try? await worker.run {
                for request in leftovers {
                    request.removePartial(on: session)
                }
            }
            worker.shutDown()
        }
    }

    // Lists again the folder a pane shows when an item copied into it, quietly: the rows shown stay until the new ones are all there.
    private func refresh(_ job: TransferJob) {
        let pane = job.direction == .upload ? remote : local
        // The pane shows the folder by the path the person went to, which may go through a link.
        let shown = job.direction == .upload ? job.plan?.place.remote ?? job.destination : job.destination
        guard pane.path == shown else {
            return
        }
        Task {
            await pane.reload()
        }
    }

    // MARK: Log

    private func write(_ report: Report, _ tally: TransferRun.Tally, of job: TransferJob, end: TransferRun.End) {
        let upload = job.direction == .upload
        for failure in report.failures {
            log((upload ? "Could not upload " : "Could not download ") + LogText.quoted(failure.name) + ": " + Self.logText(failure.reason))
        }
        if report.failureCount > report.failures.count {
            log("…and \(report.failureCount - report.failures.count) more failures")
        }
        if tally.wroteInPlace > 0 {
            log("\(tally.wroteInPlace) written over in place: the temporary file could not be used")
        }
        if tally.withoutAtomicReplace > 0 {
            log("\(tally.withoutAtomicReplace) replaced in two steps: the server has no posix-rename")
        }
        for (name, aside) in tally.leftBehind {
            log("The old version of \(LogText.quoted(name)) may still be on the server as \(LogText.quoted(aside))")
        }
        if tally.leftBehindCount > tally.leftBehind.count {
            log("…and \(tally.leftBehindCount - tally.leftBehind.count) more old versions")
        }
        if tally.grew > 0 {
            log("\(tally.grew) grew while copied, and were copied with the size they had at the start")
        }
        log((upload ? "Uploaded" : "Downloaded") + " \(report.done)"
            + (report.deleted > 0 ? "; \(report.deleted) deleted" : "")
            + (report.pendingDeletions > 0 ? "; \(report.pendingDeletions) not deleted" : "")
            + (report.unconfirmedDeletions > 0 ? "; \(report.unconfirmedDeletions) asked to delete, with no answer" : "")
            + (report.unconfirmedDates > 0 ? "; \(report.unconfirmedDates) dates sent, with no answer" : "")
            + (report.datesSet > 0 ? "; \(report.datesSet) dates set" : "")
            + (report.skipped > 0 ? "; \(report.skipped) skipped" : "")
            + (report.omitted > 0 ? "; \(report.omitted) omitted" : "")
            + (report.failureCount > 0 ? "; \(report.failureCount) failed" : "")
            + (end == .paused ? "; paused" : "")
            + (end == .stopped ? "; stopped" : "")
            + (end == .interrupted ? "; connection lost" : ""))
    }

    // Says what a plan is to do.
    private static func logText(_ plan: SyncPlan) -> String {
        plan.isOnlyDates
            ? "the dates of \(items(plan.dates.count))"
            : "\(items(plan.folders.count + plan.copies.count)) and delete \(items(plan.deletions.count)), as compared,"
    }

    private static func items(_ count: Int) -> String {
        count == 1 ? "1 item" : "\(count) items"
    }

    /// Returns a short technical text of a failure for the log, in English as the lines of `ssh`.
    static func logText(_ reason: FailureReason) -> String {
        switch reason {
        case .link: "a link inside a folder, not followed"
        case .special: "not a regular file or a folder"
        case .suspiciousName: "suspicious name"
        case .notAllowedOnMac: "a name this Mac does not take"
        case .tooDeep: "too deep"
        case .nameClash: "on this Mac it would have the name of another item of this copy"
        case .destinationIsLink: "a link at the destination, never followed or replaced"
        case .destinationIsFolder: "a folder at the destination"
        case .destinationIsFile: "a file at the destination"
        case .destinationExists: "something appeared at the destination"
        case .destinationChanged: "the file at the destination changed"
        case .partialReplaced: "something else took the name of its partial file"
        case .largerThanListed: "much larger than the server listed it"
        case .notRegularFile: "not a regular file"
        case .sourceShrank: "it shrank while it was copied"
        case .sourceChanged: "it changed while it was copied"
        case .changedSinceCompared: "it changed since the folders were compared"
        case .appearedInSource: "not deleted: the source has it, or did not say that it does not"
        case .notEmptied(let names): "not removed: it still has " + names.map(LogText.quoted).joined(separator: ", ")
        case .noTrash: "not deleted: its disk has no Trash"
        case .placeChanged: "the folder is no longer the one that was compared; nothing was done"
        case .dateNotSet: "the server said it had set the date, and did not"
        case .openForEditing: "it is open for editing in this app"
        case .noSpace: "no room on the disk"
        case .sizeMismatch: "the copy does not measure what the original did"
        case .leftHalfway: "cut while it was written over: it is halfway on the server"
        case .failedHalfway(let reason): "it failed while it was written over, so it is halfway on the server: " + logText(reason)
        case .replaceCut(let old, let new): replaceCutText(old: old, new: new)
        case .failed(let failure): PaneOperations.logText(failure)
        }
    }

    /// Says where both versions of a file may be after its replacement was cut.
    nonisolated static func replaceCutText(old: String, new: String) -> String {
        "cut while it was replaced, so it may be missing on the server: the old version may be there as "
            + "\(LogText.quoted(old)) and the new one as \(LogText.quoted(new))"
    }

    // MARK: Items

    private func state(of id: ID) -> State? {
        items.first { $0.id == id }?.state
    }

    private func set(_ id: ID, _ state: State) {
        update(id) { $0.state = state }
    }

    private func update(_ id: ID, _ change: (inout Item) -> Void) {
        if let index = items.firstIndex(where: { $0.id == id }) {
            change(&items[index])
        }
    }
}

// Holds a run for the deliveries of that same run, which are made before it.
@MainActor
private final class MadeRun {
    weak var run: TransferRun?
}
