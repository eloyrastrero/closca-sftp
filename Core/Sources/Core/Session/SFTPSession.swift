// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Dispatch
import Foundation

/// Tells whether to stop waiting for a reply; it is asked every `SFTPSession.giveUpPoll` seconds, on the thread that waits.
public typealias GiveUp = @Sendable () -> Bool

/// A conversation with an SFTP server, with many requests in flight at once.
///
/// Its own thread writes and reads the channel; calls from any thread are queued, the panes'
/// first, and wait for their reply, which is matched by its id. Requests sent without waiting
/// hand their reply to a `ReplyInbox` instead.
///
/// A server that refuses a request (a STATUS with an error) leaves the session usable.
/// A reply that breaks the protocol closes the connection, because nothing the server
/// says after that can be trusted, and every request still waiting fails with that error.
///
/// A call given a `GiveUp` throws `SFTPError.gaveUp` once it says so, and the session stays usable:
/// the late reply is checked against the protocol, nobody gets it, and what it opened is closed.
public final class SFTPSession: Sendable {
    /// The only protocol version this client speaks.
    public static let protocolVersion: UInt32 = 3

    /// The most bytes of a path the server resolves. Systems stop at 1,024 or 4,096; a server could otherwise answer with a quarter of a megabyte.
    public static let maxPathLength = 16 * 1_024

    /// How many seconds pass between two looks at whether to stop waiting for a reply.
    public static let giveUpPoll: TimeInterval = 0.05

    /// The extensions the server announced in its VERSION.
    public let extensions: [ExtensionPair]

    private let core: SessionCore

    // Not private so that a test can start near the largest id and check that it wraps.
    var nextID: UInt32 {
        get { core.nextID }
        set { core.nextID = newValue }
    }

    /// Starts the conversation: starts the transport's loop, sends INIT and checks the VERSION that comes back.
    ///
    /// The transport is closed if the handshake fails.
    ///
    /// - Throws: `SFTPError.unsupportedVersion` if the server does not answer with version 3,
    ///   or the errors of `realPath(_:)` that are not a refusal.
    public init(transport: any PacketLoop) throws {
        let core = SessionCore(loop: transport)
        self.core = core
        do {
            extensions = try core.handshake()
        } catch {
            transport.close()
            throw error
        }
    }

    deinit {
        core.close()
    }

    /// Sends a request without waiting; its reply, or why there is none, goes to the inbox with the tag.
    public func send(_ makeRequest: (UInt32) -> Request, priority: RequestPriority, to inbox: ReplyInbox, tag: UInt64) {
        core.send(makeRequest, priority: priority, to: inbox, tag: tag)
    }

    /// Drops the replies still due to an inbox whose tag matches, or all: they are checked against the protocol, and nobody gets them.
    ///
    /// - Returns: Whether any was still due; one that no longer was is in the inbox, or on its way there.
    @discardableResult
    public func abandon(_ inbox: ReplyInbox, where matches: (UInt64) -> Bool = { _ in true }) -> Bool {
        core.abandon(inbox, where: matches)
    }

    /// Asks the server for the absolute form of a path.
    ///
    /// The answer is used to navigate, so it has to be an absolute path without NUL bytes.
    /// One that is not is refused, and the session stays usable.
    ///
    /// - Throws: `SFTPError.status` if the server refuses, `SFTPError.invalidPath` if
    ///   the answer is not an absolute path, or another `SFTPError`, a `DecodeError` or
    ///   a `TransportError` if the conversation breaks.
    public func realPath(_ path: [UInt8], priority: RequestPriority = .interactive, giveUp: GiveUp? = nil) throws -> [UInt8] {
        switch try exchange({ .realPath(id: $0, path: path) }, priority: priority, giveUp: giveUp) {
        case .name(_, let entries) where entries.count == 1:
            let resolved = entries[0].filename
            guard resolved.first == 0x2F, !resolved.contains(0x00), resolved.count <= Self.maxPathLength else {
                // Only its beginning is kept: the server chooses how long it is.
                throw SFTPError.invalidPath(Array(resolved.prefix(Self.maxPathLength)))
            }
            return resolved
        case .status(_, let code, let message, _) where code != .ok:
            throw SFTPError.status(code: code, message: message)
        default:
            throw brokenReply()
        }
    }

