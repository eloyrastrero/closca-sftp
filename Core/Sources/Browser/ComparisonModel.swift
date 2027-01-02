// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Darwin
import Foundation
import Observation

/// A comparison of the folder of this Mac and that of the server a window showed when it was asked for.
///
/// It works on a thread of its own and writes nothing on either side: what is marked is carried out by the queue of copies.
@MainActor
@Observable
public final class ComparisonModel {
    /// How far a comparison has gone.
    public struct Progress: Equatable, Sendable {
        public let files: Int
        public let folders: Int
        /// The folders found and not read yet.
        public let foldersPending: Int
    }

    /// Why there is no result.
    public enum Failure: Equatable, Sendable {
        /// One of the two folders could not be read whole.
        case unreadable(FolderDifference.Side, FolderDifference.Unread)
        case tooManyNames
        case tooManyDifferences
        case connectionLost
    }

    /// How far reading the contents has gone.
    public struct Reading: Equatable, Sendable {
        /// The files that have ended.
        public internal(set) var files = 0
        public let totalFiles: Int
        /// The bytes done with: those read, and those there was no need to read.
        public internal(set) var bytes: UInt64 = 0
        public let totalBytes: UInt64
    }

    /// What was found of the files whose contents were read.
    public struct ContentOutcome: Equatable, Sendable {
        public internal(set) var identical = 0
        /// Those with the same text and other line endings.
        public internal(set) var sameText = 0
        public internal(set) var different = 0
        /// Those that are not what the comparison saw any more; nothing is said of them, and they stay as they were.
        public internal(set) var changed = 0
        /// Those that could not be read, which stay as they were too.
        public internal(set) var failed = 0
        /// Why the first one that failed did.
        public internal(set) var failure: TransferQueue.FailureReason?
    }

    /// How reading the contents ended.
    public enum ContentEnd: Equatable, Sendable {
        case read(ContentOutcome)
        /// The connection was lost first: the result is the one there was.
        case connectionLost
        /// The folders had to be compared again before, and could not be: the result is the one there was.
        case failed(Failure)
    }

    /// What was carried out with nothing failing.
    public enum Accomplishment: Equatable, Sendable {
        /// What was marked, for this direction.
        case synchronized([SyncAction], SyncDirection)
    }

    public enum State: Sendable {
        /// Nothing has been compared, or it was cancelled.
        case idle
        case running(Progress)
        case done(FolderComparison)
        /// The contents of some files are being read; the rows are still those of the result there was.
        case checking(Reading)
        case failed(Failure)
    }

    /// The most seconds between two notices of how far it has gone.
    nonisolated static let progressInterval: TimeInterval = 0.1

    public private(set) var state: State = .idle
    public let local: FilePath
    public let remote: FilePath

    /// Which side is made like the other; changing it changes the rows and compares nothing.
    ///
    /// The marks go back to those the direction starts with, whatever they were: what is new for one is what would be
    /// deleted for the other. It does not change while some are being carried out.
    public var direction: SyncDirection {
        get { chosenDirection }
        set {
            guard carrying == nil, newValue != chosenDirection else {
                return
            }
            chosenDirection = newValue
            remember(nil)
            accomplished = nil
            marks = result?.marks[newValue]
            revision += 1
        }
    }

    /// What is marked to be carried out in the direction chosen; `nil` without a result.
    public private(set) var marks: SyncMarks?

    /// Grows each time the marks change, for whoever draws them.
    public private(set) var revision = 0

    /// Grows each time there is another result, or none: a row of one says nothing of the next.
    public private(set) var resultID = 0

    /// The item of the queue that carries out what was marked, until the folders are compared again.
    public private(set) var carrying: TransferQueue.ID?

    /// What was carried out just now, with nothing failing; `nil` once something else is done.
    public private(set) var accomplished: Accomplishment?

    /// The names left out; changing it does not compare by itself.
    public var exclusions: ExclusionList

    /// How the last reading of contents of this result ended; `nil` if there was none, or it was cancelled.
    public private(set) var contentEnd: ContentEnd?

    /// Whether the folders compared are not those of the comparison before, which this one was made by itself to follow: no mark was kept.
    public private(set) var hasMoved = false

