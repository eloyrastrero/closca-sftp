// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Test("Writes everything when the pipe takes a few bytes at a time")
func writesAllAfterPartialWrites() throws {
    var written: [UInt8] = []

    try PipeIO.writeAll([1, 2, 3, 4, 5, 6, 7], to: 99) { _, pointer, count in
        let accepted = min(count, 3)
        written += UnsafeRawBufferPointer(start: pointer, count: accepted)
        return accepted
    }

    #expect(written == [1, 2, 3, 4, 5, 6, 7])
}

@Test("Writes again after an interruption")
func writesAgainAfterInterruption() throws {
    var written: [UInt8] = []
    var calls = 0

    try PipeIO.writeAll([1, 2, 3], to: 99) { _, pointer, count in
        calls += 1
        if calls == 1 {
            errno = EINTR
            return -1
        }
        written += UnsafeRawBufferPointer(start: pointer, count: count)
        return count
    }

    #expect(written == [1, 2, 3])
}

@Test("Reports a pipe with no reader as closed")
func writeToBrokenPipeThrowsClosed() {
    #expect(throws: TransportError.closed) {
        try PipeIO.writeAll([1, 2, 3], to: 99) { _, _, _ in
            errno = EPIPE
            return -1
        }
    }
}

@Test("Reports any other write failure with its error number")
func writeFailureThrowsErrorNumber() {
    #expect(throws: TransportError.systemCallFailed(errno: EIO)) {
        try PipeIO.writeAll([1, 2, 3], to: 99) { _, _, _ in
            errno = EIO
            return -1
        }
    }
}

@Test("Fails instead of spinning when the pipe takes nothing")
func writeThatTakesNothingThrows() {
    #expect(throws: TransportError.closed) {
        try PipeIO.writeAll([1, 2, 3], to: 99) { _, _, _ in 0 }
    }
}

@Test("Writes nothing for an empty buffer")
func writesNothingForEmptyBuffer() throws {
    var calls = 0
    try PipeIO.writeAll([], to: 99) { _, _, _ in
        calls += 1
        return 0
    }
    #expect(calls == 0)
}

@Test("Reads the bytes that are available, never asking for more than fit")
func readsAvailableBytes() throws {
    var requested = 0

    let bytes = try PipeIO.readChunk(from: 99, upTo: 8) { _, pointer, capacity in
        requested = capacity
        let source: [UInt8] = [0x41, 0x42, 0x43]
        source.withUnsafeBytes { pointer?.copyMemory(from: $0.baseAddress!, byteCount: 3) }
        return 3
    }

    #expect(bytes == [0x41, 0x42, 0x43])
    #expect(requested == 8)
}

@Test("Reads again after an interruption")
func readsAgainAfterInterruption() throws {
    var calls = 0

    let bytes = try PipeIO.readChunk(from: 99, upTo: 8) { _, pointer, _ in
        calls += 1
        if calls == 1 {
            errno = EINTR
            return -1
        }
        pointer?.storeBytes(of: 0x5A, as: UInt8.self)
        return 1
    }

    #expect(bytes == [0x5A])
}

@Test("Returns no bytes at the end of the stream")
func readsNothingAtEndOfStream() throws {
    let bytes = try PipeIO.readChunk(from: 99, upTo: 8) { _, _, _ in 0 }
    #expect(bytes.isEmpty)
}

@Test("Reports a read failure with its error number")
func readFailureThrowsErrorNumber() {
    #expect(throws: TransportError.systemCallFailed(errno: EBADF)) {
        try PipeIO.readChunk(from: 99, upTo: 8) { _, _, _ in
            errno = EBADF
            return -1
        }
    }
}

@Test("Returns the two ends of a new pipe")
func makesPipe() throws {
    let pipe = try PipeIO.makePipe { descriptors in
        descriptors?[0] = 7
        descriptors?[1] = 8
        return 0
    }

    #expect(pipe.readEnd == 7)
    #expect(pipe.writeEnd == 8)
}

