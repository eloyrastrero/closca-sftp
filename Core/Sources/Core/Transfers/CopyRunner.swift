// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Dispatch
import Foundation

/// Asks a running copy to pause or to stop, from any thread.
public final class CopyControl: @unchecked Sendable {
    // Guards the two flags.
    private let lock = NSLock()
    private var paused = false
    private var stopped = false

    /// Creates a control that has asked nothing yet.
    public init() {}

    /// Lets what is in flight end, leaves what is half copied to resume, and ends the run.
    ///
    /// A copy that writes over the file of the server, or is putting one in the place of another, ends it first, however long
    /// the server takes: halfway, the server could have neither version. Stopping goes on working meanwhile.
    public func pause() {
        lock.withLock { paused = true }
    }

    /// Ends the run at once, without waiting for the server, and removes what is half copied.
    ///
    /// Only a copy that is putting a file in the place of another is waited for, no longer than `CopyRunner.settleTime` for each answer.
    public func stop() {
        lock.withLock { stopped = true }
    }

    var isPaused: Bool {
        lock.withLock { paused }
    }

    /// Tells whether `stop()` was asked.
    public var isStopped: Bool {
        lock.withLock { stopped }
    }
}

/// Copies files between this Mac and the server, many at once over one session.
///
/// It runs on the thread that calls `run`, which waits for the answers of every copy in one inbox
/// and hands each to its copy; nothing it does blocks the session's own thread. The files open on
/// the server at once are those the limits allow, and the data asked for or sent and not answered
/// is bounded too, so an upload never keeps more than a few mebibytes waiting in memory.
public final class CopyRunner {
    /// The furthest a copy asks for or sends data past the first byte of its file not confirmed.
    ///
    /// Everything below that byte, less this span, is confirmed, which is what makes resuming safe.
    public static let maxSpan = 4 * 1_024 * 1_024

    /// How long the server may stay silent, with requests waiting, before the runner says so.
    public static let silenceNotice: TimeInterval = 30

    /// How long a run told to stop waits for each answer of a copy that is putting a file in the place of another.
    public static let settleTime: TimeInterval = 2

    /// The most data bytes all copies keep asked for or sent without an answer; more would only wait in the session's queue.
    static let queuedData = 2 * InFlightBudget.maximum

    /// The most bytes of one READ or WRITE: a quarter of the fewest the session keeps in flight, so that a slow link always has several.
    static let largestPiece = InFlightBudget.minimum / 4

    /// The bytes of a disk: those free for this user, and all of it.
    struct DiskSpace: Equatable, Sendable {
        let free: UInt64
        let total: UInt64
    }

    /// Returns the space of the disk of an open folder, or `nil` if the system does not say.
    static let freeSpace: @Sendable (Int32) -> DiskSpace? = { descriptor in
        var info = statfs()
        guard fstatfs(descriptor, &info) == 0 else {
            return nil
        }
        let block = UInt64(info.f_bsize)
        return DiskSpace(
            free: UInt64(info.f_bavail).multipliedReportingOverflow(by: block).partialValue,
            total: UInt64(info.f_blocks).multipliedReportingOverflow(by: block).partialValue
        )
    }

    /// What happens to the copies of a run, in the order it happens.
    public enum Event: Equatable, Sendable {
        /// A copy knows the size of its file; `nil` when the server does not say it.
        case started(tag: UInt64, size: UInt64?)
        /// A download has its partial file of this Mac open, with this identity until another one is told, as on a disk
        /// that gives a file another one when it is written.
        case partial(tag: UInt64, identity: LocalIdentity)
        /// A copy has this many bytes confirmed: written on this Mac, or answered OK by the server.
        case progress(tag: UInt64, confirmed: UInt64)
        /// An upload about to fail left the server as it was: it touched no file of it, and removed the temporary file
        /// it made, if any. Without this event, a failed upload may have changed the server.
        case serverUntouched(tag: UInt64)
        /// A copy ended; a paused or stopped one ends with `CopyError.stopped`.
        case finished(tag: UInt64, Result<CopyOutcome, CopyError>)
        /// The server has not answered for this many seconds while requests wait.
        case silent(seconds: Int)
    }

