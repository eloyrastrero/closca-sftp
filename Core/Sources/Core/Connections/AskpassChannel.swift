// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin

/// The socket between the askpass helper and the application: how messages cross it,
/// and who is allowed at the other end.
enum AskpassChannel {
    /// The longest message accepted, in bytes.
    static let maxMessageLength = 64 * 1024

    /// The longest socket path, in bytes: a socket address has room for 104, the last one a zero.
    static let maxPathLength = 103

    /// Sends a message, with its length in front as 4 bytes.
    ///
    /// - Throws: `AskpassError.emptyMessage` or `AskpassError.messageTooLarge` for a message
    ///   the other end would refuse, `AskpassError.connectionClosed` if the other end has
    ///   closed, or `AskpassError.systemCallFailed` for any other failure.
    static func send(_ message: [UInt8], to descriptor: Int32) throws {
        guard !message.isEmpty else {
            throw AskpassError.emptyMessage
        }
        guard message.count <= maxMessageLength else {
            throw AskpassError.messageTooLarge
        }
        // Without this, writing to an end that has closed kills this program with SIGPIPE.
        // If the other end has closed already, the system refuses the setting itself with
        // EINVAL, and writing then would be exactly the write that kills.
        guard fcntl(descriptor, F_SETNOSIGPIPE, 1) == 0 else {
            let code = errno
            throw code == EINVAL ? AskpassError.connectionClosed : AskpassError.systemCallFailed(errno: code)
        }
        try translatingErrors {
            try PipeIO.writeAll(PacketFramer.frame(message), to: descriptor)
        }
    }

    /// Waits for a message and returns it without its length.
    ///
    /// The length is checked before any of the message is read.
    ///
    /// - Throws: `AskpassError.emptyMessage` or `AskpassError.messageTooLarge` for a length
    ///   that is not allowed, `AskpassError.connectionClosed` if the other end closes before
    ///   the message is complete, or `AskpassError.systemCallFailed` if a read fails.
    static func receive(from descriptor: Int32) throws -> [UInt8] {
        var reader = ByteReader(try read(4, from: descriptor))
        let length = Int(try reader.readUInt32())
        guard length > 0 else {
            throw AskpassError.emptyMessage
        }
        guard length <= maxMessageLength else {
            throw AskpassError.messageTooLarge
        }
        return try read(length, from: descriptor)
    }

    /// Tells for which `ssh` the process at the other end may be served: the main one, the one of a jump, or none.
    ///
    /// It has to belong to the same user and to be a child of the `ssh` this program launched, or of a process that was
    /// given what to become for a jump, while the chain from that one to the main `ssh` is whole: each is still the
    /// process it was given to, and a child of the one before. Once a process has ended its number names another one.
    /// Without these checks, any program of the user could connect and make the application show a real question for a
    /// password.
    ///
    /// - Parameters:
    ///   - links: The processes given what to become, in the order they were: the first is that of the last jump of the
    ///     way, a child of the main `ssh`.
    ///   - jumps: How many jumps the connection has.
    ///   - running: Returns the process that has a number now, and its parent.
    static func origin(
        peerUser: uid_t,
        peerParent: pid_t?,
        user: uid_t,
        main: pid_t,
        links: [ProcessIdentity],
        jumps: Int,
        running: (pid_t) -> (identity: ProcessIdentity, parent: pid_t)? = ProcessIdentity.running
    ) -> PromptRequest.Origin? {
        guard peerUser == user, let peerParent else {
            return nil
        }
        if peerParent == main {
            return .destination
        }
        guard let position = links.firstIndex(where: { $0.process == peerParent }) else {
            return nil
        }
        // Asked now: any of them may have ended, and its number named another.
        for index in 0...position {
            guard let now = running(links[index].process),
                  now.identity == links[index],
                  now.parent == (index == 0 ? main : links[index - 1].process)
            else {
                return nil
            }
        }
        return .jump(jumps - 1 - position)
    }

    /// Returns the user who connected to a socket, the process that used that end last and its parent, or `nil` if the
    /// system cannot tell the user.
    ///
    /// The process is not always the one that connected: another that shares its end, as a child does, takes its place
    /// once it writes. The process and its parent are `nil` if the system cannot tell them, as when that process has ended.
    static func peer(of descriptor: Int32) -> (user: uid_t, process: ProcessIdentity?, parent: pid_t?)? {
        var user: uid_t = 0
        var group: gid_t = 0
        guard getpeereid(descriptor, &user, &group) == 0 else {
            return nil
        }

        var process: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERPID, &process, &size) == 0,
              let peer = ProcessIdentity.running(process)
        else {
            return (user, nil, nil)
        }
        return (user, peer.identity, peer.parent)
    }

    /// Returns the audit token of the process that used the other end of a socket last, or `nil` if the system cannot
    /// tell it, as when that process has ended.
    ///
    /// It is whoever wrote last, not always who connected. The token names the process as it is now, with a version that
    /// changes when it runs another program: unlike its number, it cannot come to name another process.
    static func auditToken(of descriptor: Int32) -> audit_token_t? {
        var token = audit_token_t()
        var size = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0,
              size == socklen_t(MemoryLayout<audit_token_t>.size)
        else {
            return nil
        }
        return token
    }

    /// Calls the function with the address of the socket at the given path.
    ///
    /// - Throws: `AskpassError.socketPathTooLong` if the path does not fit in a socket address.
    static func withAddress<Result>(
        of path: String,
        _ body: (UnsafePointer<sockaddr>, socklen_t) throws -> Result
    ) throws -> Result {
        let bytes = Array(path.utf8)
        guard bytes.count <= maxPathLength else {
            throw AskpassError.socketPathTooLong
        }
        // The address starts as all zeros, so the path is always followed by one.
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
        }
        return try withUnsafePointer(to: &address) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic in
                try body(generic, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    // Reads exactly this many bytes, however many reads it takes.
    private static func read(_ count: Int, from descriptor: Int32) throws -> [UInt8] {
        var bytes: [UInt8] = []
        while bytes.count < count {
            let chunk = try translatingErrors {
                try PipeIO.readChunk(from: descriptor, upTo: count - bytes.count)
            }
            guard !chunk.isEmpty else {
                throw AskpassError.connectionClosed
            }
            bytes += chunk
        }
        return bytes
    }

    /// Runs what the transport knows how to do and reports its failures as errors of this channel.
    static func translatingErrors<Result>(_ body: () throws -> Result) throws -> Result {
        do {
            return try body()
        } catch TransportError.closed {
            throw AskpassError.connectionClosed
        } catch TransportError.systemCallFailed(let code) {
            throw AskpassError.systemCallFailed(errno: code)
        }
    }
}