    /// Asks the server for the attributes of a path, following symbolic links.
    ///
    /// A refusal, such as a link that points nowhere, leaves the session usable.
    ///
    /// - Throws: `SFTPError.status` if the server refuses, or another `SFTPError`,
    ///   a `DecodeError` or a `TransportError` if the conversation breaks.
    public func attributes(of path: [UInt8], priority: RequestPriority = .interactive, giveUp: GiveUp? = nil) throws -> FileAttributes {
        switch try exchange({ .stat(id: $0, path: path) }, priority: priority, giveUp: giveUp) {
        case .attributes(_, let attributes):
            return attributes
        case .status(_, let code, let message, _) where code != .ok:
            throw SFTPError.status(code: code, message: message)
        default:
            throw brokenReply()
        }
    }

    /// Asks the server for the attributes of a path itself, without following a symbolic link.
    ///
    /// - Throws: `SFTPError.status` if the server refuses, or another `SFTPError`,
    ///   a `DecodeError` or a `TransportError` if the conversation breaks.
    public func linkAttributes(of path: [UInt8], priority: RequestPriority = .interactive, giveUp: GiveUp? = nil) throws -> FileAttributes {
        switch try exchange({ .linkStat(id: $0, path: path) }, priority: priority, giveUp: giveUp) {
        case .attributes(_, let attributes):
            return attributes
        case .status(_, let code, let message, _) where code != .ok:
            throw SFTPError.status(code: code, message: message)
        default:
            throw brokenReply()
        }
    }

    /// Sets the permission bits of a path, following symbolic links; the type bits are never sent.
    ///
    /// - Throws: `SFTPError.status` if the server refuses, or another `SFTPError`,
    ///   a `DecodeError` or a `TransportError` if the conversation breaks.
    public func setPermissions(_ permissions: UInt32, of path: [UInt8], giveUp: GiveUp? = nil) throws {
        let attributes = FileAttributes(permissions: permissions & 0o7777)
        try expectSuccess({ .setStat(id: $0, path: path, attributes: attributes) }, giveUp: giveUp)
    }

    /// Removes anything that is not a directory; a symbolic link itself, not what it points to.
    ///
    /// - Throws: `SFTPError.status` if the server refuses, or another `SFTPError`,
    ///   a `DecodeError` or a `TransportError` if the conversation breaks.
    public func remove(_ path: [UInt8], priority: RequestPriority = .interactive, giveUp: GiveUp? = nil) throws {
        try expectSuccess({ .remove(id: $0, path: path) }, priority: priority, giveUp: giveUp)
    }

    /// Makes a directory without attributes, so that the server gives it what its umask allows.
    ///
    /// - Throws: `SFTPError.status` if the server refuses, or another `SFTPError`,
    ///   a `DecodeError` or a `TransportError` if the conversation breaks.
    public func makeDirectory(_ path: [UInt8], priority: RequestPriority = .interactive, giveUp: GiveUp? = nil) throws {
        try expectSuccess({ .makeDirectory(id: $0, path: path, attributes: FileAttributes()) }, priority: priority, giveUp: giveUp)
    }

    /// Makes an empty file without attributes, so that the server gives it what its umask allows.
    ///
    /// It is opened to write, made only if nothing has the path, and closed: a file that is there
    /// is never replaced, and a symbolic link is never followed, broken or not.
    ///
    /// - Throws: `SFTPError.status` if the server refuses, or another `SFTPError`,
    ///   a `DecodeError` or a `TransportError` if the conversation breaks.
    public func makeFile(_ path: [UInt8], giveUp: GiveUp? = nil) throws {
        let handle: [UInt8]
        switch try exchange({ .open(id: $0, path: path, flags: [.write, .create, .exclusive], attributes: FileAttributes()) }, giveUp: giveUp) {
        case .handle(_, let opened):
            handle = opened
        case .status(_, let code, let message, _) where code != .ok:
            throw SFTPError.status(code: code, message: message)
        default:
            throw brokenReply()
        }
        do {
            try closeHandle(handle, giveUp: giveUp)
        } catch SFTPError.status, SFTPError.gaveUp {
            // The file is there, and nothing was written to it to be lost: it is made.
        }
    }