@Test("Reports that the system has no descriptors left for a pipe")
func pipeFailureThrows() {
    #expect(throws: TransportError.systemCallFailed(errno: EMFILE)) {
        try PipeIO.makePipe { _ in
            errno = EMFILE
            return -1
        }
    }
}

// Descriptors of a socket pair with numbers no other test is given.
private func highPair(from lowest: Int32) -> PipeIO.SystemPair {
    { ends in
        guard let ends, socketpair(AF_UNIX, SOCK_STREAM, 0, ends) == 0 else {
            return -1
        }
        for index in 0..<2 {
            let high = fcntl(ends[index], F_DUPFD, lowest)
            close(ends[index])
            ends[index] = high
        }
        return 0
    }
}

private func areClosed(from lowest: Int32) -> Bool {
    (lowest..<lowest + 10).allSatisfy { fcntl($0, F_GETFD) == -1 }
}

@Test("Gives a process bytes to read to their end, and reads only what the process writes, over one channel")
func makesChannel() throws {
    let channel = try PipeIO.makeChannel(holding: Array("given".utf8))
    defer { close(channel.readEnd) }

    #expect(fcntl(channel.readEnd, F_GETFD) & FD_CLOEXEC != 0)
    #expect(fcntl(channel.writeEnd, F_GETFD) & FD_CLOEXEC != 0)
    #expect(fcntl(channel.readEnd, F_GETFL) & O_NONBLOCK == 0)
    #expect(fcntl(channel.writeEnd, F_SETFL, O_NONBLOCK) == 0)
    #expect(try PipeIO.readChunk(from: channel.writeEnd, upTo: 100) == Array("given".utf8))
    #expect(try PipeIO.readChunk(from: channel.writeEnd, upTo: 100).isEmpty)
    try PipeIO.writeAll(Array("written".utf8), to: channel.writeEnd)
    close(channel.writeEnd)
    #expect(try PipeIO.readChunk(from: channel.readEnd, upTo: 100) == Array("written".utf8))
    #expect(try PipeIO.readChunk(from: channel.readEnd, upTo: 100).isEmpty)
}

@Test("Reports that the system has no descriptors left for a channel")
func channelFailureThrows() {
    #expect(throws: TransportError.systemCallFailed(errno: EMFILE)) {
        try PipeIO.makeChannel(holding: [1], pair: { _ in
            errno = EMFILE
            return -1
        })
    }
}

@Test("Makes no channel, and leaves nothing open, when the bytes do not go whole", arguments: [
    (-1, EAGAIN, EAGAIN), (0, 0, ENOBUFS), (4, 0, ENOBUFS),
] as [(Int, Int32, Int32)])
func channelNotFilledThrows(sent: Int, code: Int32, reported: Int32) {
    let lowest: Int32 = 6_300 + Int32(sent + 1) * 10

    #expect(throws: TransportError.systemCallFailed(errno: reported)) {
        try PipeIO.makeChannel(holding: Array("given".utf8), pair: highPair(from: lowest), send: { _, _, _ in
            errno = code
            return sent
        })
    }

    #expect(areClosed(from: lowest))
}

@Test("Makes no channel, and leaves nothing open, when its end cannot be marked")
func channelNotEndedThrows() {
    let lowest: Int32 = 4_360

    #expect(throws: TransportError.systemCallFailed(errno: ENOTCONN)) {
        try PipeIO.makeChannel(holding: [1], pair: highPair(from: lowest), shutdown: { _ in
            errno = ENOTCONN
            return -1
        })
    }

    #expect(areClosed(from: lowest))
}

@Test("Makes no channel for more bytes than it holds, instead of waiting for somebody to read them")
func channelTooSmallThrows() {
    let lowest: Int32 = 4_380

    let failed = Latch<Bool>()
    Thread.detachNewThread {
        failed.set((try? PipeIO.makeChannel(holding: [UInt8](repeating: 1, count: 1 << 20), pair: highPair(from: lowest))) == nil)
    }

    #expect(failed.wait(until: Date().addingTimeInterval(patience)) == true)
    #expect(areClosed(from: lowest))
}
