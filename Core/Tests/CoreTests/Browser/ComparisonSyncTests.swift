// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

@Suite("Carrying out what a comparison marked", .timeLimit(.minutes(10)))
@MainActor
struct ComparisonSyncTests {
    private static let old = SyncBench.old
    private static let new = SyncBench.new

    // Two folders with one thing of each kind, and the model that compares them: `new` and `old` are on one side, and
    // `changed` and `newer` on both, the second one newer on the server.
    @MainActor
    private final class Setup {
        let bench: SyncBench
        let model: ComparisonModel

        init(empty: Bool = false) throws {
            bench = try SyncBench()
            if !empty {
                try bench.file("changed", here: ComparisonSyncTests.new, there: ComparisonSyncTests.old)
                try bench.file("new", here: ComparisonSyncTests.new)
                try bench.file("newer", here: ComparisonSyncTests.old, there: ComparisonSyncTests.new)
                try bench.file("old/a", there: ComparisonSyncTests.old)
                try bench.file("old/b", there: ComparisonSyncTests.old)
            }
            model = ComparisonModel(
                local: SyncBench.path(bench.folder), remote: SyncBench.remote, direction: .upload, excluding: .standard,
                session: bench.session, server: .named("server"), source: LocalDirectory(), transfers: bench.queue
            )
        }

        var result: FolderComparison? {
            if case .done(let comparison) = model.state { comparison } else { nil }
        }

        func compare() async throws {
            model.compare()
            #expect(await SyncBench.eventually { self.result != nil })
        }

        func id(_ name: String) throws -> Int {
            try #require(result?.differences.first { $0.local?.name == Fixtures.name(name) || $0.remote?.name == Fixtures.name(name) }).id
        }

        /// Carries out what is marked.
        func synchronize() throws -> TransferQueue.ID {
            let marks = try #require(model.marks)
            return try #require(model.synchronize(marks))
        }

        /// The names marked, folders included.
        var marked: Set<String> {
            guard let result, let marks = model.marks else {
                return []
            }
            return Set(result.differences.filter { marks[$0.id] != .off }.map { String(decoding: ($0.local ?? $0.remote)!.name.bytes, as: UTF8.self) })
        }

        deinit {
            MainActor.assumeIsolated { model.close() }
        }
    }

    @Test("Has the marks each direction starts with, and goes back to them each time the direction changes")
    func startsMarksAgain() async throws {
        let setup = try Setup()
        #expect(setup.model.marks == nil)
        try await setup.compare()
        #expect(setup.marked == ["changed", "new"] && setup.model.marks?.direction == .upload)

        setup.model.mark([try setup.id("old"), try setup.id("newer")], true)
        setup.model.mark([try setup.id("new")], false)
        #expect(setup.marked == ["changed", "newer", "old", "a", "b"])
        let revision = setup.model.revision
        setup.model.direction = .upload
        #expect(setup.marked.count == 5 && setup.model.revision == revision)

        setup.model.direction = .download
        #expect(setup.marked == ["newer", "old", "a", "b"] && setup.model.marks?.direction == .download)
        #expect(setup.model.marks?.totals.deleted.isEmpty == true && setup.model.revision > revision)
        setup.model.direction = .upload
        #expect(setup.marked == ["changed", "new"])
    }

    @Test("Marks what is chosen or all that a filter shows, and takes no marks without a result")
    func marks() async throws {
        let setup = try Setup()
        setup.model.mark([0], true)
        setup.model.toggle([0])
        setup.model.markAll(.all, true)
        #expect(setup.model.marks == nil && setup.model.revision == 0)
        try await setup.compare()

        let revision = setup.model.revision
        setup.model.markAll(.extra, true)
        #expect(setup.marked == ["changed", "new", "old", "a", "b"] && setup.model.revision == revision + 1)
        setup.model.toggle([try setup.id("a"), try setup.id("b")])
        #expect(setup.marked == ["changed", "new"] && setup.model.revision == revision + 2)
        setup.model.markAll(.all, false)
        #expect(setup.marked.isEmpty)
    }

