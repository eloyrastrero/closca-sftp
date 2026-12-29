// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
import os
@testable import Core

@Suite("Process transport", .timeLimit(.minutes(10)), .onOwnThreads)
struct ProcessTransportTests {
    private func launch(
        _ path: String,
        _ arguments: [String] = [],
        environment: [String: String]? = nil,
        onErrorLine: (@Sendable ([UInt8]) -> Void)? = nil
    ) throws -> ProcessTransport {
        let transport = try ProcessTransport(
            executableURL: URL(fileURLWithPath: path),
            arguments: arguments,
            environment: environment,
            onErrorLine: onErrorLine
        )
        endIfStuck(transport.process)
        return transport
    }

    private func shell(
        _ script: String,
        environment: [String: String]? = nil,
        onErrorLine: (@Sendable ([UInt8]) -> Void)? = nil
    ) throws -> ProcessTransport {
        try launch("/bin/sh", ["-c", script], environment: environment, onErrorLine: onErrorLine)
    }

    // A program that ends at once and leaves a child that keeps the error output open, after writing there which one it is.
    private static func endsBeforeChild(status: Int) -> String {
        "(exec sleep 300) >/dev/null </dev/null & echo $! >&2; exit \(status)"
    }

    private func child(in lines: LineLog) throws -> Int32 {
        try #require(waitUntil { !lines.all.isEmpty })
        return try #require(Int32(String(decoding: lines.all[0], as: UTF8.self)))
    }

    @Test("Receives back the packet a process echoes")
    func echoesPacket() throws {
        let transport = try launch("/bin/cat")
        defer { transport.close() }

        try transport.send([0x01, 0x02, 0x03])

        #expect(try transport.receive() == [0x01, 0x02, 0x03])
    }

    @Test("Exchanges INIT and VERSION with the real sftp-server")
    func talksToSFTPServer() throws {
        let transport = try launch("/usr/libexec/sftp-server")
        defer { transport.close() }

        try transport.send(Request.initialize(version: 3).encoded())
        let packet = try #require(try transport.receive())

        guard case .version(let version, _) = try Response(decoding: packet) else {
            Issue.record("Expected VERSION, got another response")
            return
        }
        #expect(version == 3)
    }

