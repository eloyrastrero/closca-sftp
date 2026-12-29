// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os

/// Runs the body on a thread of its own and returns what it gave, or `nil` if it has not come back after `patience`.
///
/// For a body told to wait far longer than that: coming back shows it was woken, however slow the Mac is.
func comingBack<Value: Sendable>(_ body: @escaping @Sendable () -> Value) -> Value? {
    let given = OSAllocatedUnfairLock<Value?>(initialState: nil)
    // A semaphore and not a `Latch`, which is one of the things tested with this.
    let done = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
        let value = body()
        given.withLock { $0 = value }
        done.signal()
    }
    _ = done.wait(timeout: .now() + patience)
    return given.withLock { $0 }
}

/// Tells whether the check holds in one of a few attempts, for what a very slow Mac can miss once and a wrong program always misses.
func holdsOnce(outOf attempts: Int = 5, _ check: () throws -> Bool) rethrows -> Bool {
    for _ in 0..<attempts where try check() {
        return true
    }
    return false
}