    @Test("Uploads what is marked and nothing else, once however many times it is asked, and compares again by itself")
    func synchronizes() async throws {
        let setup = try Setup()
        try setup.bench.file("same", here: Self.new, there: Self.new)
        try await setup.compare()
        #expect(setup.model.filesToCheck(includingSame: true) == 1)
        setup.model.mark([try setup.id("old")], true)
        let asked = try #require(setup.model.marks)
        let result = setup.model.resultID

        let id = try #require(setup.model.synchronize(asked))
        #expect(setup.model.synchronize(asked) == nil && setup.bench.queue.items.count == 1)
        #expect(setup.model.carrying == id && setup.model.carried?.id == id && setup.model.isCarryingOut)
        // Nothing changes under what is being carried out.
        setup.model.direction = .download
        setup.model.markAll(.all, false)
        setup.model.compare()
        setup.model.checkContents(includingSame: true)
        #expect(setup.model.direction == .upload && setup.model.marks == asked && setup.model.resultID == result && setup.result != nil)

        #expect(await SyncBench.eventually { setup.model.carrying == nil && setup.result != nil })
        #expect(setup.model.resultID > result)
        #expect(setup.result?.differences.count == 1)
        #expect(setup.marked.isEmpty)
        #expect(setup.bench.there == ["changed 5", "new 5", "newer 5", "same 5"])
        #expect(Set(setup.bench.removals) == ["old/a", "old/b", "old/"])
        #expect(!setup.model.isCarryingOut && setup.model.carried == nil)
        #expect(setup.bench.queue.items.count == 1)
    }

    @Test("Downloads what is marked from the server into this Mac")
    func downloads() async throws {
        let setup = try Setup()
        try await setup.compare()
        setup.model.direction = .download
        _ = try setup.synchronize()
        #expect(await SyncBench.eventually { setup.model.carrying == nil && setup.result != nil })
        #expect(setup.bench.here == ["changed 5", "new 5", "newer 5", "old", "old/a 3", "old/b 3"])
        #expect(setup.bench.removals.isEmpty && setup.bench.trashedNames.isEmpty)
    }

    @Test("Carries out nothing that is not what was marked when the person was asked")
    func refusesOtherMarks() async throws {
        let setup = try Setup()
        try await setup.compare()
        let asked = try #require(setup.model.marks)
        setup.model.mark([try setup.id("old")], true)
        #expect(setup.model.synchronize(asked) == nil)
        setup.model.direction = .download
        #expect(setup.model.synchronize(asked) == nil)
        setup.model.markAll(.all, false)
        let none = try #require(setup.model.marks)
        #expect(setup.model.synchronize(none) == nil)
        #expect(setup.model.carrying == nil && setup.bench.queue.items.isEmpty)

        setup.model.direction = .upload
        try setup.bench.file("later", here: Self.new)
        setup.model.compare()
        #expect(setup.model.marks == nil && setup.model.synchronize(asked) == nil)
        #expect(await SyncBench.eventually { setup.result != nil })
        #expect(setup.model.synchronize(asked) == nil && setup.bench.queue.items.isEmpty)
    }

    @Test("Carries out nothing without the server the folders were compared on")
    func needsTheServer() async throws {
        let setup = try Setup()
        try await setup.compare()
        let marks = try #require(setup.model.marks)
        setup.bench.queue.connected(setup.bench.session, server: .named("other"))
        setup.model.connected(setup.bench.session, server: .named("other"))
        #expect(setup.model.synchronize(marks) == nil)
        setup.bench.queue.connectionLost()
        #expect(setup.model.synchronize(marks) == nil)
        #expect(setup.model.carrying == nil && setup.bench.queue.items.isEmpty)
        // The marks are still there for when it is connected again.
        setup.bench.queue.connected(setup.bench.session, server: .named("server"))
        #expect(setup.model.synchronize(marks) != nil)
        #expect(await SyncBench.eventually { !setup.model.isCarryingOut })
    }