    /// Whether the folder of the server is reached through a link it does not resolve: nothing is carried out in it.
    public var isBehindLink: Bool {
        result?.place.hasLink ?? false
    }

    /// Tells whether the queue is copying, which may change what the comparison says.
    public var hasCopiesUnderway: Bool {
        transfers.hasCopyUnderway
    }

    // What there was before a comparison that is made by itself.
    private struct Before: Sendable {
        let marks: SyncMarks
        let place: SyncPlace
        var reason: Reason

        /// Why the folders are compared again, which says what the marks that there were are worth.
        enum Reason {
            /// What was marked has been carried out.
            case carriedOut
            /// The person asked to.
            case asked
            /// To read the contents.
            case inPassing
        }

        /// The marks of a later result.
        func marks(of comparison: FolderComparison) -> SyncMarks {
            switch reason {
            case .carriedOut: SyncMarks(comparison, afterCarryingOut: marks)
            case .asked: SyncMarks(comparison, comparingAgain: marks)
            case .inPassing: SyncMarks(comparison, keeping: marks)
            }
        }
    }

    // What is worked out of a comparison, off the main thread.
    private struct Result: Sendable {
        let comparison: FolderComparison
        let place: SyncPlace
        let rows: ComparisonRows
        /// The marks each direction starts with.
        let marks: [SyncDirection: SyncMarks]
        /// Those that follow from what there was before, in the same two folders.
        let kept: SyncMarks?
        /// Whether what there was before was of other folders.
        let hasMoved: Bool

        init(_ comparison: FolderComparison, at place: SyncPlace, after before: Before? = nil) {
            hasMoved = before.map { $0.place != place } ?? false
            var comparison = comparison
            // Once known it stays so for the same two folders: until the contents are read again, all would seem newer once more.
            if let before, !hasMoved, before.marks.comparison.datesSayNothing {
                comparison.datesSayNothing = true
            }
            self.comparison = comparison
            self.place = place
            kept = hasMoved ? nil : before?.marks(of: comparison)
            rows = ComparisonRows(comparison)
            marks = Dictionary(uniqueKeysWithValues: SyncDirection.allCases.map { ($0, SyncMarks(comparison, $0)) })
        }
    }

    private let transfers: TransferQueue
    private let readingByItself: ReadingLimit
    private var chosenDirection: SyncDirection
    private var result: Result?
    @ObservationIgnored private let server: TransferQueue.Server
    @ObservationIgnored private var session: SFTPSession?
    @ObservationIgnored private let source: any DirectorySource & Sendable
    @ObservationIgnored let worker = Worker(name: "comparison")
    // The files known to be the same, which stay so while nothing of them changes.
    private let contents: ContentRecord
    // Whether they are taken for so: not once the person asks to compare again, until they are read.
    @ObservationIgnored private var trustsKnown = true
    @ObservationIgnored private var hasCompared = false
    // The comparison under way: what stops it also tells it from the ones before.
    @ObservationIgnored private var running: StopFlag?
    // Whether the contents are being read, or the folders compared again to read them: the result there was is still there to go back to.
    @ObservationIgnored private var isChecking = false
    // Whether those with the same size and date are to be read too.
    @ObservationIgnored private var readsSame = false
    // The marks there were before the last comparison, for the one after it when it leaves no result.
    @ObservationIgnored private var remembered: Before?
    // The key of the server the session is of.
    @ObservationIgnored private var hostKey: TransferQueue.HostKey

    /// How much of the server a comparison reads by itself to know what the sizes and the dates do not say; for more it is asked.
    public struct ReadingLimit: Sendable {
        /// The most files: each takes a few round trips to the server, however small it is.
        let files: Int
        let bytes: UInt64

        /// Nothing: it only reads when it is asked to.
        static let nothing = ReadingLimit(files: 0, bytes: 0)
        /// What takes some seconds on a usual line.
        public static let usual = ReadingLimit(files: 2_000, bytes: 100 * 1_024 * 1_024)

        func allows(_ total: ContentSelection.Total) -> Bool {
            files > 0 && total.reads <= files && total.bytes <= bytes
        }
    }

