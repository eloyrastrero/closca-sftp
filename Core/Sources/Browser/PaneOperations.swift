// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation
import Observation

/// What changes the files of one pane: renaming, making a directory, deleting, moving to the Trash and setting permissions.
///
/// Every call of the source runs on the worker of the pane, in jobs of a tenth of a second at most,
/// so the pane can navigate meanwhile. One operation at a time: another one asked for meanwhile
/// does nothing. The rows of the pane change by name once the source has done its part, and only
/// if the pane still shows the directory the operation began in.
@MainActor @Observable
public final class PaneOperations {
    /// What an operation does.
    public enum Kind: Equatable, Sendable {
        case rename, makeDirectory, makeFile, delete, trash, permissions
    }

    /// What the operations of the pane are doing now.
    public enum Activity: Equatable, Sendable {
        case idle
        /// Doing this, with this many done so far, and on this chosen row, as it is shown.
        case running(Kind, done: Int, current: String?)
    }

    /// A path that an operation could not change, and why.
    public struct FailedItem: Equatable, Sendable {
        /// The path as it is shown.
        public let name: String
        public let reason: OperationFailure
    }

    /// How an operation on several rows ended, when something is worth telling.
    public struct Report: Equatable, Sendable {
        public let kind: Kind
        public let done: Int
        /// The first failures, `failuresKept` at most.
        public let failures: [FailedItem]
        public let failureCount: Int
        public let stopped: Bool
        public let lostConnection: Bool
    }

    /// Where an operation acts: the directory a pane showed, and the source it showed it from, when the rows were chosen.
    public struct Place: Equatable, Sendable {
        public let directory: FilePath
        let attachment: Int
    }

    /// What is shown about one row: its row, its path and, for a link, where it points.
    public struct ItemInfo: Equatable, Sendable {
        public let item: FileItem
        /// The path as it is shown.
        public let pathText: String
        /// Where a link points, as text that is safe to show and no longer than fits in sight.
        public let linkDestination: String?
    }

    /// The most failures kept, and written to the log, for one operation.
    public static let failuresKept = 20

    /// The most time one job of an operation takes, so that a navigation never waits for more.
    static let budget: TimeInterval = 0.1

    public private(set) var activity: Activity = .idle

    /// The last operation on several rows that had something to tell: failures, a stop or a lost connection.
    public private(set) var report: Report?

    /// Tells whether an operation is running; another one does nothing until it ends.
    public var isBusy: Bool {
        activity != .idle
    }

    /// Is given each line for the log of the connection; only the operations of the server have one.
    @ObservationIgnored var onLog: (@MainActor (String) -> Void)?

    @ObservationIgnored private let pane: PaneModel
    @ObservationIgnored private let side: NewName.Side
    @ObservationIgnored private var stopFlag = StopFlag()

    /// How long a stopped operation still waits for an answer on its way, so that a server that is only far away is not
    /// taken for one that does not answer; a test gives another.
    @ObservationIgnored var patience: TimeInterval = 1

    // What an operation began with: the directory shown, the source, which source of the pane that was, and the selection.
    private struct Context {
        let directory: FilePath
        let source: Confined<any DirectorySource>
        let attachment: Int
        // What was selected then: an operation never changes what the person chose after.
        let selection: Set<FileName>
    }

    /// Creates the operations of a pane, whose names are checked as the side of the pane takes them.
    public init(pane: PaneModel, side: NewName.Side) {
        self.pane = pane
        self.side = side
    }

    /// The directory the pane shows now and the source it comes from, or `nil` when it shows none.
    ///
    /// A sheet or a menu takes it when it opens and gives it to the operation it starts, so that
    /// names chosen in one directory are never acted on in another one the pane moved to meanwhile.
    public var place: Place? {
        guard let directory = pane.path, pane.currentSource != nil else {
            return nil
        }
        return Place(directory: directory, attachment: pane.attachment)
    }

