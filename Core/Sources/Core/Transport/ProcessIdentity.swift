// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin

/// A process told from any other that ever had its number: by the number and the moment it started, which running
/// another program does not change.
struct ProcessIdentity: Hashable, Sendable {
    /// The number the system gave the process.
    let process: pid_t

    /// The second it started, since 1970.
    let startSeconds: UInt64

    /// The microseconds after that second.
    let startMicroseconds: UInt64

    init(process: pid_t, startSeconds: UInt64, startMicroseconds: UInt64) {
        self.process = process
        self.startSeconds = startSeconds
        self.startMicroseconds = startMicroseconds
    }

    /// Returns the process that has this number now and its parent, or `nil` if the system cannot tell them, as when it has ended.
    static func running(_ process: pid_t) -> (identity: ProcessIdentity, parent: pid_t)? {
        information(of: process).map { (ProcessIdentity($0), pid_t($0.pbi_ppid)) }
    }

    /// Returns when the process that has this number now started, in the units of `mach_absolute_time()`, or `nil` if the
    /// system does not tell it.
    ///
    /// Unlike the moment of the identity, it can be compared with another one: nobody can set this clock.
    static func start(of process: pid_t) -> UInt64? {
        var usage = rusage_info_v0()
        let result = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(process, RUSAGE_INFO_V0, $0) }
        }
        return result == 0 ? usage.ri_proc_start_abstime : nil
    }

    /// Returns the processes there are now in a group, without those that have ended and those of other users.
    ///
    /// - Parameter look: What tells about each process listed; the tests give their own.
    static func members(ofGroup group: pid_t, lookingWith look: (pid_t) -> proc_bsdinfo? = information) -> [ProcessIdentity] {
        guard group > 0 else {
            return []
        }
        // The size it says has room for some more; one that comes after it was asked is seen the next time.
        let size = proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(group), nil, 0)
        guard size > 0 else {
            return []
        }
        var processes = [pid_t](repeating: 0, count: Int(size) / MemoryLayout<pid_t>.size)
        let written = proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(group), &processes, size)
        return processes.prefix(max(0, Int(written)) / MemoryLayout<pid_t>.size)
            .filter { $0 > 0 }
            .compactMap(look)
            // Looked at one by one after the list was made: a number may have come to name another process.
            .filter { $0.pbi_pgid == UInt32(group) }
            .map(ProcessIdentity.init)
    }

    private init(_ information: proc_bsdinfo) {
        process = pid_t(information.pbi_pid)
        startSeconds = information.pbi_start_tvsec
        startMicroseconds = information.pbi_start_tvusec
    }

    /// Returns what the system tells about a process, or `nil` if there is none, if it has ended, though its parent has not
    /// asked about it yet, or if it is of another user (measured).
    static func information(of process: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard process > 0, proc_pidinfo(process, PROC_PIDTBSDINFO, 0, &info, size) == size else {
            return nil
        }
        return info
    }
}

/// What is left of the group of a process that has ended, told from another group that came to have its number.
///
/// The number of a group names no other while a process is left in it. So whatever is in it together with one known to
/// be of it is of it too, whenever it started; and once none of those is left, nothing with that number is.
struct GroupRemains {
    private let group: pid_t
    private var known: Set<ProcessIdentity>

    /// Knows the processes of the group that had started when its leader was seen to end, in the units of `mach_absolute_time()`.
    init(ofGroup group: pid_t, leaderEndedAt moment: UInt64) {
        self.group = group
        known = Set(ProcessIdentity.members(ofGroup: group).filter { member in
            ProcessIdentity.start(of: member.process).map { $0 <= moment } ?? false
        })
    }

    /// Returns the processes left in the group now, which are known from now on.
    mutating func look() -> [ProcessIdentity] {
        let members = ProcessIdentity.members(ofGroup: group)
        // Asked once the others have been looked at: one that is still there was there all that time, and so was the group.
        guard !known.isDisjoint(with: ProcessIdentity.members(ofGroup: group)) else {
            return []
        }
        known.formUnion(members)
        return members
    }
}