    /// Creates a comparison that has not started, which reads the contents by itself up to a limit.
    init(
        local: FilePath, remote: FilePath, direction: SyncDirection, excluding exclusions: ExclusionList,
        session: SFTPSession, server: TransferQueue.Server, hostKey: TransferQueue.HostKey, source: any DirectorySource & Sendable,
        transfers: TransferQueue, readingByItself: ReadingLimit = .nothing, contents: ContentRecord = ContentRecord(store: nil)
    ) {
        self.contents = contents
        self.readingByItself = readingByItself
        self.hostKey = hostKey
        self.local = local
        self.remote = remote
        chosenDirection = direction
        self.exclusions = exclusions
        self.session = session
        self.server = server
        self.source = source
        self.transfers = transfers
    }

    /// Compares the two folders, from the beginning if there was a result; one under way is cancelled.
    ///
    /// What is still the same stays as it was marked or not, and the rest has the marks the direction starts with. From the
    /// second time on, nothing is taken for the same without reading it again. It does nothing while what was marked is being
    /// carried out, or is paused halfway.
    public func compare() {
        guard !isCarryingOut else {
            return
        }
        trustsKnown = trustsKnown && !hasCompared
        hasCompared = true
        compareAsAsked()
    }

    /// Compares again without the names of a list, which takes the place of the one there was; what was found identical stays so.
    public func compare(leavingOut exclusions: ExclusionList) {
        guard !isCarryingOut else {
            return
        }
        self.exclusions = exclusions
        compareAsAsked()
    }

    private func compareAsAsked() {
        if let result, let marks {
            // A copy that failed halfway has done some of what was marked: what it would delete is marked again by the person.
            remembered = Before(marks: marks, place: result.place, reason: carrying == nil ? .asked : .carriedOut)
        } else if remembered?.reason == .inPassing {
            remembered?.reason = .asked
        }
        compare(after: remembered)
    }

    // Keeps marks for the next comparison, and lets go of those there were.
    private func remember(_ before: Before?) {
        let old = remembered
        remembered = before
        if old != nil {
            Self.letGo(old)
        }
    }

    private func compare(after before: Before?) {
        remember(before)
        running?.stop()
        running = nil
        isChecking = false
        carrying = nil
        contentEnd = nil
        accomplished = nil
        hasMoved = false
        guard session != nil else {
            show(.failed(.connectionLost), nil)
            return
        }
        show(.idle, nil)
        walk(listingSame: false, after: before)
    }

