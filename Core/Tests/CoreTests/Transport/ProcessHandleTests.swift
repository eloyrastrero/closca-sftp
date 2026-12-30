// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
import os
@testable import Core

@Suite("Process handle", .timeLimit(.minutes(10)), .onOwnThreads)
struct ProcessHandleTests {
    private func process(_ path: String, _ arguments: [String] = []) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        return process
    }

    @Test("Signals only a running process that has an identifier of its own", arguments: [
        (identifier: 4321, isRunning: true, expected: true),
        (identifier: 4321, isRunning: false, expected: false),
        (identifier: 0, isRunning: true, expected: false),
        (identifier: -1, isRunning: true, expected: false),
    ] as [(identifier: Int32, isRunning: Bool, expected: Bool)])
    func signalsOnlyRunningProcess(identifier: Int32, isRunning: Bool, expected: Bool) {
        #expect(ProcessHandle.isSafeToSignal(identifier, isRunning: isRunning) == expected)
    }

    @Test("Sends no signal to a process that was never launched")
    func sendsNothingBeforeLaunch() {
        let sent = OSAllocatedUnfairLock<[Int32]>(initialState: [])
        let handle = ProcessHandle(watching: process("/bin/sleep", ["300"])) { _, signal in
            sent.withLock { $0.append(signal) }
            return 0
        }

        handle.terminate()

        #expect(sent.withLock { $0 } == [])
        #expect(handle.waitForExit(upTo: 0.05) == nil)
    }

    @Test("Sends no signal to a process that has already ended")
    func sendsNothingAfterExit() throws {
        let sent = OSAllocatedUnfairLock<[Int32]>(initialState: [])
        let process = process("/usr/bin/true")
        let handle = ProcessHandle(watching: process) { _, signal in
            sent.withLock { $0.append(signal) }
            return 0
        }
        try process.run()
        endIfStuck(process)
        #expect(handle.waitForExit(upTo: patience) == .exited(0))

        handle.terminate()

        #expect(sent.withLock { $0 } == [])
    }

    @Test("Asks the process to end, and does not kill one that obeys")
    func doesNotKillObedientProcess() throws {
        let sent = OSAllocatedUnfairLock<[Int32]>(initialState: [])
        let process = process("/bin/sleep", ["300"])
        let handle = ProcessHandle(watching: process) { identifier, signal in
            sent.withLock { $0.append(signal) }
            return signal == SIGTERM ? kill(identifier, signal) : 0
        }
        try process.run()
        endIfStuck(process)

        handle.terminate()

        #expect(handle.waitForExit(upTo: patience) == .signaled(SIGTERM))
        Thread.sleep(forTimeInterval: ProcessHandle.killDelay + 0.5)
        #expect(sent.withLock { $0 } == [SIGTERM])
    }

    @Test("Comes back from ending a process only when the process is gone")
    func terminateAndWaitReturnsAfterExit() throws {
        let process = process("/bin/sleep", ["300"])
        let handle = ProcessHandle(watching: process)
        try process.run()
        endIfStuck(process)

        handle.terminateAndWait()

        #expect(!process.isRunning)
        #expect(handle.waitForExit(upTo: 0) == .signaled(SIGTERM))
    }

    @Test("Reports the identifier of the process it watches")
    func reportsIdentifier() throws {
        let process = process("/bin/sleep", ["300"])
        let handle = ProcessHandle(watching: process)
        try process.run()
        endIfStuck(process)
        defer { handle.terminate() }

        #expect(handle.identifier > 0)
        #expect(handle.identifier == process.processIdentifier)
    }

    @Test("Leads a group of its own once launched, as a process launched by this program does")
    func leadsGroup() throws {
        let process = process("/bin/sleep", ["300"])
        let handle = ProcessHandle(watching: process)
        try process.run()
        endIfStuck(process)
        defer { handle.terminateAndWait() }

        handle.noteLaunched()

        #expect(handle.leadsGroup)
        #expect(getpgid(process.processIdentifier) == process.processIdentifier)
    }

    @Test("Ends the process and what it launched, as a group, and returns once the process is gone")
    func endsGroup() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("process-group-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let child = folder.appendingPathComponent("child")
        let process = process("/bin/sh", ["-c", "/bin/sleep 300 & echo $! > \(FakeSSH.quoted(child.path)); wait"])
        let handle = ProcessHandle(watching: process)
        try process.run()
        endIfStuck(process)
        handle.noteLaunched()
        try #require(waitUntil { (try? String(contentsOf: child, encoding: .utf8))?.hasSuffix("\n") == true })
        let sleeper = try #require(Int32(try String(contentsOf: child, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        defer { kill(sleeper, SIGKILL) }

        handle.terminateAndWait()

        #expect(!process.isRunning)
        #expect(FakeSSH.waitForEnd(of: sleeper))
    }

    private struct Family {
        let process: Process
        let folder: URL
        let sent = OSAllocatedUnfairLock<[[Int32]]>(initialState: [])

        init(ignoring: Bool, then last: String = "exec /bin/sleep 300") throws {
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("process-family-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let trap = ignoring ? "trap '' TERM HUP; " : ""
            let child = trap + "echo $$ > \"$FOLDER/new\"; mv \"$FOLDER/new\" \"$FOLDER/child\"; " + last
            process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", "/bin/sh -c \(FakeSSH.quoted(child)) & wait"]
            process.environment = ["FOLDER": folder.path, "PATH": SSHEnvironment.path]
        }

        func handle(endsGroup: Bool = true, leads: Bool = true) -> ProcessHandle {
            ProcessHandle(watching: process, endsGroup: endsGroup, kill: { [sent] identifier, signal in
                sent.withLock { $0.append([identifier, signal]) }
                return kill(identifier, signal)
            }, groupOf: { leads ? getpgid($0) : 0 })
        }

        func launch(_ handle: ProcessHandle) throws -> pid_t {
            try process.run()
            endIfStuck(process)
            handle.noteLaunched()
            let file = folder.appendingPathComponent("child")
            try #require(waitUntil { exists(file.path) })
            return try #require(pid_t(try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        }

        func remove(_ child: pid_t?) {
            if let child {
                kill(child, SIGKILL)
            }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    @Test("Kills what a process launched that ignores being asked to end, though the process obeyed, and returns once it is gone")
    func killsStubbornChild() throws {
        let family = try Family(ignoring: true)
        let handle = family.handle()
        let child = try family.launch(handle)
        defer { family.remove(child) }

        handle.terminateAndWait()

        #expect(ProcessIdentity.running(child) == nil)
        #expect(handle.waitForExit(upTo: 0) == .signaled(SIGTERM))
        let signals = family.sent.withLock { $0 }
        #expect(signals.first == [-family.process.processIdentifier, SIGTERM])
        #expect(signals.count > 1)
        #expect(signals.dropFirst().allSatisfy { $0 == [child, SIGKILL] })
    }

    @Test("Kills what a process launched once it is killed at a blow and nobody asked it to end, after the time to end by itself")
    func killsChildOfKilledProcess() throws {
        let family = try Family(ignoring: true)
        let handle = family.handle()
        let child = try family.launch(handle)
        defer { family.remove(child) }

        kill(family.process.processIdentifier, SIGKILL)

        #expect(handle.waitForExit(upTo: patience) == .signaled(SIGKILL))
        #expect(FakeSSH.isRunning(child))
        #expect(family.sent.withLock { $0 }.isEmpty)
        #expect(FakeSSH.waitForEnd(of: child))
        #expect(family.sent.withLock { $0 }.allSatisfy { $0 == [child, SIGKILL] })
        handle.terminateAndWait()
        #expect(family.sent.withLock { $0 }.allSatisfy { $0 == [child, SIGKILL] })
    }

    @Test("Kills nothing that ends by itself in its time once the process is killed at a blow")
    func givesChildTimeToEnd() throws {
        let family = try Family(ignoring: true, then: """
            i=0; while [ ! -e "$FOLDER/go" ] && [ $i -lt 5000 ]; do sleep 0.01; i=$((i+1)); done
            : > "$FOLDER/ended"
            """)
        let handle = family.handle()
        let child = try family.launch(handle)
        defer { family.remove(child) }

        kill(family.process.processIdentifier, SIGKILL)
        #expect(handle.waitForExit(upTo: patience) == .signaled(SIGKILL))
        try Data().write(to: family.folder.appendingPathComponent("go"))
        handle.terminateAndWait()

        #expect(exists(family.folder.appendingPathComponent("ended").path))
        #expect(family.sent.withLock { $0 }.isEmpty)
    }

    @Test("Kills too what one of the group launched once its leader was seen to end: the group is the same while one known is left in it")
    func killsLaterProcess() throws {
        let family = try Family(ignoring: true, then: """
            i=0; while [ ! -e "$FOLDER/go" ] && [ $i -lt 5000 ]; do sleep 0.05; i=$((i+1)); done
            /bin/sleep 300 & echo $! > "$FOLDER/late.new"; mv "$FOLDER/late.new" "$FOLDER/late"; wait
            """)
        let handle = family.handle()
        let child = try family.launch(handle)
        defer { family.remove(child) }
        kill(family.process.processIdentifier, SIGKILL)
        #expect(handle.waitForExit(upTo: patience) == .signaled(SIGKILL))
        try Data().write(to: family.folder.appendingPathComponent("go"))
        let file = family.folder.appendingPathComponent("late")
        try #require(waitUntil { exists(file.path) })
        let late = try #require(pid_t(try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        defer { kill(late, SIGKILL) }

        handle.terminateAndWait()

        #expect(ProcessIdentity.running(child) == nil)
        #expect(ProcessIdentity.running(late) == nil)
        let signals = family.sent.withLock { $0 }
        #expect(signals.contains([late, SIGKILL]))
        #expect(signals.allSatisfy { $0 == [child, SIGKILL] || $0 == [late, SIGKILL] })
    }

    @Test("Kills a process it was told ends with it though it left the group, and never one that only has its number", arguments: [true, false])
    func killsToldProcess(isTheOne: Bool) throws {
        let family = try Family(
            ignoring: true, then: #"exec /usr/bin/perl -MPOSIX -e 'POSIX::setsid(); open(F, ">", "$ENV{FOLDER}/left"); close(F); sleep 300'"#
        )
        let handle = family.handle()
        let child = try family.launch(handle)
        defer { family.remove(child) }
        try #require(waitUntil { exists(family.folder.appendingPathComponent("left").path) })
        let identity = try #require(ProcessIdentity.running(child)).identity
        handle.alsoEnds(isTheOne ? identity : ProcessIdentity(
            process: child, startSeconds: identity.startSeconds, startMicroseconds: identity.startMicroseconds + 1
        ))

        handle.terminateAndWait()

        #expect((ProcessIdentity.running(child) == nil) == isTheOne)
        #expect(family.sent.withLock { $0 }.contains([child, SIGKILL]) == isTheOne)
    }

    @Test("Kills nothing of a group that ends when asked to, and waits for it no longer than it takes")
    func killsNoObedientChild() throws {
        let family = try Family(ignoring: false)
        let handle = family.handle()
        let child = try family.launch(handle)
        defer { family.remove(child) }

        handle.terminateAndWait()

        #expect(ProcessIdentity.running(child) == nil)
        #expect(family.sent.withLock { $0 } == [[-family.process.processIdentifier, SIGTERM]])
    }

    @Test("Leaves alone what a process launched when it was not told to end the group, or the process leads none", arguments: [(false, true), (true, false)])
    func leavesGroupAlone(endsGroup: Bool, leads: Bool) throws {
        let family = try Family(ignoring: true)
        let handle = family.handle(endsGroup: endsGroup, leads: leads)
        let child = try family.launch(handle)
        defer { family.remove(child) }

        handle.terminateAndWait()
        Thread.sleep(forTimeInterval: ProcessHandle.killDelay + 0.5)

        #expect(FakeSSH.isRunning(child))
        #expect(!family.sent.withLock { $0 }.contains { $0[1] == SIGKILL })
    }

    @Test("Signals the group of a process that leads it, and the process alone when it does not", arguments: [true, false])
    func signalsGroupOnlyOfLeader(leads: Bool) throws {
        let sent = OSAllocatedUnfairLock<[Int32]>(initialState: [])
        let process = process("/bin/sleep", ["300"])
        let handle = ProcessHandle(watching: process, kill: { identifier, signal in
            sent.withLock { $0.append(identifier) }
            return kill(abs(identifier), signal)
        }, groupOf: { leads ? $0 : $0 + 1 })
        try process.run()
        endIfStuck(process)
        handle.noteLaunched()

        handle.terminateAndWait()

        let pid = process.processIdentifier
        #expect(sent.withLock { $0 } == [leads ? -pid : pid])
        #expect(handle.leadsGroup == leads)
    }

    @Test("Never signals a group before it knows the process leads it")
    func signalsAloneBeforeKnowingGroup() throws {
        let sent = OSAllocatedUnfairLock<[Int32]>(initialState: [])
        let process = process("/bin/sleep", ["300"])
        let handle = ProcessHandle(watching: process) { identifier, signal in
            sent.withLock { $0.append(identifier) }
            return kill(abs(identifier), signal)
        }
        try process.run()
        endIfStuck(process)

        handle.terminateAndWait()

        #expect(sent.withLock { $0 } == [process.processIdentifier])
    }

    @Test("Takes neither the first process nor a process with no identifier for a group to signal", arguments: [
        (identifier: 1, group: 1), (identifier: 0, group: 0), (identifier: -5, group: -5),
    ] as [(identifier: Int32, group: Int32)])
    func refusesSystemGroups(identifier: Int32, group: Int32) {
        #expect(!ProcessHandle.leads(identifier, group: group))
    }
}