    /// Removes an empty directory.
    ///
    /// - Throws: `SFTPError.status` if the server refuses, or another `SFTPError`,
    ///   a `DecodeError` or a `TransportError` if the conversation breaks.
    public func removeDirectory(_ path: [UInt8], giveUp: GiveUp? = nil) throws {
        try expectSuccess({ .removeDirectory(id: $0, path: path) }, giveUp: giveUp)
    }

    /// Renames a path with the RENAME of the standard, never the extension that replaces what exists.
    ///
    /// OpenSSH still replaces a broken link when what is renamed is not a regular file, so the
    /// caller checks first that the new path does not exist.
    ///
    /// - Throws: `SFTPError.status` if the server refuses, or another `SFTPError`,
    ///   a `DecodeError` or a `TransportError` if the conversation breaks.
    public func rename(_ path: [UInt8], to newPath: [UInt8], giveUp: GiveUp? = nil) throws {
        try expectSuccess({ .rename(id: $0, from: path, to: newPath) }, giveUp: giveUp)
    }

    /// Asks the server where a symbolic link points, as bytes that are only shown and never joined to a path.
    ///
    /// - Throws: `SFTPError.status` if the server refuses, `SFTPError.invalidPath` with its
    ///   beginning if the answer is longer than `maxPathLength`, or another `SFTPError`,
    ///   a `DecodeError` or a `TransportError` if the conversation breaks.
    public func readLink(_ path: [UInt8], giveUp: GiveUp? = nil) throws -> [UInt8] {
        switch try exchange({ .readLink(id: $0, path: path) }, giveUp: giveUp) {
        case .name(_, let entries) where entries.count == 1:
            let destination = entries[0].filename
            guard destination.count <= Self.maxPathLength else {
                // Only its beginning is kept: the server chooses how long it is.
                throw SFTPError.invalidPath(Array(destination.prefix(Self.maxPathLength)))
            }
            return destination
        case .status(_, let code, let message, _) where code != .ok:
            throw SFTPError.status(code: code, message: message)
        default:
            throw brokenReply()
        }
    }

    /// Lists a directory, handing over its entries in the batches the server sends.
    ///
    /// The entries for the directory itself and its parent (`.` and `..`) are left out.
    /// Entries are not collected here: a directory can be of any size, so the caller
    /// decides what to keep, and can stop the listing by throwing from `onBatch`.
    /// At most two batches in a row can go by without `onBatch` being called.
    /// The directory is closed on the server however the listing ends.
    ///
    /// - Throws: `SFTPError.invalidFileName` if the server lists a name that is not safe,
    ///   the error thrown by `onBatch`, or the errors of `realPath(_:)`.
    public func listDirectory(_ path: [UInt8], onBatch: ([DirectoryEntry]) throws -> Void) throws {
        var cursor = try openDirectory(path)
        do {
            while let batch = try readDirectory(&cursor) {
                if !batch.isEmpty {
                    try onBatch(batch)
                }
            }
        } catch {
            // The first error is the one to report; this only frees the handle on the server.
            try? closeDirectory(cursor)
            throw error
        }
        try closeDirectory(cursor)
    }

    /// Opens a directory to read it a part at a time.
    ///
    /// - Throws: `SFTPError.status` if the server refuses, or another `SFTPError`,
    ///   a `DecodeError` or a `TransportError` if the conversation breaks.
    public func openDirectory(_ path: [UInt8], priority: RequestPriority = .interactive, giveUp: GiveUp? = nil) throws -> DirectoryCursor {
        switch try exchange({ .openDirectory(id: $0, path: path) }, priority: priority, giveUp: giveUp) {
        case .handle(_, let handle):
            return DirectoryCursor(handle: handle)
        case .status(_, let code, let message, _) where code != .ok:
            throw SFTPError.status(code: code, message: message)
        default:
            throw brokenReply()
        }
    }

    /// Reads the next part of a directory, without `.` and `..`, or returns `nil` once it has ended.
    ///
    /// A part may come back empty when the server sent only `.` and `..`; an empty batch from the
    /// server counts as the end, so a server that sends empty batches cannot keep it reading forever.
    ///
    /// - Throws: `SFTPError.invalidFileName` if the server lists a name that is not safe,
    ///   `SFTPError.status` if it refuses, or another error if the conversation breaks.
    public func readDirectory(_ cursor: inout DirectoryCursor, priority: RequestPriority = .interactive, giveUp: GiveUp? = nil) throws -> [DirectoryEntry]? {
        let handle = cursor.handle
        switch try exchange({ .readDirectory(id: $0, handle: handle) }, priority: priority, giveUp: giveUp) {
        case .name(_, let entries):
            guard !entries.isEmpty else {
                return nil
            }
            return try cursor.take(entries)
        case .status(_, let code, let message, _) where code != .ok:
            guard code == .endOfFile else {
                throw SFTPError.status(code: code, message: message)
            }
            return nil
        default:
            throw brokenReply()
        }
    }

