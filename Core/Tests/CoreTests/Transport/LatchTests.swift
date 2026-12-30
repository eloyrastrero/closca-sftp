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

    @Test("Gives up at a deadline of the clock nobody can set, and not before, when no value was set")
    func givesUpAtFixedDeadline() {
        let latch = Latch<Int>()
        let deadline = DispatchTime.now() + 0.2

        #expect(comingBack { latch.wait(until: deadline) } == .some(nil))

        #expect(DispatchTime.now() >= deadline)
        #expect(comingBack { latch.wait(until: deadline) } == .some(nil))
    }

    @Test("Returns a value set before or while it waits for a deadline of the clock nobody can set")
    func returnsValueBeforeFixedDeadline() {
        let latch = Latch<Int>()
        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: 0.1)
            latch.set(7)
        }

        #expect(comingBack { latch.wait(until: DispatchTime.now() + 3_600) } == 7)
        #expect(latch.wait(until: DispatchTime.now()) == 7)
    }
}
