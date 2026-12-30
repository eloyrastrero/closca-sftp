// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os
import Testing
@testable import Core

@Suite("Replacing a file on a server without posix-rename", .timeLimit(.minutes(10)), .onOwnThreads)
struct ReplaceInStepsTests {
    enum Order: CaseIterable, Sendable {
        case stop, pause

        func give(to control: CopyControl) {
            self == .stop ? control.stop() : control.pause()
        }
    }

    private final class Clock: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (now: DispatchTime.now(), looks: 0))

        var looks: Int {
            state.withLock { $0.looks }
        }

        func look() -> DispatchTime {
            state.withLock {
                $0.looks += 1
                return $0.now
            }
        }

        func advance(_ seconds: TimeInterval) {
            state.withLock { $0.now = $0.now + seconds }
        }

        func stop(_ control: CopyControl) {
            let before = looks
            control.stop()
            let deadline = Date().addingTimeInterval(patience)
            while looks < before + 2, Date() < deadline {
                Thread.sleep(forTimeInterval: 0.001)
            }
        }
    }

    private struct Run {
        let result: Result<CopyOutcome, CopyError>
        let temporary: FileName
        let events: [CopyRunner.Event]
        let lost: Bool
        // Kept, so that what a stop sends last goes out.
        let session: SFTPSession
    }

    private func replace(on server: SwapServer, control: CopyControl = CopyControl(), clock: Clock? = nil) throws -> Run {
        let local = try Fixtures.folder("swap-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Data(SwapServer.new).write(to: local.appendingPathComponent("web.html"))
        let request = try CopyRequest.upload("web.html", from: local, to: "/srv", replacing: .remote)
        let session = try SFTPSession(transport: server.transport)
        let runner = CopyRunner(session: session, limits: .standard)
        if let clock {
            runner.now = { clock.look() }
        }
        let ended = Latch<Void>()
        defer { ended.set(()) }
        Thread.detachNewThread {
            if ended.wait(until: Date().addingTimeInterval(patience)) == nil {
                Issue.record("The copy did not end by itself")
                session.close()
            }
        }
        var pending: CopyRequest? = request
        var events: [CopyRunner.Event] = []
        runner.run(next: {
            defer { pending = nil }
            return pending.map { ($0, 7) }
        }, control: control) { events.append($0) }
        let result = events.compactMap { if case .finished(_, let result) = $0 { return result }; return nil }.first
        return Run(result: try #require(result), temporary: try #require(request.temporaryName), events: events, lost: runner.lostConnection, session: session)
    }

    private func text(_ name: FileName?) -> String {
        String(decoding: name?.bytes ?? [], as: UTF8.self)
    }


    @Test("Sets the old file aside, puts the new one in its place, and only then removes the old one")
    func replacesInSteps() throws {
        let server = SwapServer()

        let run = try replace(on: server)

        let outcome = try run.result.get()
        #expect(outcome.withoutAtomicReplace)
        #expect(outcome.leftBehind == nil)
        #expect(server.asked == [.setAside, .place, .clear])
        #expect(server.files == ["web.html": SwapServer.new])
        #expect(server.aside != run.temporary)
        let aside = Array("/srv/".utf8) + (server.aside?.bytes ?? [])
        #expect(server.memory.requests.contains { if case .linkStat(_, aside) = $0 { return true }; return false })
    }

    @Test("Stopped or paused at any step, ends the replacement before it ends", arguments: Order.allCases, [SwapServer.Step.setAside, .place, .clear])
    func endsTheReplacementFirst(order: Order, step: SwapServer.Step) throws {
        for carriedOut in [false, true] {
            let control = CopyControl()
            let reached = Latch<Void>()
            let server = SwapServer([step: .hold(carriedOut: carriedOut)]) { if $0 == step { reached.set(()) } }
            Thread.detachNewThread {
                _ = reached.wait(until: Date().addingTimeInterval(patience))
                order.give(to: control)
                Thread.sleep(forTimeInterval: 0.3)
                server.release()
            }

            let run = try replace(on: server, control: control)

            #expect(throws: Never.self) { try run.result.get() }
            #expect(server.files == ["web.html": SwapServer.new])
        }
    }

    @Test("Stopped with a server that takes less than a stop waits for each step, but longer for all of them, ends the replacement")
    func aStopWaitsForEachStep() throws {
        let slow = 0.7 * CopyRunner.settleTime
        let control = CopyControl()
        let clock = Clock()
        let reached = Latch<Void>()
        let server = SwapServer([.setAside: .hold(carriedOut: true)]) { step in
            if step == .setAside {
                reached.set(())
            } else {
                clock.advance(slow)
            }
        }
        Thread.detachNewThread {
            _ = reached.wait(until: Date().addingTimeInterval(patience))
            clock.stop(control)
            clock.advance(slow)
            server.release()
        }

        let run = try replace(on: server, control: control, clock: clock)

        #expect(try run.result.get().leftBehind == nil)
        #expect(server.asked == [.setAside, .place, .clear])
        #expect(server.files == ["web.html": SwapServer.new])
    }

    @Test("Stopped with a server silent for longer than a stop waits, still waits for its answer from then on", arguments: [SwapServer.Step.setAside, .place, .clear])
    func aStopCountsFromWhenItIsAsked(step: SwapServer.Step) throws {
        let control = CopyControl()
        let clock = Clock()
        let reached = Latch<Void>()
        let server = SwapServer([step: .hold(carriedOut: true)]) { if $0 == step { reached.set(()) } }
        Thread.detachNewThread {
            _ = reached.wait(until: Date().addingTimeInterval(patience))
            clock.advance(2 * CopyRunner.settleTime)
            clock.stop(control)
            server.release()
        }

        let run = try replace(on: server, control: control, clock: clock)

        #expect(try run.result.get().leftBehind == nil)
        #expect(server.files == ["web.html": SwapServer.new])
    }

    @Test("Paused with a server that takes longer than a stop waits, ends the replacement all the same")
    func aPauseWaitsForTheServer() throws {
        let control = CopyControl()
        let server = SwapServer([.place: .hold(carriedOut: true)]) { if $0 == .place { control.pause() } }
        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: CopyRunner.settleTime + 0.7)
            server.release()
        }

        let run = try replace(on: server, control: control)

        #expect(throws: Never.self) { try run.result.get() }
        #expect(server.files == ["web.html": SwapServer.new])
    }

    @Test("Stopped with a server that does not answer, also once paused, removes nothing and says where both versions may be", arguments: [false, true], [SwapServer.Step.setAside, .place, .clear])
    func givesUpWithoutRemoving(pausedBefore: Bool, step: SwapServer.Step) throws {
        for carriedOut in [false, true] {
            let control = CopyControl()
            let server = SwapServer([step: .hold(carriedOut: carriedOut)]) {
                guard $0 == step else {
                    return
                }
                if pausedBefore {
                    control.pause()
                }
                control.stop()
            }

            // Nobody answers the step held: the copy ends because it gave up.
            let run = try replace(on: server, control: control)

            try expectBothToldAndWhole(run, server, at: step)
        }
    }

    @Test("Cut at any step, removes nothing and says where both versions may be, and that the connection was lost", arguments: [SwapServer.Step.setAside, .place, .clear], [false, true])
    func survivesACut(step: SwapServer.Step, carriedOut: Bool) throws {
        let server = SwapServer([step: .cut(carriedOut: carriedOut)])

        let run = try replace(on: server)

        #expect(run.lost)
        try expectBothToldAndWhole(run, server, at: step)
    }

    private func expectBothToldAndWhole(_ run: Run, _ server: SwapServer, at step: SwapServer.Step) throws {
        let aside = try #require(server.aside)
        if step == .clear {
            #expect(try run.result.get().leftBehind == aside)
            #expect(server.files["web.html"] == SwapServer.new)
            return
        }
        #expect(run.result == .failure(.replaceCut(old: aside, new: run.temporary)))
        #expect(!server.memory.requests.contains { if case .remove = $0 { return true }; return false })
        #expect([server.files["web.html"], server.files[text(aside)]].contains(SwapServer.old))
        #expect([server.files["web.html"], server.files[text(run.temporary)]].contains(SwapServer.new))
        #expect(!run.events.contains(.serverUntouched(tag: 7)))
    }

    @Test("Leaves the file as it was when the server will not set it aside, and says the server was not touched")
    func leavesWhatCannotBeSetAside() throws {
        let server = SwapServer([.setAside: .refuse])

        let run = try replace(on: server)

        #expect(run.result == .failure(.remote(.status(code: .failure, message: []))))
        #expect(server.files == ["web.html": SwapServer.old])
        #expect(run.events.contains(.serverUntouched(tag: 7)))
        #expect(server.asked == [.setAside])
    }

    @Test("Puts the old file back when the server will not put the new one in its place")
    func putsTheOldFileBack() throws {
        let server = SwapServer([.place: .refuse])

        let run = try replace(on: server)

        #expect(run.result == .failure(.remote(.status(code: .failure, message: []))))
        #expect(server.files == ["web.html": SwapServer.old])
        #expect(server.asked == [.setAside, .place, .putBack])
        #expect(!run.lost)
    }

    @Test("Keeps both versions when the old one cannot be put back either", arguments: [SwapServer.Rule.refuse, .cut(carriedOut: false), .cut(carriedOut: true)])
    func keepsBothWhenNothingCanBePlaced(rule: SwapServer.Rule) throws {
        let server = SwapServer([.place: .refuse, .putBack: rule])

        let run = try replace(on: server)

        let aside = try #require(server.aside)
        #expect(run.result == .failure(.replaceCut(old: aside, new: run.temporary)))
        #expect(server.files == [rule == .cut(carriedOut: true) ? "web.html" : text(aside): SwapServer.old, text(run.temporary): SwapServer.new])
        #expect(run.lost == (rule != .refuse))
    }

    @Test("Stopped while it puts the old file back, waits for it and removes the new one")
    func stopsWhilePuttingBack() throws {
        let control = CopyControl()
        let server = SwapServer([.place: .refuse, .putBack: .hold(carriedOut: false)]) { if $0 == .putBack { control.stop() } }
        Thread.detachNewThread {
            while !control.isStopped {
                Thread.sleep(forTimeInterval: 0.01)
            }
            Thread.sleep(forTimeInterval: 0.3)
            server.release()
        }

        let run = try replace(on: server, control: control)

        #expect(throws: CopyError.self) { try run.result.get() }
        let deadline = Date().addingTimeInterval(patience)
        while server.files.count > 1, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        #expect(server.files == ["web.html": SwapServer.old])
    }

    @Test("Says the name the old file stayed with when the server will not remove it")
    func saysWhatStayed() throws {
        let server = SwapServer([.clear: .refuse])

        let run = try replace(on: server)

        let aside = try #require(server.aside)
        #expect(try run.result.get().leftBehind == aside)
        #expect(server.files == ["web.html": SwapServer.new, text(aside): SwapServer.old])
        #expect(!run.lost)
    }

    @Test("Never sets the old file aside over a name something has")
    func neverTakesATakenName() throws {
        let server = SwapServer()
        let destination = Array(SwapServer.path.utf8)
        let mine = MemorySFTPServer.Node.file(.init(data: Array("someone else's".utf8)))
        server.memory.beforeLinkStat = { path, _ in path == destination ? nil : mine }

        let run = try replace(on: server)

        #expect(run.result == .failure(.remote(.status(code: .failure, message: []))))
        #expect(server.asked.isEmpty)
        #expect(server.files["web.html"] == SwapServer.old)
        #expect(server.files.count == 2)
    }

    @Test("Stops at once, removing its temporary file, before the old file is set aside")
    func stopsBeforeTheReplacement() throws {
        let control = CopyControl()
        let server = SwapServer()
        let destination = Array(SwapServer.path.utf8)
        server.memory.beforeLinkStat = { path, count in
            if path == destination, count == 2 { control.stop() }
            return nil
        }
        server.memory.holdsReplies = { if case .linkStat(_, destination) = $0 { return control.isStopped }; return false }

        let run = try replace(on: server, control: control)

        #expect(run.result == .failure(.stopped))
        #expect(server.asked.isEmpty)
        let deadline = Date().addingTimeInterval(patience)
        while server.files.count > 1, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        #expect(server.files == ["web.html": SwapServer.old])
    }
}