    /// Stops the operation running, waiting no more than `patience` for a server that does not answer; what was done stays done.
    ///
    /// The server may still do what it was asked last. A call of this Mac in flight ends first.
    public func stop() {
        stopFlag.stop()
    }

    /// Forgets the last report, once it has been shown.
    public func dismissReport() {
        report = nil
    }

    // MARK: One row

    /// Gives a row the name typed, in the same directory, and returns why it could not, or `nil`.
    ///
    /// Text that is the name as it is shown sends nothing: the shown text of a name with a control
    /// or an invisible character is not that name. A name another row has is refused without asking.
    public func rename(_ name: FileName, to text: String, at place: Place) async -> OperationFailure? {
        guard let found = context(at: place) else {
            return nil
        }
        guard case .success(let context) = found else {
            return .placeChanged
        }
        guard let row = pane.row(named: name), text != row.displayName else {
            return nil
        }
        let newName: FileName
        do {
            newName = try NewName.validated(text, on: side)
        } catch {
            return OperationFailure(error)
        }
        guard newName != name else {
            return nil
        }
        guard !pane.contains(newName) else {
            return .alreadyExists
        }
        let old = context.directory.appending(name)
        let new = context.directory.appending(newName)
        let shown = Self.quoted(old.displayText) + " to " + Self.quoted(DisplayName.text(for: newName.bytes).text)
        begin(.rename, current: row.displayName)
        defer { activity = .idle }
        let result = await run(context, stop: stopFlag) { source -> FileAttributes? in
            try source.rename(old, to: newName)
            return try? source.linkAttributes(of: new)
        }
        switch result {
        case .success(let attributes):
            log("Renamed " + shown)
            // The new row comes before the old one goes: a selection on the old one passes to the new one, not to the next row.
            if let attributes {
                pane.upsert([FileItem(name: newName, attributes: attributes)], in: context.directory, selectingOver: context.selection)
            }
            pane.remove([name], in: context.directory)
            if attributes == nil {
                await listAgain()
            }
            return nil
        case .failure(let reason):
            return await failed(reason, context, line: "Could not rename " + shown)
        }
    }

    /// Makes a directory with the name typed in the directory shown, and returns why it could not, or `nil`.
    public func makeDirectory(named text: String, at place: Place) async -> OperationFailure? {
        await make(named: text, at: place, as: .makeDirectory, called: "directory") { source, path in
            try source.makeDirectory(path)
        }
    }

    /// Makes an empty file with the name typed in the directory shown, and returns why it could not, or `nil`.
    public func makeFile(named text: String, at place: Place) async -> OperationFailure? {
        await make(named: text, at: place, as: .makeFile, called: "file") { source, path in
            try source.makeFile(path)
        }
    }

    // Makes something with the name typed: the name is checked before the source is asked,
    // and the new row comes from asking for it once it is made.
    private func make(
        named text: String,
        at place: Place,
        as kind: Kind,
        called what: String,
        _ call: @escaping @Sendable (any DirectorySource, FilePath) throws -> Void
    ) async -> OperationFailure? {
        guard let found = context(at: place) else {
            return nil
        }
        guard case .success(let context) = found else {
            return .placeChanged
        }
        let name: FileName
        do {
            name = try NewName.validated(text, on: side)
        } catch {
            return OperationFailure(error)
        }
        guard !pane.contains(name) else {
            return .alreadyExists
        }
        let path = context.directory.appending(name)
        let shown = Self.quoted(path.displayText)
        begin(kind, current: DisplayName.text(for: name.bytes).text)
        defer { activity = .idle }
        let result = await run(context, stop: stopFlag) { source -> FileAttributes? in
            try call(source, path)
            return try? source.linkAttributes(of: path)
        }
        switch result {
        case .success(let attributes):
            log("Made the " + what + " " + shown)
            await show(name, attributes, context)
            return nil
        case .failure(let reason):
            return await failed(reason, context, line: "Could not make the " + what + " " + shown)
        }
    }