    /// Which requests a runner's copies send.
    public enum Lane: Sendable {
        /// The queue of transfers: what carries no file data goes as control, and data waits for the budget.
        case queue
        /// A file being edited: every request goes with the editing priority.
        case editing
    }

    let session: SFTPSession
    let limits: SFTPLimits
    /// Which requests its copies send.
    let lane: Lane
    let freeSpaceOf: @Sendable (Int32) -> DiskSpace?
    /// Whether the server replaces a file in one step: `posix-rename@openssh.com`.
    let canReplaceAtOnce: Bool
    /// Whether the server forces a file to its disk: `fsync@openssh.com`.
    let canSync: Bool
    private let silence: TimeInterval

    /// Tells the time a stop counts its waits by, for a test to move it.
    var now: () -> DispatchTime = { .now() }

    /// The bytes each READ asks for.
    var readPiece: Int {
        min(limits.readLength, Self.largestPiece)
    }

    /// The bytes each WRITE carries.
    var writePiece: Int {
        min(limits.writeLength, Self.largestPiece)
    }

    /// The partial files of this Mac that copies of this run have open, by their descriptors, which no other copy may take.
    var claimed: Set<Int32> = []

    /// Whether a run ended because the conversation with the server broke.
    public private(set) var lostConnection = false

    private var inbox = ReplyInbox()
    private var discarded: ReplyInbox?
    private var copies: [UInt32: FileCopy] = [:]
    private var serials: [UInt32] = []
    private var lastSerial: UInt32 = 0
    private var costs: [UInt64: Int] = [:]
    private var queued = 0
    private var turn = 0
    private var emitter: ((Event) -> Void)?

    /// Creates a runner for a session, with the limits the server gave.
    public convenience init(session: SFTPSession, limits: SFTPLimits) {
        self.init(session: session, limits: limits, freeSpace: Self.freeSpace)
    }

    /// Creates a runner that says the server is silent after this many seconds, instead of `silenceNotice`.
    public convenience init(session: SFTPSession, limits: SFTPLimits, silenceNotice: TimeInterval) {
        self.init(session: session, limits: limits, freeSpace: Self.freeSpace, silenceNotice: silenceNotice)
    }

    /// Creates a runner for a session, with the limits the server gave, whose copies send their requests in a lane.
    public convenience init(session: SFTPSession, limits: SFTPLimits, lane: Lane) {
        self.init(session: session, limits: limits, freeSpace: Self.freeSpace, lane: lane)
    }

    // Takes how free space is learned and how long a silence is, so that a test can fake a full disk or a short silence.
    init(
        session: SFTPSession,
        limits: SFTPLimits,
        freeSpace: @escaping @Sendable (Int32) -> DiskSpace?,
        silenceNotice: TimeInterval = CopyRunner.silenceNotice,
        lane: Lane = .queue
    ) {
        self.session = session
        self.limits = limits
        self.lane = lane
        freeSpaceOf = freeSpace
        silence = silenceNotice
        canReplaceAtOnce = session.supports("posix-rename@openssh.com", version: "1")
        canSync = session.supports("fsync@openssh.com", version: "1")
    }

    /// What a run is handed each time it may take another file.
    public enum Supply {
        /// A file to copy, with the tag its events carry.
        case copy(CopyRequest, tag: UInt64)
        /// Nothing now; the run asks again soon.
        case later
        /// Nothing more.
        case end
    }

    /// Copies what `next` hands over, `limits.openFiles` files at a time, on the calling thread,
    /// until `next` gives nil and every copy ended, or `control` pauses or stops it.
    ///
    /// `next` is not called again once it gives nil, nor once the connection is lost: the copies
    /// already started end, and the run returns. Every copy started ends with a `finished` event.
    public func run(next: () -> (request: CopyRequest, tag: UInt64)?, control: CopyControl, events: (Event) -> Void) {
        run(supply: { next().map { .copy($0.request, tag: $0.tag) } ?? .end }, control: control, events: events)
    }

