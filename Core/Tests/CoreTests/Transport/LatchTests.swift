// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Suite("Latch", .timeLimit(.minutes(10)), .onOwnThreads)
struct LatchTests {
    @Test("Gives up at the deadline when no value was set")
    func givesUpAtDeadline() {
        let latch = Latch<Int>()
        let start = Date()

        #expect(comingBack { latch.wait(until: start.addingTimeInterval(0.2)) } == .some(nil))

        #expect(Date().timeIntervalSince(start) > 0.15)
    }

    @Test("Returns a value that is already set without waiting")
    func returnsStoredValue() {
        let latch = Latch<Int>()
        latch.set(7)

        #expect(latch.wait(until: Date()) == 7)
        #expect(latch.wait(until: nil) == 7)
    }

    @Test("Wakes a thread that is waiting when another sets the value")
    func wakesWaitingThread() {
        let latch = Latch<Int>()
        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: 0.1)
            latch.set(7)
        }

        #expect(comingBack { latch.wait(until: Date().addingTimeInterval(3_600)) } == 7)
    }

    @Test("Waits as long as it takes when there is no deadline")
    func waitsWithoutDeadline() {
        let latch = Latch<Int>()
        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: 0.1)
            latch.set(7)
        }

        #expect(latch.wait(until: nil) == 7)
    }
}
