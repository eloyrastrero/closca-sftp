// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Suite("Process identity", .timeLimit(.minutes(10)), .onOwnThreads)
struct ProcessIdentityTests {
    private static func program(of process: pid_t) -> String {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        proc_pidpath(process, &path, UInt32(path.count))
        return String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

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
        let before = try #require(ProcessIdentity.running(process.processIdentifier))

        close(input.writeEnd)
        try #require(waitUntil { Self.program(of: process.processIdentifier) == "/bin/sleep" })

        #expect(ProcessIdentity.running(process.processIdentifier)?.identity == before.identity)
        #expect(before.parent == getpid())
    }

    @Test("Tells when a process started by the clock nobody can set, the same once it has become another program")
    func tellsStart() throws {
        let input = try PipeIO.makePipe()
        defer { close(input.readEnd) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "read line; exec /bin/sleep 300"]
        process.standardInput = FileHandle(fileDescriptor: input.readEnd, closeOnDealloc: false)
        let before = mach_absolute_time()
        try process.run()
        let after = mach_absolute_time()
        endIfStuck(process)
        defer { process.terminate() }

        let start = try #require(ProcessIdentity.start(of: process.processIdentifier))
        close(input.writeEnd)
        try #require(waitUntil { Self.program(of: process.processIdentifier) == "/bin/sleep" })

        #expect((before...after).contains(start))
        #expect(ProcessIdentity.start(of: process.processIdentifier) == start)
        #expect(ProcessIdentity.start(of: 1) == nil)
        for nobody in [0, -1, 99_999_999] as [pid_t] {
            #expect(ProcessIdentity.start(of: nobody) == nil)
        }
    }

    @Test("Lists the processes of a group, and none of another group, of another user or that has ended")
    func listsMembersOfGroup() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["300"]
        try process.run()
        endIfStuck(process)
        defer { process.terminate() }
        let group = process.processIdentifier
        try #require(waitUntil { getpgid(group) == group })
        let identity = try #require(ProcessIdentity.running(group)).identity

        #expect(ProcessIdentity.members(ofGroup: group) == [identity])
        for other in [99_999_999, 0, 1, -group] as [pid_t] {
            #expect(ProcessIdentity.members(ofGroup: other).isEmpty)
        }
        #expect(ProcessIdentity.members(ofGroup: group) { _ in ProcessIdentity.information(of: getpid()) }.isEmpty)
        process.terminate()
        #expect(waitUntil { ProcessIdentity.members(ofGroup: group).isEmpty })
    }

    // A shell that leads a group with a process in it, and that launches another there when told to.
    private final class Group {
        let leader = Process()
        let folder: URL
        private(set) var first: pid_t = 0

        init() throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("process-remains-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            leader.executableURL = URL(fileURLWithPath: "/bin/sh")
            leader.arguments = ["-c", """
                launch() { /bin/sleep 300 & echo $! > "$FOLDER/new"; mv "$FOLDER/new" "$FOLDER/$1"; }
                launch first
                i=0; while [ ! -e "$FOLDER/go" ] && [ $i -lt 5000 ]; do /bin/sleep 0.02; i=$((i+1)); done
                launch later; wait
                """]
            leader.standardOutput = FileHandle.nullDevice
            leader.standardError = FileHandle.nullDevice
            leader.environment = ["FOLDER": folder.path, "PATH": SSHEnvironment.path]
            try leader.run()
            endIfStuck(leader)
            first = try process("first")
        }

        func launchLater() throws -> pid_t {
            try Data().write(to: folder.appendingPathComponent("go"))
            return try process("later")
        }

        private func process(_ name: String) throws -> pid_t {
            let file = folder.appendingPathComponent(name)
            try #require(waitUntil { exists(file.path) })
            return try #require(pid_t(try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        }

        func remove() {
            ProcessIdentity.members(ofGroup: leader.processIdentifier).forEach { kill($0.process, SIGKILL) }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    @Test("Takes for what is left of a group all there is in it while one known is, and nothing once none is")
    func followsGroup() throws {
        let group = try Group()
        defer { group.remove() }
        let leader = group.leader.processIdentifier
        let moment = mach_absolute_time()
        var followed = GroupRemains(ofGroup: leader, leaderEndedAt: moment)
        var unseen = GroupRemains(ofGroup: leader, leaderEndedAt: moment)
        let started = try #require(ProcessIdentity.start(of: leader))
        var none = GroupRemains(ofGroup: leader, leaderEndedAt: started - 1)
        #expect(none.look().isEmpty)
        let later = try group.launchLater()

        #expect(Set(followed.look().map(\.process)).isSuperset(of: [group.first, later]))
        #expect(none.look().isEmpty)
        kill(leader, SIGKILL)
        kill(group.first, SIGKILL)
        try #require(waitUntil { ProcessIdentity.members(ofGroup: leader).map(\.process) == [later] })

        #expect(followed.look().map(\.process) == [later])
        #expect(unseen.look().isEmpty)
        #expect(ProcessIdentity.running(later) != nil)
    }

    @Test("Tells nothing of a number that names no process", arguments: [0, -1, 99_999_999] as [pid_t])
    func tellsNothingOfNobody(process: pid_t) {
        #expect(ProcessIdentity.running(process) == nil)
    }
}
