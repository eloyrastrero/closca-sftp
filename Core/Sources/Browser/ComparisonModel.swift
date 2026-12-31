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

    /// The names left out; changing it does not compare by itself.
    public var exclusions: ExclusionList

    /// How the last reading of contents of this result ended; `nil` if there was none, or it was cancelled.
    public private(set) var contentEnd: ContentEnd?

    /// Tells whether the queue is copying, which may change what the comparison says.
    public var hasCopiesUnderway: Bool {
        transfers.hasCopyUnderway
    }

    // What is worked out of a comparison, off the main thread.
    private struct Result: Sendable {
        let comparison: FolderComparison
        let rows: ComparisonRows
        /// The marks each direction starts with.
        let marks: [SyncDirection: SyncMarks]

        init(_ comparison: FolderComparison) {
            self.comparison = comparison
            rows = ComparisonRows(comparison)
            marks = Dictionary(uniqueKeysWithValues: SyncDirection.allCases.map { ($0, SyncMarks(comparison, $0)) })
        }
    }

    private let transfers: TransferQueue
    private var chosenDirection: SyncDirection
    private var result: Result?
    @ObservationIgnored private let server: TransferQueue.Server
    @ObservationIgnored private var session: SFTPSession?
    @ObservationIgnored private let source: any DirectorySource & Sendable
    @ObservationIgnored let worker = Worker(name: "comparison")
    // The comparison under way: what stops it also tells it from the ones before.
    @ObservationIgnored private var running: StopFlag?
    // Whether the contents are being read, or the folders compared again to read them: the result there was is still there to go back to.
    @ObservationIgnored private var isChecking = false

    /// Creates a comparison that has not started.
    init(
        local: FilePath, remote: FilePath, direction: SyncDirection, excluding exclusions: ExclusionList,
        session: SFTPSession, server: TransferQueue.Server, source: any DirectorySource & Sendable, transfers: TransferQueue
    ) {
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
    /// It does nothing while what was marked is being carried out, or is paused halfway.
    public func compare() {
        guard !isCarryingOut else {
            return
        }
        running?.stop()
        running = nil
        isChecking = false
        carrying = nil
        contentEnd = nil
        guard session != nil else {
            show(.failed(.connectionLost), nil)
            return
        }
        show(.idle, nil)
        walk(listingSame: false)
    }

    // Compares the folders; with a result to go back to if the contents are to be read after.
    private func walk(listingSame listsSame: Bool) {
        guard let session else {
            return
        }
        let stop = StopFlag()
        running = stop
        state = .running(Progress(files: 0, folders: 0, foldersPending: 1))
        let source = source
        let (local, remote, exclusions) = (local, remote, exclusions)
        Task {
            let result = try? await worker.run { () -> Swift.Result<Result, ComparisonWalk.Stop> in
                let walk = ComparisonWalk(
                    local: local, remote: remote, excluding: exclusions, foldsCase: Self.foldsCase(local), listsSame: listsSame
                )
                var pace = ProgressPace(interval: Self.progressInterval)
                do {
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
                    return .success(Result(comparison))
                } catch {
                    return .failure(error as? ComparisonWalk.Stop ?? .connectionLost)
                }
            }
            end(result ?? .failure(.canceled), of: stop)
        }
    }

    /// How many files reading the contents would read: those that differ only in the date and, if asked for, those with the same size and date.
    public func filesToCheck(includingSame: Bool) -> Int {
        guard let result else {
            return 0
        }
        return result.rows.dates.files + (includingSame ? result.comparison.sameFiles : 0)
    }

    /// How many bytes reading the contents would read of the server, or `nil` when the folders have to be compared again to know it.
    public func bytesToCheck(includingSame: Bool) -> UInt64? {
        guard let result, includingSame else {
            return result?.rows.dates.bytes ?? 0
        }
        return result.comparison.listsSame ? result.rows.dates.bytes.addingClamped(result.rows.same.bytes) : nil
    }

    /// Reads the files that differ only in the date and, if asked for, those with the same size and date, and changes the
    /// result, and the marks with it, by what they hold.
    ///
    /// A result that does not list the second ones is made again before. It does nothing without a result, or with nothing
    /// to read. Cancelled at any moment, or with the connection lost, the last result stays as it was, with its marks.
    public func checkContents(includingSame: Bool = false) {
        guard case .done(let comparison) = state, carrying == nil, filesToCheck(includingSame: includingSame) > 0 else {
            return
        }
        contentEnd = nil
        guard let session else {
            contentEnd = .connectionLost
            return
        }
        isChecking = true
        guard !includingSame || comparison.listsSame else {
            walk(listingSame: true)
            return
        }
        let stop = StopFlag()
        running = stop
        let start = Reading(totalFiles: filesToCheck(includingSame: includingSame), totalBytes: bytesToCheck(includingSame: includingSame) ?? 0)
        state = .checking(start)
        let (local, remote) = (local, remote)
        Task {
            let result = try? await worker.run { () -> (Result, ContentOutcome)? in
                let selection = ContentSelection(comparison, includingSame: includingSame)
                var pace = ProgressPace(interval: Self.progressInterval)
                var reading = start
                // Told to stop, whoever did it has said what there is already: what is left is the connection.
                guard let (findings, outcome) = try? selection.read(local: local, remote: remote, session: session, stop: stop, progress: { files, bytes in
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
                return (Result(selection.applying(findings)), outcome)
            }
            endChecking(result ?? nil, of: stop)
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
        guard case .done = state, carrying == nil, let marks, marks == asked else {
            return nil
        }
        return carryOut(SyncPlan(marks))
    }

    /// Adds to the queue giving the files whose contents were found the same the date they have on the side copied from.
    ///
    /// It ends as `synchronize(_:)` does, and returns `nil` for the same reasons.
    @discardableResult
    public func matchDates() -> TransferQueue.ID? {
        guard case .done(let comparison) = state, carrying == nil else {
            return nil
        }
        return carryOut(SyncPlan(settingDatesOf: comparison.identical, in: comparison, direction))
    }

    private func carryOut(_ plan: SyncPlan) -> TransferQueue.ID? {
        let (from, to) = plan.direction == .upload ? (local, remote) : (remote, local)
        carrying = transfers.synchronize(plan, from: from, to: to, on: server) { [weak self] id, report in
            guard let self, carrying == id, report.failureCount == 0 else {
                return
            }
            compare()
        }
        return carrying
    }

    // MARK: The connection

    /// Takes the session of a connection made again, if it is to the same server.
    func connected(_ session: SFTPSession, server: TransferQueue.Server) {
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

    private func endChecking(_ found: (Result, ContentOutcome)?, of stop: StopFlag) {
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
        contentEnd = .read(outcome)
        show(.done(result.comparison), result)
    }

    private func end(_ found: Swift.Result<Result, ComparisonWalk.Stop>, of stop: StopFlag) {
        guard running === stop else {
            Self.letGo(found)
            return
        }
        running = nil
        switch found {
        case .success(let result):
            let isChecking = isChecking
            self.isChecking = false
            show(.done(result.comparison), result)
            if isChecking {
                checkContents(includingSame: true)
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
        guard let result = try? await worker.run({ Result(comparison) }) else {
            return
        }
        show(.done(comparison), result)
    }

    // Shows a state with its result, whose marks are those its direction starts with, or with none.
    private func show(_ state: State, _ result: Result?) {
        let old = (self.state, self.result, marks)
        self.state = state
        self.result = result
        marks = result?.marks[chosenDirection]
        resultID += 1
        revision += 1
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