    /// Tells what is known of a row and, for a link, asks where it points; `nil` for a row the pane does not have.
    public func info(of name: FileName) async -> ItemInfo? {
        guard let directory = pane.path, let source = pane.currentSource, let row = pane.row(named: name) else {
            return nil
        }
        let path = directory.appending(name)
        var destination: String?
        if row.kind == .link {
            let context = Context(directory: directory, source: source, attachment: pane.attachment, selection: pane.selection)
            // Not an operation: no stop is meant for it.
            if case .success(let bytes) = await run(context, stop: nil, { try $0.linkDestination(of: path) }) {
                // A line break shows as one: joined with a space, `a\nb` would look like `a b`.
                destination = DisplayName.lines(of: bytes).joined(separator: "\u{240A}")
            }
        }
        return ItemInfo(item: row, pathText: path.displayText, linkDestination: destination)
    }

    // MARK: Several rows

    /// Deletes these rows, emptying directories from the inside out, and never entering a link.
    ///
    /// - Returns: `.placeChanged` if the pane is no longer where the rows were chosen, and nothing was done.
    @discardableResult
    public func delete(_ names: Set<FileName>, at place: Place) async -> OperationFailure? {
        guard let found = context(at: place) else {
            return nil
        }
        guard case .success(let context) = found else {
            return .placeChanged
        }
        let chosen = pane.ordered(names)
        guard let first = chosen.first else {
            return nil
        }
        begin(.delete, current: shown(first, in: context))
        defer { activity = .idle }
        log("Delete " + Self.items(chosen.count) + " in " + Self.quoted(context.directory.displayText))
        // With the kind the listing gave each row: a row the listing calls a link is deleted as one, never entered.
        let items = chosen.map { (context.directory.appending($0), pane.row(named: $0)?.kind ?? .unknown) }
        var walk = DeletionWalk(items: items, in: context.directory)
        let stop = stopFlag
        var lost = false
        while !walk.isFinished, !stop.isStopped, pane.attachment == context.attachment {
            let current = walk
            switch await run(context, stop: stop, { source -> (DeletionWalk, Bool) in
                var advanced = current
                do {
                    try advanced.advance(on: source, stop: stop)
                    return (advanced, false)
                } catch {
                    // A walk throws only for a lost connection.
                    return (advanced, true)
                }
            }) {
            case .success(let (advanced, broke)):
                walk = advanced
                lost = broke
            case .failure:
                lost = true
            }
            if lost {
                break
            }
            activity = .running(.delete, done: walk.deleted, current: walk.current.map(\.displayText))
        }
        if !walk.isFinished {
            // Stopped, lost or moved away: the directories the walk has open are closed, if the source is still there.
            let left = walk
            _ = await run(context, stop: stop) { source in
                var abandoned = left
                abandoned.giveUp(on: source)
            }
        }
        pane.remove(Set(walk.removedItems.compactMap(\.lastComponent)), in: context.directory)
        let failures = walk.failures.map { FailedItem(name: $0.path.displayText, reason: $0.reason) }
        end(
            .delete, context,
            done: walk.deleted, failures: failures, failureCount: walk.failureCount,
            stopped: stop.isStopped && !walk.isFinished, lost: lost, gaveUp: walk.gaveUp,
            verb: ("Deleted", "Could not delete")
        )
        return nil
    }