    @Test("Does not compare again by itself when something failed, and does when asked")
    func showsFailures() async throws {
        let setup = try Setup()
        try await setup.compare()
        setup.model.mark([try setup.id("old")], true)
        chmod(setup.bench.url("new").path, 0)
        let result = setup.model.resultID
        let id = try setup.synchronize()
        let report = try await setup.bench.report(id)
        try await Task.sleep(for: .milliseconds(100))
        #expect(report.failureCount == 1 && report.pendingDeletions == 3 && setup.bench.removals.isEmpty)
        #expect(setup.model.carrying == id && setup.model.carried?.state == .finished(report) && !setup.model.isCarryingOut)
        #expect(setup.model.resultID == result)
        // What is on screen is no longer so: nothing more is done with it.
        let marks = try #require(setup.model.marks)
        #expect(setup.model.synchronize(marks) == nil && setup.model.matchDates() == nil)

        chmod(setup.bench.url("new").path, 0o600)
        try await setup.compare()
        #expect(setup.model.carrying == nil && setup.marked == ["new"])
    }

    @Test("Does not compare again by itself when it is stopped, taken out or interrupted, nor while it is paused", arguments: [0, 1, 2])
    func showsWhatWasCut(how: Int) async throws {
        let setup = try Setup()
        try await setup.compare()
        let result = setup.model.resultID
        setup.bench.server.holdsReplies = { if case .write = $0 { true } else { false } }
        let id = try setup.synchronize()
        #expect(await SyncBench.eventually { setup.bench.server.heldCount > 0 })
        setup.bench.queue.pause(id)
        #expect(setup.model.isCarryingOut)
        setup.bench.server.holdsReplies = nil
        setup.bench.transport.release(setup.bench.server.takeHeld())
        #expect(await SyncBench.eventually { setup.bench.state(id) == .paused })
        #expect(setup.model.isCarryingOut)
        setup.model.compare()
        #expect(setup.model.carrying == id && setup.model.resultID == result)
        switch how {
        case 0:
            setup.bench.queue.stop(id)
        case 1:
            setup.bench.queue.remove(id)
        default:
            setup.bench.queue.resume(id)
            setup.bench.queue.connectionLost()
            setup.model.connectionEnded()
        }
        #expect(await SyncBench.eventually { !setup.model.isCarryingOut })
        #expect(setup.model.carrying == id && setup.model.resultID == result && setup.result != nil)
        setup.model.compare()
        #expect(setup.model.carrying == nil && setup.result == nil)
    }

    @Test("Compares again once it finishes after a pause")
    func comparesAfterAPause() async throws {
        let setup = try Setup()
        try await setup.compare()
        setup.bench.server.holdsReplies = { if case .write = $0 { true } else { false } }
        let id = try setup.synchronize()
        #expect(await SyncBench.eventually { setup.bench.server.heldCount > 0 })
        setup.bench.queue.pause(id)
        setup.bench.server.holdsReplies = nil
        setup.bench.transport.release(setup.bench.server.takeHeld())
        #expect(await SyncBench.eventually { setup.bench.state(id) == .paused })
        setup.bench.queue.resume(id)
        #expect(await SyncBench.eventually { setup.model.carrying == nil && setup.result != nil })
        #expect(setup.bench.there.contains("new 5"))
    }

    @Test("Goes on in the queue when the comparison is closed, which does nothing after")
    func closes() async throws {
        let setup = try Setup()
        try await setup.compare()
        let asked = try #require(setup.model.marks)
        let id = try setup.synchronize()
        setup.model.close()
        #expect(setup.model.carrying == nil && setup.model.synchronize(asked) == nil)
        #expect(try await setup.bench.report(id).failureCount == 0)
        try await Task.sleep(for: .milliseconds(50))
        #expect(setup.result != nil)
        #expect(setup.bench.there.contains("new 5"))
    }

    // `same` holds the same on both sides with another date, and `other` does not.
    private static func withDates() throws -> Setup {
        let setup = try Setup(empty: true)
        for (name, there) in [("same", [1, 2, 3]), ("other", [1, 2, 4])] as [(String, [UInt8])] {
            try Data([1, 2, 3]).write(to: setup.bench.url(name))
            try Fixtures.setModified(setup.bench.url(name), 1_700_000_000)
            setup.bench.server.put(.file(.init(data: there, modified: 1_600_000_000)), at: "/r/" + name)
        }
        return setup
    }