    /// Closes a directory opened with `openDirectory(_:priority:giveUp:)`; once nobody waits any more, the CLOSE is still sent.
    ///
    /// - Throws: `SFTPError.status` if the server refuses, or another error if the conversation breaks.
    public func closeDirectory(_ cursor: DirectoryCursor, priority: RequestPriority = .interactive, giveUp: GiveUp? = nil) throws {
        try closeHandle(cursor.handle, priority: priority, giveUp: giveUp)
    }

    /// Closes a directory opened with `openDirectory(_:priority:giveUp:)` without waiting for the server to say so.
    public func closeDirectoryWithoutWaiting(_ cursor: DirectoryCursor, priority: RequestPriority = .interactive) {
        let handle = cursor.handle
        // Nobody reads this inbox: a refused CLOSE changes nothing for whoever closes.
        send({ .close(id: $0, handle: handle) }, priority: priority, to: ReplyInbox(), tag: 0)
    }

    /// Reads up to `length` bytes from the start of a regular file: OPEN to read, one READ, CLOSE.
    ///
    /// A short file, or a server that answers with less, gives fewer bytes, and an empty file none. The file is closed
    /// however the READ ends, unless the conversation broke; a CLOSE that is refused does not undo what was read.
    ///
    /// - Throws: `SFTPError.status` if the server refuses to open or to read it, as for a folder, or another error if
    ///   the conversation breaks; a reply longer than `length` breaks it.
    public func readStart(of path: [UInt8], length: Int, priority: RequestPriority) throws -> [UInt8] {
        let file: [UInt8]
        switch try exchange({ .open(id: $0, path: path, flags: [.read], attributes: FileAttributes()) }, priority: priority) {
        case .handle(_, let opened):
            file = opened
        case .status(_, let code, let message, _) where code != .ok:
            throw SFTPError.status(code: code, message: message)
        default:
            throw brokenReply()
        }
        let wanted = UInt32(clamping: max(0, length))
        let read: Result<[UInt8], SFTPError>
        switch try exchange({ .read(id: $0, handle: file, offset: 0, length: wanted) }, priority: priority) {
        case .data(_, let data):
            read = .success(data)
        case .status(_, .endOfFile, _, _):
            read = .success([])
        case .status(_, let code, let message, _) where code != .ok:
            read = .failure(.status(code: code, message: message))
        default:
            throw brokenReply()
        }
        do {
            try expectSuccess({ .close(id: $0, handle: file) }, priority: priority)
        } catch SFTPError.status {
            // A file opened only to read loses nothing if the server will not close it.
        }
        return try read.get()
    }

    /// Sets the attributes given, and only those, of a path, following symbolic links.
    ///
    /// - Throws: `SFTPError.status` if the server refuses, or another error if the conversation breaks.
    public func setAttributes(_ attributes: FileAttributes, of path: [UInt8], priority: RequestPriority = .interactive) throws {
        try expectSuccess({ .setStat(id: $0, path: path, attributes: attributes) }, priority: priority)
    }

    /// Tells whether the server announced an extension with this name and version.
    public func supports(_ name: String, version: String) -> Bool {
        extensions.contains { $0.name == Array(name.utf8) && $0.data == Array(version.utf8) }
    }

    /// Tells whether the server announces what OpenSSH does since long before it says its limits.
    private var looksLikeOpenSSH: Bool {
        supports("posix-rename@openssh.com", version: "1") && supports("fstatvfs@openssh.com", version: "2")
    }