    @Test("Returns packets that arrive together one at a time")
    func receivesPacketsThatArriveTogether() throws {
        let transport = try shell(#"printf '\000\000\000\001\101\000\000\000\001\102'"#)
        defer { transport.close() }

        #expect(try transport.receive() == [0x41])
        #expect(try transport.receive() == [0x42])
        #expect(try transport.receive() == nil)
    }

    @Test("Waits for the rest of a packet that arrives in two writes")
    func receivesPacketSplitAcrossWrites() throws {
        let transport = try shell(#"printf '\000\000\000\002\101'; sleep 0.2; printf '\102'"#)
        defer { transport.close() }

        #expect(try transport.receive() == [0x41, 0x42])
    }

    @Test("Returns nil when the process ends without sending anything")
    func receivesNilAtEndOfStream() throws {
        let transport = try launch("/usr/bin/true")
        defer { transport.close() }

        #expect(try transport.receive() == nil)
        #expect(try transport.receive() == nil)
    }

    @Test("Receives a packet of the maximum size, which arrives in many chunks")
    func receivesLargestPacket() throws {
        let transport = try shell(#"printf '\000\004\000\000'; head -c 262144 /dev/zero"#)
        defer { transport.close() }

        let packet = try #require(try transport.receive())

        #expect(packet == [UInt8](repeating: 0x00, count: 262_144))
    }

    @Test("Sends a packet larger than the pipe buffer")
    func sendsLargestPacket() throws {
        let transport = try shell(#"head -c 262148 >/dev/null; printf '\000\000\000\001\052'"#)
        defer { transport.close() }

        try transport.send([UInt8](repeating: 0x41, count: 262_144))

        #expect(try transport.receive() == [0x2A])
    }

    @Test("Passes arguments to the process as they are, without a shell")
    func passesArgumentsWithoutShell() throws {
        let transport = try launch("/usr/bin/printf", [#"\000\000\000\005%s"#, "$HOME"])
        defer { transport.close() }

        #expect(try transport.receive() == Array("$HOME".utf8))
    }

    @Test("Throws when the executable does not exist")
    func missingExecutableThrows() {
        #expect(throws: CocoaError.self) {
            try launch("/nonexistent/sftp-server")
        }
    }

    @Test("Throws for an executable that is not a file, instead of dying")
    func nonFileExecutableThrows() throws {
        let url = try #require(URL(string: "https://example.invalid/sftp-server"))

        #expect(throws: TransportError.notAFileURL) {
            try ProcessTransport(executableURL: url)
        }
    }

    @Test("Leaves no descriptors open when the launch fails")
    func failedLaunchReleasesDescriptors() {
        let pipes = HighPipes(block: 0)

        for _ in 0..<200 {
            _ = try? ProcessTransport(
                executableURL: URL(fileURLWithPath: "/nonexistent/sftp-server"),
                arguments: [],
                makePipe: pipes.make
            )
        }

        #expect(pipes.count == 400)
        #expect(pipes.allClosed)
    }

    @Test("Leaves no descriptors open when its second pipe cannot be created")
    func failedSecondPipeReleasesFirst() {
        let pipes = HighPipes(block: 1)

        for _ in 0..<200 {
            var calls = 0
            _ = try? ProcessTransport(executableURL: URL(fileURLWithPath: "/bin/cat"), arguments: []) {
                calls += 1
                guard calls == 1 else {
                    throw TransportError.systemCallFailed(errno: EMFILE)
                }
                return try pipes.make()
            }
        }

        #expect(pipes.count == 200)
        #expect(pipes.allClosed)
    }

    @Test("Reports that its pipes could not be created")
    func failedPipeThrows() {
        #expect(throws: TransportError.systemCallFailed(errno: EMFILE)) {
            try ProcessTransport(executableURL: URL(fileURLWithPath: "/bin/cat"), arguments: []) {
                throw TransportError.systemCallFailed(errno: EMFILE)
            }
        }
    }

    @Test("Drops a real connection when the server answers another request")
    func dropsRealConnectionOnWrongID() throws {
        let version = #"\000\000\000\005\002\000\000\000\003"#
        let nameForRequestSeven = #"\000\000\000\026\150\000\000\000\007\000\000\000\001\000\000\000\001\057\000\000\000\000\000\000\000\000"#
        // INIT is 9 bytes and REALPATH of "." 14: the answer for another request comes after the request,
        // and not before the session has asked anything.
        let transport = try shell("printf '\(version)'; head -c 23 >/dev/null; printf '\(nameForRequestSeven)'; exec cat >/dev/null")
        let session = try SFTPSession(transport: transport)

        #expect(throws: SFTPError.unknownID(7)) {
            try session.realPath([0x2E])
        }
        #expect(waitForExit(of: transport.process))
    }

    @Test("Reports a process that ends in the middle of a packet")
    func endOfStreamInsidePacketThrows() throws {
        let transport = try shell(#"printf '\000\000\000\005\101'"#)
        defer { transport.close() }

        #expect(throws: TransportError.endedMidPacket) {
            try transport.receive()
        }
    }

    @Test("Reports a process that ends in the middle of a length")
    func endOfStreamInsideLengthThrows() throws {
        let transport = try shell(#"printf '\000\000'"#)
        defer { transport.close() }

        #expect(throws: TransportError.endedMidPacket) {
            try transport.receive()
        }
    }

    @Test("Throws instead of dying when it sends to a process that has ended")
    func sendToEndedProcessThrows() throws {
        let transport = try launch("/usr/bin/true")
        defer { transport.close() }
        transport.process.waitUntilExit()

        // While another test launches a program, that program holds a copy of every descriptor for a moment, and a first
        // write may still find a reader: it is tried again for a while. Dying instead of throwing ends this process at once.
        var thrown: (any Error)?
        let deadline = Date().addingTimeInterval(patience)
        while thrown == nil, Date() < deadline {
            do {
                try transport.send([0x01])
                usleep(10_000)
            } catch {
                thrown = error
            }
        }
        #expect(thrown as? TransportError == .closed)
    }

    @Test("Refuses to send after it is closed")
    func sendAfterCloseThrows() throws {
        let transport = try launch("/bin/cat")
        transport.close()

        #expect(throws: TransportError.closed) {
            try transport.send([0x01])
        }
    }

    @Test("Refuses to receive after it is closed")
    func receiveAfterCloseThrows() throws {
        let transport = try launch("/bin/cat")
        transport.close()

        #expect(throws: TransportError.closed) {
            try transport.receive()
        }
    }