    /// Moves these rows to the Trash, and returns those on a disk that has none, to be deleted if the person says so.
    ///
    /// - Returns: The rows on a disk with no Trash, or `.placeChanged` if the pane is no longer where they were chosen, and nothing was done.
    public func moveToTrash(_ names: Set<FileName>, at place: Place) async -> Result<Set<FileName>, OperationFailure> {
        guard let found = context(at: place) else {
            return .success([])
        }
        guard case .success(let context) = found else {
            return .failure(.placeChanged)
        }
        let chosen = pane.ordered(names)
        guard let first = chosen.first else {
            return .success([])
        }
        begin(.trash, current: shown(first, in: context))
        defer { activity = .idle }
        let (outcomes, lost) = await each(chosen, context, kind: .trash) { source, path in
            try source.moveToTrash(path)
        }
        var trashed: Set<FileName> = []
        var withoutTrash: Set<FileName> = []
        var failures: [FailedItem] = []
        var failureCount = 0
        for (name, outcome) in outcomes {
            switch outcome {
            case .success(.trashed), .failure(.browse(.notFound)):
                // What is no longer there is where the person wanted it gone, as when deleting.
                trashed.insert(name)
            case .success(.noTrash):
                withoutTrash.insert(name)
            case .failure(let reason):
                failureCount += 1
                if failures.count < Self.failuresKept {
                    failures.append(FailedItem(name: context.directory.appending(name).displayText, reason: reason))
                }
            }
        }
        pane.remove(trashed, in: context.directory)
        end(
            .trash, context,
            done: trashed.count, failures: failures, failureCount: failureCount,
            stopped: stopFlag.isStopped && outcomes.count < chosen.count, lost: lost, gaveUp: false,
            verb: ("Moved to the Trash", "Could not move to the Trash")
        )
        return .success(withoutTrash)
    }

    /// Changes the bits of a change in these rows, from the mode each one has now, and leaves links alone.
    ///
    /// SETSTAT follows a link on the server, so each row is asked about first: a link is skipped,
    /// and so is a row whose mode is unknown unless every bit was touched. A mode that would not
    /// change sends nothing.
    ///
    /// - Returns: `.placeChanged` if the pane is no longer where the rows were chosen, and nothing was done.
    @discardableResult
    public func setPermissions(_ change: PermissionChange, of names: Set<FileName>, at place: Place) async -> OperationFailure? {
        guard let found = context(at: place) else {
            return nil
        }
        guard case .success(let context) = found else {
            return .placeChanged
        }
        let chosen = pane.ordered(names)
        guard let first = chosen.first else {
            return nil
        }
        begin(.permissions, current: shown(first, in: context))
        defer { activity = .idle }
        log("Change permissions of " + Self.items(chosen.count) + " in " + Self.quoted(context.directory.displayText))
        let (outcomes, lost) = await each(chosen, context, kind: .permissions) { source, path -> FileAttributes in
            let attributes = try source.linkAttributes(of: path)
            // SETSTAT follows a link on a server: a row whose kind was not said could be one.
            guard let mode = attributes.permissions, FileMode.kind(of: mode) != .unknown else {
                throw OperationFailure.kindUnknown
            }
            guard FileMode.kind(of: mode) != .link else {
                throw OperationFailure.isLink
            }
            let bits = change.applied(toKnown: mode)
            if mode & PermissionChange.allBits == bits {
                return attributes
            }
            try source.setPermissions(bits, of: path)
            var changed = attributes
            changed.permissions = (mode & ~PermissionChange.allBits) | bits
            return (try? source.linkAttributes(of: path)) ?? changed
        }
        var changed: [FileItem] = []
        var failures: [FailedItem] = []
        var failureCount = 0
        for (name, outcome) in outcomes {
            switch outcome {
            case .success(let attributes):
                changed.append(FileItem(name: name, attributes: attributes))
            case .failure(let reason):
                failureCount += 1
                if failures.count < Self.failuresKept {
                    failures.append(FailedItem(name: context.directory.appending(name).displayText, reason: reason))
                }
            }
        }
        // All at once: one row at a time would sort and compare every row for each row.
        pane.upsert(changed, in: context.directory, selectingOver: nil)
        end(
            .permissions, context,
            done: changed.count, failures: failures, failureCount: failureCount,
            stopped: stopFlag.isStopped && outcomes.count < chosen.count, lost: lost,
            gaveUp: outcomes.contains { if case .failure(.noAnswer) = $0.1 { return true }; return false },
            verb: ("Changed", "Could not change the permissions of")
        )
        return nil
    }

    // MARK: Running