    /// Copies what `supply` hands over, as `run(next:control:events:)` does, asking again soon after it says `later`.
    ///
    /// `supply` is asked while there is room for another file, after every copy that ended was told;
    /// with nothing in flight, the run waits a moment before asking again, so `later` never makes it spin.
    public func run(supply: () -> Supply, control: CopyControl, events: (Event) -> Void) {
        withoutActuallyEscaping(events) { events in
            emitter = events
            inbox = ReplyInbox()
            defer {
                emitter = nil
                copies = [:]
                serials = []
                costs = [:]
                queued = 0
                claimed = []
            }
            loop(supply: supply, control: control)
        }
    }

    private func loop(supply: () -> Supply, control: CopyControl) {
        var taking = true
        var pausing = false
        var lost = false
        defer { lostConnection = lost }
        var heard = DispatchTime.now()
        var silentFor = -1
        while true {
            if control.isStopped {
                return stopAll()
            }
            if control.isPaused, !pausing {
                pausing = true
                for serial in serials {
                    copies[serial]?.pause()
                }
            }
            // What ended is told before another file is asked for: whoever hands files over may check against it.
            lost = reap() || lost
            var waits = false
            taking: while taking, !pausing, !lost, copies.count < max(1, limits.openFiles) {
                switch supply() {
                case .copy(let request, let tag):
                    if copies.isEmpty {
                        heard = .now()
                    }
                    start((request, tag))
                case .later:
                    waits = true
                    break taking
                case .end:
                    taking = false
                }
            }
            pump(control)
            lost = reap() || lost
            if copies.isEmpty {
                if !taking || pausing || lost {
                    return
                }
                if !waits {
                    continue
                }
            }
            guard let reply = inbox.next(until: .now() + .milliseconds(50)) else {
                guard !copies.isEmpty else {
                    continue
                }
                let silent = Double(DispatchTime.now().uptimeNanoseconds - heard.uptimeNanoseconds) / 1e9
                if silent >= silence, Int(silent) != silentFor {
                    silentFor = Int(silent)
                    emit(.silent(seconds: silentFor))
                }
                continue
            }
            heard = .now()
            silentFor = -1
            dispatch(reply)
            // Takes what else has arrived before deciding what to send next.
            var more = 0
            while more < 1_024, let reply = inbox.next(until: .now()) {
                dispatch(reply)
                more += 1
            }
        }
    }

    private func start(_ item: (request: CopyRequest, tag: UInt64)) {
        lastSerial &+= 1
        let copy: FileCopy = switch item.request.direction {
        case .download:
            FileDownload(request: item.request, tag: item.tag, serial: lastSerial, runner: self)
        case .upload:
            FileUpload(request: item.request, tag: item.tag, serial: lastSerial, runner: self)
        }
        copies[lastSerial] = copy
        serials.append(lastSerial)
        copy.begin()
    }

    // Lets each copy send one data request in turn, while there is room, so that every file moves.
    private func pump(_ control: CopyControl) {
        guard !serials.isEmpty else {
            return
        }
        turn %= serials.count
        var sent = true
        // Stopping is looked at between rounds too. A second barrier: with pieces of 4 KiB at least, a round is short.
        while sent, queued < Self.queuedData, !control.isStopped {
            sent = false
            for index in 0..<serials.count {
                if let copy = copies[serials[(turn + index) % serials.count]], copy.result == nil, copy.sendData() {
                    sent = true
                }
            }
            turn = (turn + 1) % serials.count
        }
    }

