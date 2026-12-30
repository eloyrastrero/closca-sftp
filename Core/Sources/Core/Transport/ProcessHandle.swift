// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os

/// Ends a process and waits for it, from any thread.
///
/// It only sends signals and waits: it never touches the pipes, so it can be used
/// while the owner of the transport is blocked in a read. A process that leads a group of
/// its own is ended with all it launched: `ssh -G` with the command of a `Match exec`, or
/// `ssh` with its helper. What it launched can outlive it, when the leader is killed or when one of them ignores being asked
/// to end: a handle that ends the whole group sees to those too, however the leader ended.
struct ProcessHandle: Sendable {
    typealias SystemKill = @Sendable (pid_t, Int32) -> Int32
    typealias SystemGroup = @Sendable (pid_t) -> pid_t

    /// The seconds a process is given to end by itself before it is killed, and what is left of its group once it has ended.
    static let killDelay: TimeInterval = 2

    private let process: Process
    private let exit = Latch<ProcessExit>()

    // Set once nothing of the group is left either; as soon as the process ends for one whose group is left alone.
    private let gone = Latch<Void>()

    // Parameters so that tests can see which signals are sent, and to which group a process belongs.
    private let kill: SystemKill
    private let groupOf: SystemGroup

    // Known once the process has been launched.
    private let isLeader: OSAllocatedUnfairLock<Bool>

    // When the process was first asked to end, if it was.
    private let asked: OSAllocatedUnfairLock<DispatchTime?>

    // Processes that end with this one even if they left its group.
    private let others = OSAllocatedUnfairLock<[ProcessIdentity]>(initialState: [])

    /// Creates the handle of a process that has not been launched yet.
    ///
    /// It takes the termination handler of the process, which is how it learns that it ended.
    ///
    /// - Parameter endsGroup: Whether what the process launched in its group is ended once the process has, given
    ///   `killDelay` seconds, from when the process was asked to end if it was, to end by itself.
    init(
        watching process: Process,
        endsGroup: Bool = false,
        kill: @escaping SystemKill = Darwin.kill,
        groupOf: @escaping SystemGroup = Darwin.getpgid
    ) {
        self.process = process
        self.kill = kill
        self.groupOf = groupOf
        let isLeader = OSAllocatedUnfairLock(initialState: false)
        let asked = OSAllocatedUnfairLock<DispatchTime?>(initialState: nil)
        (self.isLeader, self.asked) = (isLeader, asked)
        // The handler runs once the process has ended. Asking a `Process` for its
        // status any earlier raises an Objective-C exception, which Swift cannot catch.
        process.terminationHandler = { [exit, gone, others] process in
            let ended = mach_absolute_time()
            let status = process.terminationStatus
            exit.set(process.terminationReason == .uncaughtSignal ? .signaled(status) : .exited(status))
            let group = process.processIdentifier
            guard endsGroup else {
                gone.set(())
                return
            }
            var remains = isLeader.withLock { $0 } ? GroupRemains(ofGroup: group, leaderEndedAt: ended) : nil
            guard !Self.left(of: &remains, and: others).isEmpty else {
                gone.set(())
                return
            }
            let deadline = (asked.withLock { $0 } ?? .now()) + Self.killDelay
            // On a thread of its own, as in `terminate()`.
            Thread.detachNewThread { [remains] in
                Self.end(remains, and: others, after: deadline, kill: kill)
                gone.set(())
            }
        }
    }

    // Returns what is left of the group, if it is one to end, and of the processes told to end with it.
    private static func left(of remains: inout GroupRemains?, and others: OSAllocatedUnfairLock<[ProcessIdentity]>) -> [ProcessIdentity] {
        let members = remains?.look() ?? []
        return members + others.withLock { $0 }.filter { !members.contains($0) && ProcessIdentity.running($0.process)?.identity == $0 }
    }

