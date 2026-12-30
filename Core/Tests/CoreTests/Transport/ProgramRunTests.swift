// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Suite("One run of a program", .timeLimit(.minutes(10)), .onOwnThreads)
struct ProgramRunTests {
    private static let configuration = Array("User \"EMPRESA\\\\ana\"\n".utf8)

    private static func run(
        _ script: String,
        program: String = "/bin/sh",
        makeChannel: ([UInt8]) throws -> PipeIO.PipeEnds = { try PipeIO.makeChannel(holding: $0) }
    ) throws -> ProgramRun {
        try ProgramRun(
            executableURL: URL(fileURLWithPath: program), arguments: ["-c", script], environment: [:],
            configuration: configuration, makeChannel: makeChannel
        )
    }

    @Test("Gives the program its configuration to read, and keeps the lines it writes after, and none of the configuration")
    func givesConfiguration() throws {
        let run = try Self.run("/bin/cat /dev/fd/2; echo one >&2; printf last >&2; exit 255")

        let output = try run.readOutput(upTo: 1_000, until: Date().addingTimeInterval(patience))

        #expect(output == Self.configuration)
        #expect(run.handle.waitForExit(upTo: patience) == .exited(255))
        #expect(run.lines(waitingUpTo: 20) == [Array("one".utf8), Array("last".utf8)])
    }

    @Test("Launches nothing when the configuration cannot be given")
    func launchesNothingWithoutConfiguration() throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("launched-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }

        #expect(throws: TransportError.systemCallFailed(errno: ENOBUFS)) {
            try Self.run("/usr/bin/touch '\(marker.path)'") { _ in throw TransportError.systemCallFailed(errno: ENOBUFS) }
        }

        #expect(!exists(marker.path))
    }

    @Test("Leaves no descriptors of the output open when the configuration cannot be given")
    func releasesTheOutputWithoutConfiguration() throws {
        let pipes = HighPipes(block: 17)

        #expect(throws: TransportError.systemCallFailed(errno: ENOBUFS)) {
            _ = try ProgramRun(
                executableURL: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", ""], environment: [:], configuration: Self.configuration,
                makePipe: pipes.make, makeChannel: { _ in throw TransportError.systemCallFailed(errno: ENOBUFS) }
            )
        }

        #expect(pipes.count == 1)
        #expect(pipes.allClosed)
    }

    @Test("Leaves no descriptors of the configuration open when the launch fails, when the program ends and when it is ended")
    func releasesDescriptors() throws {
        let pipes = HighPipes(block: 10)

        _ = try? Self.run("", program: "/nonexistent/ssh", makeChannel: pipes.makeChannel)
        #expect(pipes.count == 1)
        #expect(pipes.allClosed)

        let ending = try Self.run("exit 0", makeChannel: pipes.makeChannel)
        #expect(ending.handle.waitForExit(upTo: patience) == .exited(0))
        #expect(pipes.allClosed)

        let ended = try Self.run("exec /bin/sleep 300", makeChannel: pipes.makeChannel)
        ended.handle.terminateAndWait()
        #expect(pipes.count == 3)
        #expect(pipes.allClosed)
    }
}