    // What an operation begins with: `nil` when another one is running, which does nothing, and
    // `.placeChanged` when the pane no longer shows the directory and source the rows were chosen in.
    private func context(at place: Place) -> Result<Context, OperationFailure>? {
        guard !isBusy else {
            return nil
        }
        guard let directory = pane.path, let source = pane.currentSource,
              directory == place.directory, pane.attachment == place.attachment
        else {
            return .failure(.placeChanged)
        }
        return .success(Context(directory: directory, source: source, attachment: pane.attachment, selection: pane.selection))
    }

    private func begin(_ kind: Kind, current: String?) {
        report = nil
        stopFlag = StopFlag()
        activity = .running(kind, done: 0, current: current)
    }

    // Runs a job on the worker with the source the operation began with, which stops waiting for the server once stopped.
    private func run<Result: Sendable>(
        _ context: Context,
        stop: StopFlag?,
        _ job: @escaping @Sendable (any DirectorySource) throws -> Result
    ) async -> Swift.Result<Result, OperationFailure> {
        let source = context.source
        let giveUp: GiveUp? = stop.map { stop in { @Sendable [patience] in stop.isStopped(for: patience) } }
        do {
            return .success(try await pane.worker.run {
                guard let directory = source.value else {
                    throw BrowseFailure.connectionLost
                }
                // Only while the job runs: what else the pane asks of the same source is not stopped by it.
                directory.giveUp = giveUp
                defer { directory.giveUp = nil }
                return try job(directory)
            })
        } catch {
            return .failure(OperationFailure(error))
        }
    }

    // Runs a job for each name, as many as fit in a round each time, until all are done, it is
    // stopped, the pane lets go of its source, or the connection is lost; a lost connection is not an outcome.
    private func each<Outcome: Sendable>(
        _ names: [FileName],
        _ context: Context,
        kind: Kind,
        _ body: @escaping @Sendable (any DirectorySource, FilePath) throws -> Outcome
    ) async -> (outcomes: [(FileName, Swift.Result<Outcome, OperationFailure>)], lost: Bool) {
        var outcomes: [(FileName, Swift.Result<Outcome, OperationFailure>)] = []
        let directory = context.directory
        let stop = stopFlag
        let budget = Self.budget
        while outcomes.count < names.count, !stop.isStopped, pane.attachment == context.attachment {
            let left = Array(names[outcomes.count...])
            let result = await run(context, stop: stop) { source -> [(FileName, Swift.Result<Outcome, OperationFailure>)] in
                let deadline = Date().addingTimeInterval(budget)
                var done: [(FileName, Swift.Result<Outcome, OperationFailure>)] = []
                for name in left {
                    do {
                        done.append((name, .success(try body(source, directory.appending(name)))))
                    } catch {
                        done.append((name, .failure(OperationFailure(error))))
                    }
                    // After giving up on a server that does not answer, the rest is not asked for.
                    if stop.isStopped || Date() >= deadline {
                        break
                    }
                }
                return done
            }
            guard case .success(let done) = result else {
                return (outcomes, true)
            }
            if let index = done.firstIndex(where: { if case .failure(.browse(.connectionLost)) = $0.1 { return true }; return false }) {
                return (outcomes + done[..<index], true)
            }
            outcomes += done
            let next = outcomes.count < names.count ? shown(names[outcomes.count], in: context) : nil
            activity = .running(kind, done: outcomes.count, current: next)
        }
        return (outcomes, false)
    }

    // Puts the row an operation made in its place, selected unless the person chose something else meanwhile, or lists the directory again when it could not be asked about.
    private func show(_ name: FileName, _ attributes: FileAttributes?, _ context: Context) async {
        guard let attributes else {
            await listAgain()
            return
        }
        pane.upsert([FileItem(name: name, attributes: attributes)], in: context.directory, selectingOver: context.selection)
    }

    // Lists the directory shown again; a stopped operation does not wait for it, since the server may not be answering.
    private func listAgain() async {
        guard stopFlag.isStopped else {
            await pane.refresh()
            return
        }
        let pane = pane
        Task { await pane.refresh() }
    }