    // Takes out the copies that ended and tells their result; returns whether one found the conversation broken.
    private func reap() -> Bool {
        var lost = false
        var ended: [FileCopy] = []
        serials.removeAll { serial in
            guard let copy = copies[serial], copy.result != nil else {
                return false
            }
            copies[serial] = nil
            ended.append(copy)
            return true
        }
        for copy in ended {
            copy.release()
            lost = lost || copy.connectionBroken
            emit(.finished(tag: copy.tag, copy.result!))
        }
        return lost
    }

    private func dispatch(_ reply: Reply) {
        if let cost = costs.removeValue(forKey: reply.tag) {
            queued -= cost
        }
        copies[Self.serial(of: reply.tag)]?.receive(UInt32(truncatingIfNeeded: reply.tag), reply.result)
    }

    private func stopAll() {
        // A copy that is putting a file in the place of another ends that first: cut there, the server could be left without the file.
        let settling = Set(serials.filter { copies[$0]?.mustSettle == true })
        session.abandon(inbox) { !settling.contains(Self.serial(of: $0)) }
        discarded = ReplyInbox()
        for serial in serials where !settling.contains(serial) {
            stopNow(serial)
        }
        let asked = now()
        while settling.contains(where: { copies[$0]?.mustSettle == true }) {
            if let reply = inbox.next(until: .now() + .milliseconds(50)), copies[Self.serial(of: reply.tag)]?.mustSettle == true {
                dispatch(reply)
            }
            giveUpOnSilence(since: asked)
        }
        // One that put the old file back has nothing at risk any more, and stops as the rest.
        settling.forEach(stopNow)
        discarded = nil
        for serial in serials {
            guard let copy = copies[serial] else {
                continue
            }
            copy.release()
            emit(.finished(tag: copy.tag, copy.result ?? .failure(.stopped)))
        }
    }

    private func stopNow(_ serial: UInt32) {
        if let copy = copies[serial], copy.result == nil {
            copy.stopNow()
        }
    }

    // Ends the copies halfway through a replacement whose server has not answered for `settleTime`, counted from a moment on.
    private func giveUpOnSilence(since moment: DispatchTime) {
        for serial in serials {
            if let copy = copies[serial], copy.mustSettle, max(copy.heard, moment) + Self.settleTime < now() {
                copy.stopNow()
            }
        }
    }

    // The serial of the copy a reply is for.
    private static func serial(of tag: UInt64) -> UInt32 {
        UInt32(truncatingIfNeeded: tag >> 32)
    }

    // MARK: What copies ask of the runner

    /// Tells whether a file of this Mac is the partial file of a copy of this run.
    func isClaimed(_ identity: LocalIdentity) -> Bool {
        claimed.contains { LocalIdentity(of: $0) == identity }
    }

    /// Sends a request of a copy; its answer comes back to that copy with its number.
    func send(for copy: FileCopy, number: UInt32, priority: RequestPriority, cost: Int, _ make: (UInt32) -> Request) {
        let tag = UInt64(copy.serial) << 32 | UInt64(number)
        if cost > 0 {
            costs[tag] = cost
            queued += cost
        }
        session.send(make, priority: priority, to: inbox, tag: tag)
    }

    /// Sends a request whose answer nobody waits for.
    func discard(_ make: (UInt32) -> Request) {
        session.send(make, priority: controlPriority, to: discarded ?? ReplyInbox(), tag: 0)
    }

    /// The priority of what its copies ask that carries no file data.
    var controlPriority: RequestPriority {
        lane == .editing ? .editing : .control
    }

    /// The priority of the READ and WRITE of its copies.
    var dataPriority: RequestPriority {
        lane == .editing ? .editing : .data
    }

    /// The data bytes asked for or sent that have no answer yet.
    var queuedBytes: Int {
        queued
    }

    /// Tells whether a data request of this many bytes fits; one always does when nothing is waiting.
    func hasRoom(for cost: Int) -> Bool {
        queued == 0 || queued + cost <= Self.queuedData
    }

    /// Tells what happened, to whoever runs the copies.
    func emit(_ event: Event) {
        emitter?(event)
    }
}