    // Compares the folders; with a result to go back to if the contents are to be read after.
    private func walk(listingSame listsSame: Bool, after before: Before?) {
        guard let session else {
            return
        }
        let stop = StopFlag()
        running = stop
        state = .running(Progress(files: 0, folders: 0, foldersPending: 1))
        let source = source
        let (local, remote, server, hostKey, exclusions) = (local, remote, server, hostKey, exclusions)
        let known = trustsKnown ? contents : nil
        let revision = revision
        Task {
            let result = try? await worker.run { () -> Swift.Result<Result, ComparisonWalk.Stop> in
                var pace = ProgressPace(interval: Self.progressInterval)
                do {
                    let place = try Self.place(server, hostKey, remote, local, session, stop)
                    let walk = ComparisonWalk(
                        local: local, remote: place.resolved, excluding: exclusions, foldsCase: Self.foldsCase(local), listsSame: listsSame
                    )
                    let comparison = try walk.run(session: session, on: source, stop: stop) { progress in
                        guard pace.lets(at: .now()) else {
                            return
                        }
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated {
                                self.tell(.running(Progress(
                                    files: progress.files, folders: progress.folders, foldersPending: progress.foldersPending
                                )), from: stop)
                            }
                        }
                    }
                    return .success(Result(known?.takenOut(of: comparison, at: place) ?? comparison, at: place, after: before))
                } catch {
                    return .failure(error as? ComparisonWalk.Stop ?? .connectionLost)
                }
            }
            end(result ?? .failure(.canceled), of: stop, since: revision)
        }
    }

    // Asks where the two folders are, before anything is read of them.
    private nonisolated static func place(
        _ server: TransferQueue.Server, _ hostKey: TransferQueue.HostKey, _ remote: FilePath, _ local: FilePath, _ session: SFTPSession,
        _ stop: StopFlag
    ) throws -> SyncPlace {
        do {
            return try SyncPlace(server: server, hostKey: hostKey, remote: remote, local: local, session: session, giveUp: { stop.isStopped })
        } catch SFTPError.gaveUp {
            throw ComparisonWalk.Stop.canceled
        } catch SFTPError.status(let code, let message) {
            throw ComparisonWalk.Stop.unreadableRoot(.remote, .failed(OperationFailure(SFTPError.refusal(code, message))))
        } catch let error as SFTPError {
            guard case .invalidPath = error else {
                throw ComparisonWalk.Stop.connectionLost
            }
            throw ComparisonWalk.Stop.unreadableRoot(.remote, .failed(OperationFailure(error)))
        }
    }

    /// How many files reading the contents would look at: those with another date or size and, if asked for, those with the same ones.
    public func filesToCheck(includingSame: Bool) -> Int {
        guard let result else {
            return 0
        }
        return result.rows.listed.files + (includingSame ? result.comparison.sameFiles : 0)
    }

    /// How many bytes reading the contents would read of the server, or `nil` when the folders have to be compared again to know it.
    public func bytesToCheck(includingSame: Bool) -> UInt64? {
        guard let result, includingSame else {
            return result?.rows.listed.bytes ?? 0
        }
        return result.comparison.listsSame ? result.rows.listed.bytes.addingClamped(result.rows.same.bytes) : nil
    }

    /// Reads the files with another date or size and, if asked for, those with the same ones, and changes the result by what
    /// they hold: what stays in it keeps its mark, unless its dates turn out to say nothing, and what comes in has none.
    ///
    /// To read the second ones too the folders are compared again before, and nothing is taken for known; so they are if the
    /// result is of a server with another key. It does nothing without a result, or with nothing to read. Cancelled at any moment, or with the connection lost, the last result stays as it was, with its marks.
    public func checkContents(includingSame: Bool = false) {
        guard case .done = state, carrying == nil else {
            return
        }
        hasMoved = false
        accomplished = nil
        trustsKnown = trustsKnown && !includingSame
        read(includingSame: includingSame, comparingFirst: includingSame)
    }

    private func read(includingSame: Bool, comparingFirst: Bool = false) {
        guard case .done(let comparison) = state, filesToCheck(includingSame: includingSame) > 0 else {
            return
        }
        contentEnd = nil
        guard let session, let place = result?.place, let marks else {
            contentEnd = .connectionLost
            return
        }
        isChecking = true
        readsSame = includingSame
        let before = Before(marks: marks, place: place, reason: .inPassing)
        guard !comparingFirst, place.hostKey == hostKey else {
            walk(listingSame: includingSame, after: before)
            return
        }
        let stop = StopFlag()
        running = stop
        let start = Reading(totalFiles: filesToCheck(includingSame: includingSame), totalBytes: bytesToCheck(includingSame: includingSame) ?? 0)
        state = .checking(start)
        let revision = revision
        let contents = contents
        Task {
            let result = try? await worker.run { () -> (Result, ContentOutcome)? in
                let selection = ContentSelection(comparison, includingSame: includingSame)
                var pace = ProgressPace(interval: Self.progressInterval)
                var reading = start
                // Told to stop, whoever did it has said what there is already: what is left is the connection.
                guard let (findings, outcome) = try? selection.read(at: place, session: session, stop: stop, progress: { files, bytes in
                    reading.files += files
                    reading.bytes = reading.bytes.addingClamped(bytes)
                    guard pace.lets(at: .now()) else {
                        return
                    }
                    let reading = reading
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { self.tell(.checking(reading), from: stop) }
                    }
                }) else {
                    return nil
                }
                let found = selection.applying(findings)
                contents.keep(findings, of: selection, at: place)
                return (Result(found, at: place, after: before), outcome)
            }
            endChecking(result ?? nil, of: stop, since: revision)
        }
    }

    /// Stops what is under way: a comparison leaves no result, and reading the contents the one there was.
    public func cancel() {
        guard let running else {
            return
        }
        running.stop()
        self.running = nil
        guard !goBack() else {
            return
        }
        show(.idle, nil)
    }

    // Shows again the result there was before the contents began to be read; tells whether they were being read.
    private func goBack() -> Bool {
        guard isChecking, let result else {
            return false
        }
        isChecking = false
        state = .done(result.comparison)
        return true
    }

    // MARK: Marks

    /// Marks rows of the result or takes their marks away; for a folder, everything inside it that can be marked.
    public func mark(_ ids: [Int], _ on: Bool) {
        change { marks in ids.forEach { marks.set($0, on) } }
    }

    /// Marks what can be marked of some rows or, if all of it is marked already, takes its marks away.
    public func toggle(_ ids: [Int]) {
        change { $0.toggle(ids) }
    }

    /// Marks everything a filter lets through that can be marked, or takes its marks away.
    public func markAll(_ filter: ComparisonFilter, _ on: Bool) {
        change { $0.set(filter, on) }
    }

    /// Marks everything a filter lets through, but never in passing what would be deleted, or takes its marks away.
    public func toggleAll(_ filter: ComparisonFilter) {
        change { $0.toggle(filter) }
    }

    // Only a result on screen takes marks: not one being read again, nor one whose marks are being carried out.
    private func change(_ change: (inout SyncMarks) -> Void) {
        guard case .done = state, carrying == nil, marks != nil else {
            return
        }
        change(&marks!)
        revision += 1
    }

    // MARK: Carrying out what is marked

    /// The item of the queue that carries out what was marked, as it stands now; `nil` once it was taken out of the queue.
    public var carried: TransferQueue.Item? {
        guard let carrying else {
            return nil
        }
        return transfers.items.first { $0.id == carrying }
    }

    /// Whether what was marked is being carried out, waits for its turn or is paused.
    public var isCarryingOut: Bool {
        switch carried?.state {
        case .waiting, .preparing, .copying, .deleting, .deciding, .askingOversized, .pausing, .paused:
            true
        case .interrupted, .finished, .stopped, nil:
            false
        }
    }

    /// Adds to the queue what is marked, if it still is what was marked when the person was asked, and returns its item.
    ///
    /// Only once for each result. When it finishes with no failure the folders are compared again; if anything failed, or
    /// it was stopped or interrupted, they are not, so that what happened can be seen. `nil` without a result, with
    /// nothing marked, or without a connection to the server the folders were compared on.
    @discardableResult
    public func synchronize(_ asked: SyncMarks) -> TransferQueue.ID? {
        guard case .done = state, carrying == nil, let marks, marks == asked, let result else {
            return nil
        }
        return carryOut(SyncPlan(marks, at: result.place)) { _ in .synchronized(marks.totals.actions, marks.direction) }
    }

    // `saying` tells what was done, once it finishes with nothing failing.
    private func carryOut(_ plan: SyncPlan, saying: @escaping (TransferQueue.Report) -> Accomplishment) -> TransferQueue.ID? {
        carrying = transfers.synchronize(plan) { [weak self] id, report in
            guard let self, carrying == id, report.failureCount == 0 else {
                return
            }
            // Nothing was marked, nor compared, since it began.
            compare(after: result.flatMap { result in marks.map { Before(marks: $0, place: result.place, reason: .carriedOut) } })
            accomplished = saying(report)
        }
        if carrying != nil {
            accomplished = nil
        }
        return carrying
    }

    // MARK: The connection

    /// Takes the session of a connection made again, if it is to the same server.
    func connected(_ session: SFTPSession, server: TransferQueue.Server, hostKey: TransferQueue.HostKey) {
        self.hostKey = hostKey
        self.session = server == self.server ? session : nil
    }

    /// Lets go of the session of a connection that ended: a comparison under way fails, and a result stays.
    public func connectionEnded() {
        session = nil
        guard let running else {
            return
        }
        running.stop()
        self.running = nil
        guard !goBack() else {
            contentEnd = .connectionLost
            return
        }
        show(.failed(.connectionLost), nil)
    }

    /// Stops what is under way and ends the thread, without waiting for it: a disk that does not answer would hold it.
    ///
    /// What the queue carries out goes on, and nothing more can be marked or carried out.
    public func close() {
        cancel()
        carrying = nil
        marks = nil
        session = nil
        worker.shutDown()
    }

    /// The rows a filter lets through in the direction chosen, by path; none without a result.
    public func rows(_ filter: ComparisonFilter) -> [ComparisonRow] {
        result?.rows.rows(filter, direction) ?? []
    }

    /// How many files, empty folders and things not compared a filter lets through in the direction chosen.
    public func count(_ filter: ComparisonFilter) -> Int {
        result?.rows.count(filter, direction) ?? 0
    }

    private func tell(_ progress: State, from stop: StopFlag) {
        // One that comes after the end, or from what was left behind, says nothing.
        guard running === stop else {
            return
        }
        state = progress
    }

    private func endChecking(_ found: (Result, ContentOutcome)?, of stop: StopFlag, since revision: Int) {
        guard running === stop else {
            Self.letGo(found)
            return
        }
        running = nil
        guard let (result, outcome) = found else {
            _ = goBack()
            contentEnd = .connectionLost
            return
        }
        isChecking = false
        trustsKnown = true
        contentEnd = .read(outcome)
        show(.done(result.comparison), result, since: revision)
    }

    private func end(_ found: Swift.Result<Result, ComparisonWalk.Stop>, of stop: StopFlag, since revision: Int) {
        guard running === stop else {
            Self.letGo(found)
            return
        }
        running = nil
        switch found {
        case .success(let result):
            let isChecking = isChecking
            self.isChecking = false
            hasMoved = result.hasMoved
            show(.done(result.comparison), result, since: revision)
            if isChecking {
                read(includingSame: readsSame)
            } else if readingByItself.allows(result.rows.listed) {
                read(includingSame: false)
            }
        case .failure(let failure):
            let why = Self.failure(failure)
            guard !goBack() else {
                contentEnd = why.map { $0 == .connectionLost ? .connectionLost : .failed($0) }
                return
            }
            show(why.map(State.failed) ?? .idle, nil)
        }
    }

    // Says why a comparison ended without a result, or `nil` if it was told to.
    private static func failure(_ stop: ComparisonWalk.Stop) -> Failure? {
        switch stop {
        case .canceled: nil
        case .connectionLost: .connectionLost
        case .tooManyNames: .tooManyNames
        case .tooManyDifferences: .tooManyDifferences
        case .unreadableRoot(let side, let problem): .unreadable(side, problem)
        }
    }

    /// Shows a result made elsewhere, for the tests.
    func show(_ comparison: FolderComparison) async {
        let place = SyncPlace(server: server, hostKey: hostKey, remote: remote, resolved: remote, local: local, identity: nil)
        guard let result = try? await worker.run({ Result(comparison, at: place) }) else {
            return
        }
        show(.done(comparison), result)
    }

    // Shows a state with its result, or with none. Its marks are those kept from before, if they have not changed since
    // this revision, as they do with the direction; or else those its direction starts with.
    private func show(_ state: State, _ result: Result?, since revision: Int? = nil) {
        let old = (self.state, self.result, marks)
        self.state = state
        self.result = result
        marks = (revision == self.revision ? result?.kept : nil) ?? result?.marks[chosenDirection]
        resultID += 1
        self.revision += 1
        if old.1 != nil {
            Self.letGo(old)
        }
    }

    // Lets go of a result away from the main thread: freeing a large one takes a while too.
    private static func letGo(_ result: some Sendable) {
        DispatchQueue.global(qos: .utility).async { withExtendedLifetime(result) {} }
    }

    // Tells whether the disk of a folder takes names that differ in capitals for the same one; one that does not say is taken for one that does.
    nonisolated static func foldsCase(_ folder: FilePath) -> Bool {
        (folder.bytes + [0]).withUnsafeBufferPointer { buffer in
            buffer.withMemoryRebound(to: CChar.self) { pathconf($0.baseAddress!, _PC_CASE_SENSITIVE) } != 1
        }
    }
}

/// Lets something through only so often.
struct ProgressPace {
    let interval: TimeInterval
    private var last: DispatchTime?

    init(interval: TimeInterval) {
        self.interval = interval
    }

    /// Tells whether enough time has passed since the last one let through, the first one always.
    mutating func lets(at now: DispatchTime) -> Bool {
        if let last, now < last + interval {
            return false
        }
        last = now
        return true
    }
}