    @Test("Marks again what is left once the contents are read, and gives the identical files the date of the source", arguments: SyncDirection.allCases)
    func matchesDates(_ direction: SyncDirection) async throws {
        let setup = try Self.withDates()
        setup.model.direction = direction
        try await setup.compare()
        #expect(setup.model.matchDates() == nil && setup.model.carrying == nil)
        setup.model.markAll(.all, direction == .download)
        setup.model.checkContents()
        #expect(await SyncBench.eventually { setup.model.contentEnd != nil })
        #expect(setup.result?.differences.count == 1 && setup.model.marks?.comparison == setup.result)
        #expect(setup.marked == (direction == .upload ? ["other"] : []))

        let id = try #require(setup.model.matchDates())
        #expect(setup.model.carrying == id && setup.model.carried?.kind == .setDates)
        #expect(setup.model.matchDates() == nil && setup.bench.queue.items.count == 1)
        #expect(await SyncBench.eventually { setup.model.carrying == nil && setup.result != nil })
        #expect(setup.result?.differences.count == 1 && setup.result?.sameFiles == 1)
        #expect(setup.bench.there == ["other 3", "same 3"])
    }

    @Test("Goes back to the result there was, with its marks, when comparing again to read the contents does not end", arguments: [0, 1, 2])
    func leavesTheMarks(how: Int) async throws {
        let setup = try Self.withDates()
        try setup.bench.file("equal", here: Self.new, there: Self.new)
        try await setup.compare()
        setup.model.mark([try setup.id("same")], false)
        let result = setup.model.resultID
        setup.bench.server.holdsReplies = { if case .readDirectory = $0 { true } else { false } }
        if how == 2 {
            try FileManager.default.removeItem(at: setup.bench.folder)
        }
        setup.model.checkContents(includingSame: true)
        guard case .running = setup.model.state else {
            Issue.record("It does not compare again: \(setup.model.state)")
            return
        }
        // Nothing is marked meanwhile, and what there was is still there.
        setup.model.markAll(.all, true)
        #expect(setup.model.rows(.all).count == 2 && setup.marked.isEmpty)
        switch how {
        case 0:
            #expect(await SyncBench.eventually { setup.bench.server.heldCount > 0 })
            setup.model.cancel()
        case 1:
            #expect(await SyncBench.eventually { setup.bench.server.heldCount > 0 })
            setup.model.connectionEnded()
        default:
            setup.bench.server.holdsReplies = nil
            setup.bench.transport.release(setup.bench.server.takeHeld())
        }
        #expect(await SyncBench.eventually { setup.result != nil })
        #expect(setup.marked == ["other"] && setup.model.resultID == result)
        let expected: ComparisonModel.ContentEnd? = [nil, .connectionLost, .failed(.unreadable(.local, .failed(.browse(.notFound))))][how]
        #expect(setup.model.contentEnd == expected)
    }

    @Test("Marks in a hundred thousand rows without holding the window")
    func marksManyRows() async throws {
        var builder = ComparisonBuilder()
        builder.add("new/", .onlyLocal)
        for file in 0..<50_000 {
            builder.add("new/\(file)", .onlyLocal, here: (1, 1))
        }
        for file in 0..<50_000 {
            builder.add("old\(file)", .onlyRemote, there: (1, 1))
        }
        let setup = try Setup(empty: true)
        await setup.model.show(builder.comparison)
        let clock = ContinuousClock()
        var times: [(String, Duration)] = []
        func measure(_ what: String, _ work: () -> Void) {
            times.append((what, clock.measure(work)))
        }
        measure("a folder of 50,000") { setup.model.mark([0], false) }
        measure("one file") { setup.model.mark([1], true) }
        measure("a filter of 50,000") { setup.model.markAll(.extra, true) }
        measure("everything") { setup.model.markAll(.all, true) }
        measure("the question") { _ = SyncQuestion(setup.model.marks!) }
        measure("the plan") { _ = SyncPlan(setup.model.marks!) }
        measure("the direction") { setup.model.direction = .download }
        measure("a folder after it") { setup.model.mark([0], true) }
        if ProcessInfo.processInfo.environment["MEASURE"] != nil {
            for (what, took) in times {
                print("MEASURE marking in 100,000 rows, \(what): \(took)")
            }
        }
        #expect(times.filter { $0.0 != "the plan" }.allSatisfy { $0.1 < .seconds(2) })
        #expect(setup.model.marks?.totals.deleted.files == 50_000)
    }
}
