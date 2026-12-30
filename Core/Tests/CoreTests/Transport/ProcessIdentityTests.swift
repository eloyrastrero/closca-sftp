// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Suite("Process identity", .timeLimit(.minutes(10)), .onOwnThreads)
struct ProcessIdentityTests {
    @Test("Tells the process that has a number, when it started and its parent")
    func tellsThisProcess() throws {
        let running = try #require(ProcessIdentity.running(getpid()))

        #expect(running.identity.process == getpid())
        #expect(running.parent == getppid())
        #expect(running.identity.startSeconds > 1_700_000_000)
        #expect(running.identity.startMicroseconds < 1_000_000)
    }

    @Test("Tells the same process once it has become another program")
    func staysTheSameAfterExec() throws {
        let input = try PipeIO.makePipe()
        defer { close(input.readEnd) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "read line; exec /bin/sleep 300"]
        process.standardInput = FileHandle(fileDescriptor: input.readEnd, closeOnDealloc: false)
        try process.run()
        endIfStuck(process)
        defer { process.terminate() }
        func program() -> String {
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            proc_pidpath(process.processIdentifier, &path, UInt32(path.count))
            return String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        let before = try #require(ProcessIdentity.running(process.processIdentifier))

        close(input.writeEnd)
        try #require(waitUntil { program() == "/bin/sleep" })

        #expect(ProcessIdentity.running(process.processIdentifier)?.identity == before.identity)
        #expect(before.parent == getpid())
    }

    @Test("Tells nothing of a number that names no process", arguments: [0, -1, 99_999_999] as [pid_t])
    func tellsNothingOfNobody(process: pid_t) {
        #expect(ProcessIdentity.running(process) == nil)
    }
}