    // Waits for what is left of a group to end by itself until the deadline, and kills what has not. Each one alone, once
    // seen to be of it, never the group: without its leader, its number may come to name another one. It gives up on what
    // a kill does not end in the time given to end.
    private static func end(
        _ remains: GroupRemains?, and others: OSAllocatedUnfairLock<[ProcessIdentity]>, after deadline: DispatchTime, kill: SystemKill
    ) {
        var remains = remains
        let last = max(deadline, .now()) + killDelay
        while DispatchTime.now() < last {
            let members = left(of: &remains, and: others)
            guard !members.isEmpty else {
                return
            }
            if DispatchTime.now() >= deadline {
                members.forEach { _ = kill($0.process, SIGKILL) }
            }
            usleep(groupPause)
        }
    }

    // The microseconds between two looks at what is left of a group: what is ending takes a few milliseconds.
    private static let groupPause: useconds_t = 500

    /// The identifier the system gave to the process, or 0 if it was never launched.
    var identifier: Int32 {
        process.processIdentifier
    }

    /// Tells whether the process was found to lead a group of its own when it was launched.
    var leadsGroup: Bool {
        isLeader.withLock { $0 }
    }

    /// Notes, right after the launch, whether the process leads a group of its own: only then are the signals for the whole group.
    func noteLaunched() {
        let identifier = process.processIdentifier
        let leads = Self.leads(identifier, group: groupOf(identifier))
        isLeader.withLock { $0 = leads }
    }

    /// Has a process end with this one, as what it launched in its group does, even if it moves to another group.
    ///
    /// Only a handle that ends the whole group sees to it, and only if it is told before the process it watches ends.
    func alsoEnds(_ other: ProcessIdentity) {
        others.withLock { $0.append(other) }
    }

    /// Tells whether a process with this identifier and group leads a group that may be signalled as a whole.
    ///
    /// The group of the first process, or one that is not positive, would reach every process there is.
    static func leads(_ identifier: pid_t, group: pid_t) -> Bool {
        identifier > 1 && group == identifier
    }

    /// Asks the process to end and, if it is still running after `killDelay`, kills it. It does not wait.
    func terminate() {
        asked.withLock { $0 = $0 ?? .now() }
        send(SIGTERM)
        // On a thread of its own: work given to a background queue does not start while
        // every thread of that queue is waiting, and the process has to be killed then too.
        Thread.detachNewThread {
            // Comes back sooner if the process ends, and then there is nobody left to signal.
            _ = exit.wait(until: .now() + Self.killDelay)
            send(SIGKILL)
        }
    }

    /// Asks the process to end, kills it if it does not, and returns once it no longer exists, nor what it launched if its group is ended too.
    func terminateAndWait() {
        terminate()
        _ = gone.wait(until: nil)
    }

    /// Kills the process and all it launched at once, and returns once it no longer exists: for one with nothing to close.
    ///
    /// The signal reaches the whole group while its leader lives. Asked to end first, the leader could be gone before
    /// what it launched, which could not be killed any more.
    func killAndWait() {
        send(SIGKILL)
        _ = exit.wait(until: nil)
    }

    /// Waits for the process to end and returns how it ended, or `nil` if it has not ended in that time.
    func waitForExit(upTo seconds: TimeInterval) -> ProcessExit? {
        exit.wait(until: .now() + seconds)
    }

    /// Waits for the process to end and returns how it ended, or `nil` if it has not ended by the deadline.
    ///
    /// Without a deadline it waits as long as the process lives.
    func waitForExit(until deadline: Date?) -> ProcessExit? {
        exit.wait(until: deadline)
    }

    /// Tells whether a signal sent to this identifier can only reach the process it is meant for.
    ///
    /// Once a process has ended the system gives its identifier to a new one, so a signal
    /// sent then would reach a stranger. And an identifier that is not positive does not
    /// name one process: 0 means every process in the group of this program, itself included.
    static func isSafeToSignal(_ identifier: pid_t, isRunning: Bool) -> Bool {
        isRunning && identifier > 0
    }

    // The group only while its leader lives: once no process is left in it, its number can name another one.
    private func send(_ signal: Int32) {
        let identifier = process.processIdentifier
        guard Self.isSafeToSignal(identifier, isRunning: process.isRunning) else {
            return
        }
        _ = kill(leadsGroup ? -identifier : identifier, signal)
    }
}
