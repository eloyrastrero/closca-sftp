// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Darwin
import Foundation
import Observation

/// A comparison of the folder of this Mac and that of the server a window showed when it was asked for.
///
/// It works on a thread of its own and writes nothing on either side.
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
    public var direction: SyncDirection

    /// The names left out; changing it does not compare by itself.
    public var exclusions: ExclusionList

    /// Whether the files with the same size and date are to be read too.
    ///
    /// The comparison only lists them if this was set when it was asked for: changing it does not compare by itself.
    public var includesSame = false

    /// How the last reading of contents of this result ended; `nil` if there was none, or it was cancelled.
    public private(set) var contentEnd: ContentEnd?

    /// Tells whether the queue is copying, which may change what the comparison says.
    public var hasCopiesUnderway: Bool {
        transfers.hasCopyUnderway
    }

    private let transfers: TransferQueue
    private var rows: ComparisonRows?
    @ObservationIgnored private let server: TransferQueue.Server
    @ObservationIgnored private var session: SFTPSession?
    @ObservationIgnored private let source: any DirectorySource & Sendable
    @ObservationIgnored let worker = Worker(name: "comparison")
    // The comparison under way: what stops it also tells it from the ones before.
    @ObservationIgnored private var running: StopFlag?
    // The result there was when the contents began to be read, to go back to.
    @ObservationIgnored private var checked: FolderComparison?

    /// Creates a comparison that has not started.
    init(
        local: FilePath, remote: FilePath, direction: SyncDirection, excluding exclusions: ExclusionList,
        session: SFTPSession, server: TransferQueue.Server, source: any DirectorySource & Sendable, transfers: TransferQueue
    ) {
        self.local = local
        self.remote = remote
        self.direction = direction
        self.exclusions = exclusions
        self.session = session
        self.server = server
        self.source = source
        self.transfers = transfers
    }

    /// Compares the two folders, from the beginning if there was a result; one under way is cancelled.
    public func compare() {
        running?.stop()
        checked = nil
        contentEnd = nil
        guard let session else {
            running = nil
            show(.failed(.connectionLost), rows: nil)
            return
        }
        let stop = StopFlag()
        running = stop
        show(.running(Progress(files: 0, folders: 0, foldersPending: 1)), rows: nil)
        let source = source
        let (local, remote, exclusions, listsSame) = (local, remote, exclusions, includesSame)
        Task {
            let result = try? await worker.run { () -> Result<(FolderComparison, ComparisonRows), ComparisonWalk.Stop> in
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
                    return .success((comparison, ComparisonRows(comparison)))
                } catch {
                    return .failure(error as? ComparisonWalk.Stop ?? .connectionLost)
                }
            }
            end(result ?? .failure(.canceled), of: stop)
        }
    }

    /// How many files reading the contents would read.
    public var filesToCheck: Int {
        (rows?.dates.files ?? 0) + (includesSame ? rows?.same.files ?? 0 : 0)
    }

    /// How many bytes reading the contents would read of the server.
    public var bytesToCheck: UInt64 {
        (rows?.dates.bytes ?? 0).addingClamped(includesSame ? rows?.same.bytes ?? 0 : 0)
    }

    /// Reads the files that differ only in the date, and with `includesSame` those with the same size and date, and changes the result by what they hold.
    ///
    /// It does nothing without a result, or with nothing to read. Cancelled, or with the connection lost, the result stays as it was.
    public func checkContents() {
        guard case .done(let comparison) = state, filesToCheck > 0 else {
            return
        }
        contentEnd = nil
        guard let session else {
            contentEnd = .connectionLost
            return
        }
        let stop = StopFlag()
        running = stop
        checked = comparison
        let start = Reading(totalFiles: filesToCheck, totalBytes: bytesToCheck)
        state = .checking(start)
        let (local, remote, includesSame) = (local, remote, includesSame)
        Task {
            let result = try? await worker.run { () -> (FolderComparison, ComparisonRows, ContentOutcome)? in
                let selection = ContentSelection(comparison, includingSame: includesSame)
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
                let found = selection.applying(findings)
                return (found, ComparisonRows(found), outcome)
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
        show(.idle, rows: nil)
    }

    // Shows again the result there was before the contents began to be read; tells whether they were being read.
    private func goBack() -> Bool {
        guard let checked else {
            return false
        }
        self.checked = nil
        state = .done(checked)
        return true
    }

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
        show(.failed(.connectionLost), rows: nil)
    }

    /// Stops what is under way and ends the thread, without waiting for it: a disk that does not answer would hold it.
    public func close() {
        cancel()
        session = nil
        worker.shutDown()
    }

    /// The rows a filter lets through in the direction chosen, by path; none without a result.
    public func rows(_ filter: ComparisonFilter) -> [ComparisonRow] {
        rows?.rows(filter, direction) ?? []
    }

    /// How many files, empty folders and things not compared a filter lets through in the direction chosen.
    public func count(_ filter: ComparisonFilter) -> Int {
        rows?.count(filter, direction) ?? 0
    }

    private func tell(_ progress: State, from stop: StopFlag) {
        // One that comes after the end, or from what was left behind, says nothing.
        guard running === stop else {
            return
        }
        state = progress
    }

    private func endChecking(_ result: (FolderComparison, ComparisonRows, ContentOutcome)?, of stop: StopFlag) {
        guard running === stop else {
            Self.letGo(result)
            return
        }
        running = nil
        guard let (comparison, rows, outcome) = result else {
            _ = goBack()
            contentEnd = .connectionLost
            return
        }
        checked = nil
        contentEnd = .read(outcome)
        show(.done(comparison), rows: rows)
    }

    private func end(_ result: Result<(FolderComparison, ComparisonRows), ComparisonWalk.Stop>, of stop: StopFlag) {
        guard running === stop else {
            Self.letGo(result)
            return
        }
        running = nil
        switch result {
        case .success((let comparison, let rows)):
            show(.done(comparison), rows: rows)
        case .failure(let failure):
            switch failure {
            case .canceled: show(.idle, rows: nil)
            case .connectionLost: show(.failed(.connectionLost), rows: nil)
            case .tooManyNames: show(.failed(.tooManyNames), rows: nil)
            case .tooManyDifferences: show(.failed(.tooManyDifferences), rows: nil)
            case .unreadableRoot(let side, let problem): show(.failed(.unreadable(side, problem)), rows: nil)
            }
        }
    }

    private func show(_ state: State, rows: ComparisonRows?) {
        let old = (self.state, self.rows)
        self.state = state
        self.rows = rows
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