    @Test("Can be closed twice")
    func closesTwice() throws {
        let transport = try launch("/bin/cat")
        transport.close()
        transport.close()

        #expect(waitForExit(of: transport.process))
    }

    @Test("Ends a process that ignores the end of its input when it is closed")
    func closeEndsStubbornProcess() throws {
        let transport = try launch("/bin/sleep", ["300"])

        transport.close()

        #expect(waitForExit(of: transport.process))
    }

    @Test("Ends what the process launched with it when it is closed, as ssh with its helper")
    func closeEndsGroup() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("transport-group-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let child = folder.appendingPathComponent("child")
        let transport = try shell("/bin/sleep 300 </dev/null >/dev/null & echo $! > \(FakeSSH.quoted(child.path)); wait")
        try #require(waitUntil { (try? String(contentsOf: child, encoding: .utf8))?.hasSuffix("\n") == true })
        let sleeper = try #require(Int32(try String(contentsOf: child, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        defer { kill(sleeper, SIGKILL) }

        transport.close()

        #expect(waitForExit(of: transport.process))
        #expect(FakeSSH.waitForEnd(of: sleeper))
    }

    @Test("Closes itself after a framing error, because the stream is out of sync")
    func framingErrorClosesTransport() throws {
        let transport = try shell(#"printf '\000\000\000\000'; exec sleep 300"#)
        defer { transport.close() }

        #expect(throws: DecodeError.emptyPacket) {
            try transport.receive()
        }
        #expect(waitForExit(of: transport.process))
        #expect(throws: TransportError.closed) {
            try transport.send([0x01])
        }
    }

    @Test("Gives the process the environment it is told")
    func givesEnvironment() throws {
        let transport = try shell(#"printf "\000\000\000\007%s" "$PROBE""#, environment: ["PROBE": "abcdefg"])
        defer { transport.close() }

        #expect(try transport.receive() == Array("abcdefg".utf8))
    }

    @Test("Replaces the whole environment")
    func replacesEnvironment() throws {
        let transport = try shell(#"printf "\000\000\000\001%s" "${HOME:-x}""#, environment: ["PROBE": "1"])
        defer { transport.close() }

        #expect(try transport.receive() == Array("x".utf8))
    }

    @Test("Inherits the environment when none is given")
    func inheritsEnvironment() throws {
        let transport = try shell(#"printf "\000\000\000\001%s" "${HOME:-x}""#)
        defer { transport.close() }

        #expect(try transport.receive() == Array("/".utf8))
    }

    @Test("Delivers each line the process writes to standard error")
    func deliversErrorLines() throws {
        let lines = LineLog()
        let transport = try shell(#"echo one >&2; printf 'two\r\n' >&2"#, onErrorLine: { lines.add($0) })
        defer { transport.close() }

        #expect(comingBack { transport.waitForExit(upTo: 3_600) } == .exited(0))

        #expect(lines.all == [Array("one".utf8), Array("two".utf8)])
    }

    @Test("Tells once how the process ended, after its last line, from a thread of its own")
    func tellsExitAfterLastLine() throws {
        let lines = LineLog()
        let told = Latch<(exit: ProcessExit, lines: Int, isMain: Bool)>()
        // The last line comes a second after the process has ended, from a child that keeps the error output.
        let script = #"echo one >&2; (sleep 1; printf 'two' >&2) >/dev/null </dev/null & exit 4"#
        let transport = try shell(script, onErrorLine: { lines.add($0) })
        defer { transport.close() }

        transport.onExit(lastLineWait: 30) { exit in
            told.set((exit, lines.all.count, Thread.isMainThread))
        }

        let seen = try #require(told.wait(until: Date().addingTimeInterval(patience)))
        #expect(seen.exit == .exited(4))
        #expect(seen.lines == 2)
        #expect(!seen.isMain)
    }

    @Test("Waits for the last line only as long as it is told to")
    func tellsExitWithoutLastLine() throws {
        let told = Latch<Date>()
        let lines = LineLog()
        let transport = try shell(Self.endsBeforeChild(status: 4), onErrorLine: { lines.add($0) })
        defer { transport.close() }
        #expect(transport.handle.waitForExit(upTo: patience) == .exited(4))
        let child = try child(in: lines)
        defer { kill(child, SIGKILL) }
        let start = Date()

        transport.onExit(lastLineWait: 0.5) { _ in told.set(Date()) }

        let when = try #require(told.wait(until: start.addingTimeInterval(patience)))
        #expect(when.timeIntervalSince(start) >= 0.4)
        #expect(FakeSSH.isRunning(child))
    }

    @Test("Tells how the process ended even when it had ended before being asked")
    func tellsExitThatAlreadyHappened() throws {
        let transport = try shell("exit 6")
        defer { transport.close() }
        #expect(transport.waitForExit(upTo: patience) == .exited(6))
        let told = Latch<ProcessExit>()

        transport.onExit(lastLineWait: 2) { told.set($0) }

        #expect(told.wait(until: Date().addingTimeInterval(patience)) == .exited(6))
    }

    @Test("Delivers a last line that has no line feed")
    func deliversUnfinishedLastLine() throws {
        let lines = LineLog()
        let transport = try shell("printf tail >&2", onErrorLine: { lines.add($0) })
        defer { transport.close() }

        #expect(transport.waitForExit(upTo: patience) == .exited(0))
        #expect(lines.all == [Array("tail".utf8)])
    }

    @Test("Keeps reading standard error while it waits for a packet")
    func readsErrorsWhileReceiving() throws {
        let lines = LineLog()
        let transport = try shell(
            #"head -c 1000000 /dev/zero >&2; printf "\000\000\000\001A""#,
            onErrorLine: { lines.add($0) }
        )
        defer { transport.close() }

        #expect(try transport.receive() == [0x41])
        #expect(transport.waitForExit(upTo: patience) == .exited(0))
        #expect(lines.all.allSatisfy { $0.count <= 64 * 1024 })
        #expect(lines.all.reduce(0) { $0 + $1.count } == 1_000_000)
    }

    @Test("Reports the exit status of the process")
    func reportsExitStatus() throws {
        let transport = try shell("exit 7")
        defer { transport.close() }

        #expect(transport.waitForExit(upTo: patience) == .exited(7))
    }

    @Test("Reports the signal that ended the process")
    func reportsSignal() throws {
        let transport = try shell("kill -9 $$")
        defer { transport.close() }

        #expect(transport.waitForExit(upTo: patience) == .signaled(SIGKILL))
    }

    @Test("Stops waiting for a process that does not end")
    func stopsWaiting() throws {
        let transport = try launch("/bin/sleep", ["300"])
        defer { transport.close() }

        #expect(transport.waitForExit(upTo: 0.2) == nil)

        #expect(transport.process.isRunning)
    }

    @Test("Kills a process that ignores the request to end")
    func killsProcessThatIgnoresRequest() throws {
        // A close that waited for the process would never find it running.
        let closedWithoutWaiting = try holdsOnce {
            let transport = try shell(#"trap "" TERM; printf "\000\000\000\001A"; exec sleep 300"#)
            #expect(try transport.receive() == [0x41])
            let start = Date()

            transport.close()
            let outlivedClose = transport.process.isRunning

            #expect(transport.waitForExit(upTo: patience) == .signaled(SIGKILL))
            #expect(Date().timeIntervalSince(start) >= ProcessHandle.killDelay - 0.1)
            return outlivedClose
        }
        #expect(closedWithoutWaiting)
    }

    @Test("Kills a process that ignores the request to end while the background queue is busy")
    func killsProcessWithBusyBackgroundQueue() throws {
        let transport = try shell(#"trap "" TERM; printf "\000\000\000\001A"; exec sleep 300"#)
        #expect(try transport.receive() == [0x41])
        let background = BusyBackgroundQueue()
        defer { background.release() }

        transport.close()

        #expect(transport.waitForExit(upTo: patience) == .signaled(SIGKILL))
        #expect(background.isBusy)
    }

    @Test("Ends the process from another thread while a receive is waiting")
    func endsProcessFromAnotherThread() throws {
        let transport = try launch("/bin/cat")
        defer { transport.close() }
        let handle = transport.handle
        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: 0.2)
            handle.terminateAndWait()
        }

        #expect(try transport.receive() == nil)
        #expect(transport.waitForExit(upTo: patience) == .signaled(SIGTERM))
    }

    @Test("Waits for the error output only as long as it is told, when a grandchild keeps it open")
    func doesNotWaitForGrandchild() throws {
        let lines = LineLog()
        let transport = try shell(Self.endsBeforeChild(status: 3), onErrorLine: { lines.add($0) })
        defer { transport.close() }
        #expect(transport.handle.waitForExit(upTo: patience) == .exited(3))
        let child = try child(in: lines)
        defer { kill(child, SIGKILL) }
        let start = Date()

        #expect(comingBack { transport.waitForExit(upTo: 1) } == .exited(3))

        #expect(Date().timeIntervalSince(start) > 0.8)
        #expect(FakeSSH.isRunning(child))
    }

    @Test("Leaves no descriptors open when the launch fails, with three pipes")
    func failedLaunchReleasesThreePipes() {
        let pipes = HighPipes(block: 2)

        for _ in 0..<200 {
            _ = try? ProcessTransport(
                executableURL: URL(fileURLWithPath: "/nonexistent/sftp-server"),
                arguments: [],
                onErrorLine: { _ in },
                makePipe: pipes.make
            )
        }

        #expect(pipes.count == 600)
        #expect(pipes.allClosed)
    }

    @Test("Leaves no descriptors open when its third pipe cannot be created")
    func failedThirdPipeReleasesOthers() {
        let pipes = HighPipes(block: 3)

        for _ in 0..<200 {
            var calls = 0
            _ = try? ProcessTransport(
                executableURL: URL(fileURLWithPath: "/bin/cat"),
                arguments: [],
                onErrorLine: { _ in }
            ) {
                calls += 1
                guard calls <= 2 else {
                    throw TransportError.systemCallFailed(errno: EMFILE)
                }
                return try pipes.make()
            }
        }

        #expect(pipes.count == 400)
        #expect(pipes.allClosed)
    }

    @Test("Leaves no descriptors open once the error output has ended")
    func endedErrorOutputReleasesDescriptor() throws {
        let pipes = HighPipes(block: 4)

        for _ in 0..<200 {
            let transport = try ProcessTransport(
                executableURL: URL(fileURLWithPath: "/usr/bin/true"),
                arguments: [],
                onErrorLine: { _ in },
                makePipe: pipes.make
            )
            endIfStuck(transport.process)
            let exit = comingBack { transport.waitForExit(upTo: 3_600) }
            transport.close()
            try #require(exit == .exited(0))
        }

        #expect(pipes.count == 600)
        #expect(pipes.allClosed)
    }
    // MARK: - A configuration to read from the error output

    private static let configuration = Array("User \"EMPRESA\\\\ana\"\n".utf8)

    private func configured(
        _ script: String,
        program: String = "/bin/sh",
        pipes: HighPipes? = nil,
        makeChannel: (([UInt8]) throws -> PipeIO.PipeEnds)? = nil,
        onErrorLine: (@Sendable ([UInt8]) -> Void)?
    ) throws -> ProcessTransport {
        let transport = try ProcessTransport(
            executableURL: URL(fileURLWithPath: program),
            arguments: ["-c", script],
            configuration: Self.configuration,
            onErrorLine: onErrorLine,
            makePipe: { try pipes?.make() ?? PipeIO.makePipe() },
            makeChannel: { try makeChannel?($0) ?? pipes?.makeChannel(holding: $0) ?? PipeIO.makeChannel(holding: $0) }
        )
        endIfStuck(transport.process)
        return transport
    }

    @Test("Gives the process its configuration to read, and hands over whole every line it writes after, and none of the configuration")
    func givesConfiguration() throws {
        let log = LineLog()
        let transport = try configured(
            #"text=$(cat /dev/fd/2); i=0; while [ $i -lt 3000 ]; do echo "line $i of the errors" >&2; i=$((i+1)); done; printf '%s' "$text" >&2; printf ' last' >&2; kill -9 $$"#,
            onErrorLine: { log.add($0) }
        )
        defer { transport.close() }

        #expect(transport.waitForExit(upTo: patience) == .signaled(9))

        #expect(log.all == (0..<3000).map { Array("line \($0) of the errors".utf8) } + [Self.configuration.dropLast() + Array(" last".utf8)])
    }

    @Test("Hands over the lines of a process that ends without reading its configuration, and none of the configuration")
    func handsOverWithoutReading() throws {
        let log = LineLog()
        let transport = try configured("echo one >&2; printf two >&2; exit 255", onErrorLine: { log.add($0) })
        defer { transport.close() }

        #expect(transport.waitForExit(upTo: patience) == .exited(255))

        #expect(log.all == [Array("one".utf8), Array("two".utf8)])
    }

    @Test("Gives the process its configuration when nobody wants its error lines")
    func givesConfigurationWithoutLines() throws {
        let transport = try configured(#"cat /dev/fd/2 > /dev/null && echo x >&2 && printf '\000\000\000\001*'"#, onErrorLine: nil)
        defer { transport.close() }

        #expect(try transport.receive() == [0x2A])
    }

    @Test("Launches nothing when the configuration cannot be given, and leaves no descriptors open")
    func launchesNothingWithoutConfiguration() throws {
        let pipes = HighPipes(block: 8)
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("launched-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }

        #expect(throws: TransportError.systemCallFailed(errno: ENOBUFS)) {
            try configured(
                "touch '\(marker.path)'", pipes: pipes,
                makeChannel: { _ in throw TransportError.systemCallFailed(errno: ENOBUFS) }, onErrorLine: { _ in }
            )
        }

        #expect(pipes.count == 2)
        #expect(pipes.allClosed)
        #expect(!exists(marker.path))
    }

    @Test("Leaves no descriptors of the configuration open when the launch fails, when the process ends and when it is ended")
    func releasesConfigurationDescriptors() throws {
        let pipes = HighPipes(block: 9)

        _ = try? configured("", program: "/nonexistent/ssh", pipes: pipes, onErrorLine: { _ in })
        #expect(pipes.count == 3)
        #expect(pipes.allClosed)

        let ending = try configured("cat /dev/fd/2 > /dev/null", pipes: pipes, onErrorLine: { _ in })
        #expect(ending.waitForExit(upTo: patience) == .exited(0))
        ending.close()
        #expect(pipes.allClosed)

        let ended = try configured("exec sleep 300", pipes: pipes, onErrorLine: { _ in })
        ended.close()
        ended.handle.terminateAndWait()
        #expect(pipes.count == 9)
        #expect(pipes.allClosed)
    }
}

private final class LineLog: Sendable {
    private let lines = OSAllocatedUnfairLock<[[UInt8]]>(initialState: [])

    func add(_ line: [UInt8]) {
        lines.withLock { $0.append(line) }
    }

    var all: [[UInt8]] {
        lines.withLock { $0 }
    }
}

private func waitForExit(of process: Process, seconds: TimeInterval = patience) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while process.isRunning && Date() < deadline {
        usleep(10_000)
    }
    return !process.isRunning
}