    // Returns the failure of an operation on one row to show it, or nothing when the pane let go of its source on purpose.
    private func failed(_ reason: OperationFailure, _ context: Context, line: String) async -> OperationFailure? {
        guard reason == .browse(.connectionLost) || reason == .noAnswer else {
            log(line + ": " + Self.logText(reason))
            return reason
        }
        guard pane.attachment == context.attachment || pane.isStale else {
            return nil
        }
        log(line + ": " + Self.logText(reason))
        if pane.attachment == context.attachment {
            if reason == .noAnswer {
                await listAgain()
            } else {
                pane.reportConnectionLost()
            }
        }
        return reason
    }

    // Ends an operation on several rows: its report and its lines for the log. Said last that the
    // connection is lost, since whoever is told may let go of the source. Nothing is said when the
    // pane let go of its source on purpose.
    private func end(
        _ kind: Kind,
        _ context: Context,
        done: Int,
        failures: [FailedItem],
        failureCount: Int,
        stopped: Bool,
        lost: Bool,
        gaveUp: Bool,
        verb: (done: String, failed: String)
    ) {
        let current = pane.attachment == context.attachment
        guard current || pane.isStale else {
            return
        }
        for failure in failures {
            log(verb.failed + " " + Self.quoted(failure.name) + ": " + Self.logText(failure.reason))
        }
        if failureCount > failures.count {
            log("…and \(failureCount - failures.count) more failures")
        }
        log(verb.done + " \(done)"
            + (failureCount > 0 ? "; \(failureCount) failed" : "")
            + (stopped ? "; stopped" : "")
            + (lost ? "; connection lost" : ""))
        if failureCount > 0 || stopped || lost {
            report = Report(
                kind: kind, done: done, failures: failures, failureCount: failureCount,
                stopped: stopped, lostConnection: lost
            )
        }
        if lost, current {
            pane.reportConnectionLost()
        } else if gaveUp, current {
            // The server may have done what was not waited for.
            let pane = pane
            Task { await pane.refresh() }
        }
    }

    private func shown(_ name: FileName, in context: Context) -> String {
        context.directory.appending(name).displayText
    }

    // MARK: Log

    private func log(_ text: String) {
        onLog?(text)
    }

    // Text of the server goes into a line of the program between quotes: on one line, it cannot pass for a line of its own.
    private static func quoted(_ text: String) -> String {
        LogText.quoted(text)
    }

    private static func items(_ count: Int) -> String {
        count == 1 ? "1 item" : "\(count) items"
    }

    /// Returns a short technical text of a failure for the log, in English as the lines of `ssh`.
    static func logText(_ reason: OperationFailure) -> String {
        switch reason {
        case .browse(let failure):
            switch failure {
            case .notFound: "no such file"
            case .accessDenied: "permission denied"
            case .privacyDenied: "not allowed by the privacy settings of macOS"
            case .notADirectory: "not a directory"
            case .refused(let message): "refused: " + quoted(message)
            case .invalidName: "invalid name from the server"
            case .invalidPath: "invalid path"
            case .connectionLost: "connection lost"
            case .readOnlyDisk: "the disk is read-only"
            case .noSpace: "no room on the disk"
            case .timedOut: "the disk did not answer in time"
            case .diskError: "input/output error"
            case .system(let domain, let code): "error " + quoted(domain) + " \(code)"
            case .other(let text): quoted(text)
            }
        case .alreadyExists: "already exists"
        case .invalidName: "invalid name"
        case .notEmptied: "not emptied"
        case .tooDeep: "too deep"
        case .tooManyFailures: "too many failures inside"
        case .otherDisk: "on another disk"
        case .hidden: "the server does not show what is inside"
        case .longPath: "its path is so long that the server may have left names out"
        case .isLink: "is a link"
        case .kindUnknown: "kind unknown, so not changed"
        case .notAllowedByMacOS: "not allowed by macOS"
        case .refusedLongName(let message): "refused, maybe too long: " + quoted(message)
        case .placeChanged: "the pane moved to another folder; nothing was done"
        case .noAnswer: "gave up waiting for the server; it may still have done it"
        case .copy(let reason): TransferQueue.logText(reason)
        }
    }
}