    /// Asks the server for its limits, if it announced `limits@openssh.com`; otherwise, or if it refuses, the standard ones
    /// for an OpenSSH of before that, and the cautious ones for any other.
    ///
    /// - Throws: `SFTPError.unexpectedResponse` if the answer is cut short, or another error if the conversation breaks.
    public func limits(giveUp: GiveUp? = nil) throws -> SFTPLimits {
        let unsaid = looksLikeOpenSSH ? SFTPLimits.standard : .cautious
        guard supports("limits@openssh.com", version: "1") else {
            return unsaid
        }
        switch try exchange({ .limits(id: $0) }, priority: .control, giveUp: giveUp) {
        case .extendedReply(_, let data):
            var reader = ByteReader(data)
            guard let _ = try? reader.readUInt64(),
                  let readLength = try? reader.readUInt64(),
                  let writeLength = try? reader.readUInt64(),
                  let openHandles = try? reader.readUInt64() else {
                throw brokenReply()
            }
            return SFTPLimits(readLength: readLength, writeLength: writeLength, openHandles: openHandles)
        case .status(_, let code, _, _) where code != .ok:
            return unsaid
        default:
            throw brokenReply()
        }
    }

    /// Closes the connection to the server.
    public func close() {
        core.close()
    }

    // A CLOSE nobody waits for any more is still sent, or the handle would stay open until the end.
    private func closeHandle(_ handle: [UInt8], priority: RequestPriority = .interactive, giveUp: GiveUp?) throws {
        try expectSuccess({ .close(id: $0, handle: handle) }, priority: priority, giveUp: giveUp, dropping: false)
    }

    // Sends one request and waits for its response. The session's thread has already checked that
    // the reply is of a kind that can answer it; anything else closed the connection.
    private func exchange(
        _ makeRequest: (UInt32) -> Request, priority: RequestPriority = .interactive, giveUp: GiveUp? = nil, dropping: Bool = true
    ) throws -> Response {
        try core.exchange(makeRequest, priority: priority, giveUp: giveUp, dropping: dropping)
    }

    // Sends a request whose only answer is a STATUS, and returns when it says OK.
    private func expectSuccess(
        _ makeRequest: (UInt32) -> Request, priority: RequestPriority = .interactive, giveUp: GiveUp? = nil, dropping: Bool = true
    ) throws {
        switch try exchange(makeRequest, priority: priority, giveUp: giveUp, dropping: dropping) {
        case .status(_, let code, let message, _):
            guard code == .ok else {
                throw SFTPError.status(code: code, message: message)
            }
        default:
            throw brokenReply()
        }
    }

    // Closes the connection and returns the error for a reply of the wrong kind. The session's thread
    // already refuses a reply whose kind or code its request does not allow (`Request.allows`), so the
    // `default` branches that end here are a second barrier; only a reply of the right kind that is
    // still wrong, such as REALPATH with two names, gets here first.
    private func brokenReply() -> SFTPError {
        core.close()
        return .unexpectedResponse
    }
}

/// The state the session shares with its loop's thread: the requests and who waits for each reply.
private final class SessionCore: PacketLoopDelegate, @unchecked Sendable {
    private enum Delivery {
        case waiter(Latch<Result<Response, any Error>>)
        case inbox(ReplyInbox, tag: UInt64)
    }

    private enum Phase {
        case handshaking(initSent: Bool)
        case open
        case ended
    }

    private let loop: any PacketLoop
    // Guards everything below.
    private let lock = NSLock()
    private var scheduler = RequestScheduler<Delivery>()
    private var phase = Phase.handshaking(initSent: false)
    private let greeting = Latch<Result<(version: UInt32, extensions: [ExtensionPair]), any Error>>()

    init(loop: any PacketLoop) {
        self.loop = loop
    }

    var nextID: UInt32 {
        get { lock.withLock { scheduler.nextID } }
        set { lock.withLock { scheduler.nextID = newValue } }
    }

    // Starts the loop and waits for the VERSION.
    func handshake() throws -> [ExtensionPair] {
        loop.start(self)
        guard let greeting = greeting.wait(until: nil) else {
            throw SFTPError.connectionClosed
        }
        let (version, extensions) = try greeting.get()
        guard version == SFTPSession.protocolVersion else {
            throw SFTPError.unsupportedVersion(version)
        }
        return extensions
    }

