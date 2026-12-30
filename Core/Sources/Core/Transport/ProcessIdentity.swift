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

    /// Returns the process that has this number now and its parent, or `nil` if the system cannot tell them, as when it has ended.
    static func running(_ process: pid_t) -> (identity: ProcessIdentity, parent: pid_t)? {
        guard process > 0 else {
            return nil
        }
        var info = proc_bsdinfo()
        let infoSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(process, PROC_PIDTBSDINFO, 0, &info, infoSize) == infoSize else {
            return nil
        }
        let identity = ProcessIdentity(process: process, startSeconds: info.pbi_start_tvsec, startMicroseconds: info.pbi_start_tvusec)
        return (identity, pid_t(info.pbi_ppid))
    }
}