    // Sends a request and waits for its reply, or until `giveUp` says so: the request is then abandoned or, without
    // `dropping`, left to be sent with nobody waiting for it.
    func exchange(_ makeRequest: (UInt32) -> Request, priority: RequestPriority, giveUp: GiveUp?, dropping: Bool) throws -> Response {
        let latch = Latch<Result<Response, any Error>>()
        guard enqueue(makeRequest, priority: priority, delivery: .waiter(latch)) else {
            throw TransportError.closed
        }
        if let giveUp {
            while true {
                if let result = latch.wait(until: Date().addingTimeInterval(SFTPSession.giveUpPoll)) {
                    return try result.get()
                }
                // A request no longer there has just been answered, and its reply is on its way to the latch: it is taken,
                // or what an OPEN opened would be known to nobody.
                if giveUp(), !dropping || abandon(latch) {
                    throw SFTPError.gaveUp
                }
            }
        }
        guard let result = latch.wait(until: nil) else {
            throw SFTPError.connectionClosed
        }
        return try result.get()
    }

    // Abandons the request whose reply a latch waits for, and tells whether it was still there.
    private func abandon(_ latch: Latch<Result<Response, any Error>>) -> Bool {
        lock.withLock {
            scheduler.abandon { delivery in
                if case .waiter(let waiting) = delivery {
                    return waiting === latch
                }
                return false
            }
        }
    }

    func send(_ makeRequest: (UInt32) -> Request, priority: RequestPriority, to inbox: ReplyInbox, tag: UInt64) {
        guard enqueue(makeRequest, priority: priority, delivery: .inbox(inbox, tag: tag)) else {
            inbox.add(Reply(tag: tag, result: .failure(TransportError.closed)))
            return
        }
    }

    func abandon(_ inbox: ReplyInbox, where matches: (UInt64) -> Bool) -> Bool {
        lock.withLock {
            scheduler.abandon { delivery in
                if case .inbox(let target, let tag) = delivery {
                    return target === inbox && matches(tag)
                }
                return false
            }
        }
    }

    func close() {
        loop.close()
    }

    // Queues a request and wakes the loop; returns false once the conversation has ended.
    private func enqueue(_ makeRequest: (UInt32) -> Request, priority: RequestPriority, delivery: Delivery) -> Bool {
        let queued = lock.withLock {
            guard case .open = phase else {
                return false
            }
            _ = scheduler.enqueue(makeRequest, priority: priority, token: delivery)
            return true
        }
        if queued {
            loop.wake()
        }
        return queued
    }

    func nextPacket() -> [UInt8]? {
        lock.withLock {
            switch phase {
            case .handshaking(initSent: false):
                phase = .handshaking(initSent: true)
                return Request.initialize(version: SFTPSession.protocolVersion).encoded()
            case .handshaking(initSent: true), .ended:
                return nil
            case .open:
                return scheduler.nextPacket(now: .now())
            }
        }
    }

    func received(_ packet: [UInt8]) throws {
        let response = try Response(decoding: packet)
        lock.lock()
        switch phase {
        case .handshaking:
            guard case .version(let version, let extensions) = response else {
                lock.unlock()
                throw SFTPError.unexpectedResponse
            }
            phase = .open
            lock.unlock()
            greeting.set(.success((version, extensions)))
        case .open:
            let matched: (token: Delivery, response: Response)?
            do {
                matched = try scheduler.received(response, now: .now())
            } catch {
                lock.unlock()
                throw error
            }
            lock.unlock()
            if let matched {
                deliver(.success(matched.response), to: matched.token)
            }
        case .ended:
            lock.unlock()
        }
    }

    func loopEnded(_ error: (any Error)?) {
        let failure = error ?? SFTPError.connectionClosed
        let (wasHandshaking, pending): (Bool, [Delivery]) = lock.withLock {
            var wasHandshaking = false
            switch phase {
            case .ended:
                return (false, [])
            case .handshaking:
                wasHandshaking = true
            case .open:
                break
            }
            phase = .ended
            return (wasHandshaking, scheduler.drainAll())
        }
        if wasHandshaking {
            greeting.set(.failure(failure))
        }
        for delivery in pending {
            deliver(.failure(failure), to: delivery)
        }
    }

    // Wakes whoever waits; it never runs their code on the loop's thread.
    private func deliver(_ result: Result<Response, any Error>, to delivery: Delivery) {
        switch delivery {
        case .waiter(let latch):
            latch.set(result)
        case .inbox(let inbox, let tag):
            inbox.add(Reply(tag: tag, result: result))
        }
    }
}
