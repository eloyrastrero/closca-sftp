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

        init(
            empty: Bool = false, remote: String = "/r", readingByItself: UInt64 = 0, mostFiles: Int = 12, contents: ContentRecord = ContentRecord(store: nil),
            on shared: SyncBench? = nil
        ) throws {
            bench = try shared ?? SyncBench()
            if !empty {
                try bench.file("changed", here: ComparisonSyncTests.new, there: ComparisonSyncTests.old)
                try bench.file("new", here: ComparisonSyncTests.new)
                try bench.file("newer", here: ComparisonSyncTests.old, there: ComparisonSyncTests.new)
                try bench.file("old/a", there: ComparisonSyncTests.old)
                try bench.file("old/b", there: ComparisonSyncTests.old)
            }
            model = ComparisonModel(
                local: SyncBench.path(bench.folder), remote: FilePath(absolute: Array(remote.utf8))!, direction: .upload, excluding: .standard,
                session: bench.session, server: .named("server"), hostKey: .usual, source: LocalDirectory(), transfers: bench.queue,
                readingByItself: .init(files: mostFiles, bytes: readingByItself), contents: contents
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

        /// Carries out one row and nothing else, and waits for the comparison it makes by itself.
        func synchronize(only name: String) async throws {
            model.markAll(.all, false)
            model.mark([try id(name)], true)
            _ = try synchronize()
            #expect(await SyncBench.eventually { self.model.carrying == nil && self.result != nil })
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
        #expect(setup.model.filesToCheck(includingSame: true) == 3)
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
        #expect(setup.model.accomplished == .synchronized([.add(1), .replace(1), .delete(2)], .upload))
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
        setup.bench.queue.connected(setup.bench.session, server: .named("other"), hostKey: .usual)
        setup.model.connected(setup.bench.session, server: .named("other"), hostKey: .usual)
        #expect(setup.model.synchronize(marks) == nil)
        setup.bench.queue.connectionLost()
        #expect(setup.model.synchronize(marks) == nil)
        #expect(setup.model.carrying == nil && setup.bench.queue.items.isEmpty)
        // The marks are still there for when it is connected again.
        setup.bench.queue.connected(setup.bench.session, server: .named("server"), hostKey: .usual)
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
        #expect(setup.model.accomplished == nil)
        #expect(setup.model.carrying == id && setup.model.carried?.state == .finished(report) && !setup.model.isCarryingOut)
        #expect(setup.model.resultID == result)
        // What is on screen is no longer so: nothing more is done with it.
        let marks = try #require(setup.model.marks)
        #expect(setup.model.synchronize(marks) == nil)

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

    @Test("Keeps the marks of what is left once the contents are read", arguments: SyncDirection.allCases)
    func keepsMarksOnceRead(_ direction: SyncDirection) async throws {
        let setup = try Self.withDates()
        setup.model.direction = direction
        try await setup.compare()
        setup.model.markAll(.all, direction == .download)
        setup.model.checkContents()
        #expect(await SyncBench.eventually { setup.model.contentEnd != nil })
        #expect(setup.result?.differences.count == 1 && setup.model.marks?.comparison == setup.result)
        // What is left keeps the mark the person gave it, or took from it.
        #expect(setup.marked == (direction == .upload ? [] : ["other"]))
    }

    @Test("Keeps the marks when the contents are read after comparing again, and marks nothing that comes in")
    func keepsMarksWhileReading() async throws {
        let setup = try Self.withDates()
        try Data([1, 2, 3]).write(to: setup.bench.url("equal"))
        try Fixtures.setModified(setup.bench.url("equal"), 1_700_000_000)
        setup.bench.server.put(.file(.init(data: [3, 2, 1], modified: 1_700_000_000)), at: "/r/equal")
        try setup.bench.file("old", there: Self.old)
        try await setup.compare()
        #expect(setup.marked == ["other", "same"])
        setup.model.mark([try setup.id("other")], false)
        setup.model.mark([try setup.id("old")], true)
        // It appears between the two comparisons.
        try setup.bench.file("later", here: Self.new)
        setup.model.checkContents(includingSame: true)
        #expect(await SyncBench.eventually { setup.model.contentEnd != nil })
        #expect(setup.result?.differences.count == 4)
        #expect(setup.marked == ["old"] && !setup.model.hasMoved)
    }

    @Test("Keeps the marks when the person compares again or leaves a name out, also after a comparison cancelled, and not in the other direction")
    func keepsTheMarksWhenAsked() async throws {
        let setup = try Setup()
        try await setup.compare()
        #expect(setup.marked == ["changed", "new"])
        setup.model.toggle([try setup.id("new")])
        setup.model.toggle([try setup.id("a")])
        #expect(setup.marked == ["changed", "old", "a"])

        try await setup.compare()
        #expect(setup.marked == ["changed", "old", "a"])

        setup.model.compare(leavingOut: ExclusionList(typed: "changed"))
        #expect(await SyncBench.eventually { setup.result != nil })
        #expect(setup.model.exclusions.text == "changed")
        #expect(setup.result?.differences.contains { $0.local?.name == Fixtures.name("changed") } == false)
        #expect(setup.marked == ["old", "a"])

        // One that leaves no result loses nothing: the next takes the marks there were before it.
        setup.model.compare()
        setup.model.cancel()
        #expect(setup.model.marks == nil)
        try await setup.compare()
        #expect(setup.marked == ["old", "a"])

        // Going back to a direction starts its marks again, also with no result on screen.
        setup.model.compare()
        setup.model.cancel()
        setup.model.direction = .download
        setup.model.direction = .upload
        try await setup.compare()
        #expect(setup.marked == ["new"])
    }

    @Test("Marks nothing again to be deleted when the comparison after carrying out is cancelled and the person compares")
    func forgetsWhatWasCarriedOut() async throws {
        let setup = try Setup()
        try await setup.compare()
        setup.model.markAll(.all, false)
        setup.model.mark([try setup.id("a")], true)
        // The comparison it makes by itself is cancelled as soon as it begins.
        withObservationTracking {
            _ = setup.model.accomplished
        } onChange: {
            Task { @MainActor in
                setup.model.cancel()
            }
        }
        _ = try setup.synchronize()
        #expect(await SyncBench.eventually { if case .idle = setup.model.state { true } else { false } })
        // The same file is there again.
        try setup.bench.file("old/a", there: Self.old)
        try await setup.compare()
        #expect(setup.result?.differences.contains { $0.remote?.name == Fixtures.name("a") } == true)
        #expect(setup.marked.isEmpty)
    }

    @Test("Takes no mark to another folder the same path leads to by the time it is compared again to read the contents")
    func keepsNoMarksInAnotherFolder() async throws {
        let setup = try Setup(empty: true, remote: "/cur")
        let server = setup.bench.server
        server.put(.link(Array("/r".utf8)), at: "/cur")
        try setup.bench.file("same", here: Self.new, there: Self.new)
        try setup.bench.file("extra", there: Self.old)
        try await setup.compare()
        setup.model.mark([try setup.id("extra")], true)
        for path in server.paths where path.hasPrefix("/r") {
            server.put(try #require(server.node(at: path)), at: "/live" + path.dropFirst(2))
        }
        server.put(.link(Array("/live".utf8)), at: "/cur")
        setup.model.checkContents(includingSame: true)
        #expect(await SyncBench.eventually { setup.model.contentEnd != nil })
        #expect(setup.marked.isEmpty && setup.model.hasMoved)
        if let marks = setup.model.marks, let id = setup.model.synchronize(marks) {
            _ = try await setup.bench.report(id)
        }
        #expect(server.node(at: "/live/extra") != nil && server.node(at: "/r/extra") != nil)
        #expect(await SyncBench.eventually { setup.result != nil })
        // It is said until something else is done, and no longer.
        setup.model.compare()
        #expect(!setup.model.hasMoved)
        #expect(await SyncBench.eventually { setup.result != nil })
        #expect(!setup.model.hasMoved)
    }

    @Test("Starts the marks again, and says so, when the folder is another one by the time it compares by itself")
    func startsAgainInAnotherFolder() async throws {
        let setup = try Setup(empty: true, remote: "/cur")
        let server = setup.bench.server
        server.put(.link(Array("/r".utf8)), at: "/cur")
        for release in ["/r", "/live"] {
            server.put(.folder, at: release)
            server.put(.file(.init(data: [1, 2, 3], modified: UInt32(Self.old.date))), at: release + "/left")
        }
        try setup.bench.file("left", here: Self.new)
        try setup.bench.file("new", here: Self.new)
        try await setup.compare()
        setup.model.mark([try setup.id("left")], false)
        server.holdsReplies = { if case .rename = $0 { true } else { false } }
        _ = try setup.synchronize()
        #expect(await SyncBench.eventually { server.heldCount == 1 })
        server.put(.link(Array("/live".utf8)), at: "/cur")
        server.holdsReplies = nil
        setup.bench.transport.release(server.takeHeld())
        #expect(await SyncBench.eventually { setup.model.carrying == nil && setup.result != nil })
        #expect(setup.marked == ["left", "new"] && setup.model.hasMoved)
        setup.model.checkContents(includingSame: true)
        #expect(!setup.model.hasMoved)
    }

    @Test("Compares again before reading the contents on a server with another key, and keeps no mark", arguments: [false, true])
    func comparesOnAnotherKey(isKnown: Bool) async throws {
        let setup = try Self.withDates()
        // Those with the same size and date were not asked for: they are not read.
        try setup.bench.file("alike", here: Self.new, there: Self.new)
        try await setup.compare()
        setup.model.mark([try setup.id("same")], false)
        setup.model.connected(setup.bench.session, server: .named("server"), hostKey: isKnown ? .named("b") : TransferQueue.HostKey(nil))
        setup.model.checkContents()
        guard case .running = setup.model.state else {
            Issue.record("It does not compare again: \(setup.model.state)")
            return
        }
        #expect(await SyncBench.eventually { setup.model.contentEnd != nil })
        #expect(setup.model.contentEnd == .read(.init(identical: 1, different: 1)))
        #expect(setup.marked == ["other"] && setup.model.hasMoved)
    }

    @Test("Leaves without a mark what the person left so, though it is another one, when it compares by itself after carrying out the rest")
    func remembersWhatWasLeftOut() async throws {
        let setup = try Setup(empty: true)
        for name in ["config.php", "index.php", "touched", "site/a", "site/b"] {
            try setup.bench.file(name, here: Self.new, there: name.contains("/") ? nil : Self.old)
        }
        try await setup.compare()
        #expect(setup.marked == ["config.php", "index.php", "touched", "site", "a", "b"])
        setup.model.mark(try ["config.php", "touched", "b"].map(setup.id), false)
        // One of those left out changes, and another one appears.
        try setup.bench.file("touched", here: (6, Self.new.date))
        try setup.bench.file("later", here: Self.new)
        let id = try setup.synchronize()
        #expect(await SyncBench.eventually { setup.model.carrying == nil && setup.result != nil })
        #expect(setup.bench.state(id).map { if case .finished = $0 { true } else { false } } == true)
        #expect(setup.result?.differences.count == 4)
        #expect(setup.marked == ["later"] && !setup.model.hasMoved)
        // Pressed again, it uploads what is marked and nothing else.
        _ = try setup.synchronize()
        #expect(await SyncBench.eventually { setup.model.carrying == nil && setup.result != nil })
        #expect(setup.bench.there == ["config.php 3", "index.php 5", "later 5", "site", "site/a 5", "touched 3"])
        #expect(setup.marked.isEmpty)
        // Asked for by the person too: what was left out comes back only in a comparison of its own.
        try await setup.compare()
        #expect(setup.marked.isEmpty && setup.result?.differences.isEmpty == false)
    }

    @Test("Goes back to the marks of the direction if it changes while the contents are read")
    func forgetsMarksWhileReading() async throws {
        let setup = try Self.withDates()
        try await setup.compare()
        setup.model.markAll(.all, false)
        setup.bench.server.holdsReplies = { if case .read = $0 { true } else { false } }
        setup.model.checkContents()
        #expect(await SyncBench.eventually { setup.bench.server.heldCount > 0 })
        setup.model.direction = .download
        setup.model.direction = .upload
        setup.bench.server.holdsReplies = nil
        setup.bench.transport.release(setup.bench.server.takeHeld())
        #expect(await SyncBench.eventually { setup.model.contentEnd != nil })
        #expect(setup.marked == ["other"])
    }

    // How many files read are shown as identical.
    private static func identical(_ setup: Setup) -> Int? {
        setup.result?.identical.count
    }

    private static func reads(_ setup: Setup) -> Int {
        setup.bench.server.requests.count { if case .read = $0 { true } else { false } }
    }

    @Test("Does not show again the files found identical when it compares by itself, nor reads them, while nothing of them changes")
    func remembersIdentical() async throws {
        let setup = try Self.withDates()
        try setup.bench.file("n0", here: Self.new)
        try setup.bench.file("n1", here: Self.new)
        try await setup.compare()
        setup.model.checkContents()
        #expect(await SyncBench.eventually { setup.model.contentEnd != nil })
        #expect(Self.identical(setup) == 1)
        let read = Self.reads(setup)
        for name in ["n0", "n1"] {
            try await setup.synchronize(only: name)
            #expect(Self.identical(setup) == 1 && Self.reads(setup) == read)
            #expect(setup.model.contentEnd == nil)
        }
        // Asked for by the person, it takes nothing for known.
        try await setup.compare()
        #expect(Self.identical(setup) == 0 && setup.model.filesToCheck(includingSame: false) == 2)
    }

    // A clone: a dozen texts with the date of today here and CR LF there, some of them changed.
    private static func clone(
        changed: Set<Int> = [], readingByItself: UInt64 = 0, mostFiles: Int = 12, contents: ContentRecord = ContentRecord(store: nil)
    ) throws -> Setup {
        let setup = try Setup(empty: true, readingByItself: readingByItself, mostFiles: mostFiles, contents: contents)
        for index in 0..<12 {
            let there = changed.contains(index) ? "a\r\nB\r\n" : "a\r\nb\r\n"
            try Data("a\nb\n".utf8).write(to: setup.bench.url("t\(index)"))
            try Fixtures.setModified(setup.bench.url("t\(index)"), 1_700_000_000)
            setup.bench.server.put(.file(.init(data: Array(there.utf8), modified: 1_600_000_000)), at: "/r/t\(index)")
        }
        return setup
    }

    @Test("Takes out the texts that only have other line endings, and marks nothing for its date then")
    func takesOutTheSameText() async throws {
        let setup = try Self.clone(changed: [3])
        try setup.bench.file("new", here: Self.new)
        try await setup.compare()
        #expect(setup.marked.count == 13 && setup.model.filesToCheck(includingSame: false) == 12)
        setup.model.checkContents()
        #expect(await SyncBench.eventually { setup.model.contentEnd != nil })
        #expect(setup.model.contentEnd == .read(.init(sameText: 11, different: 1)))
        #expect(setup.result?.sameText.count == 11 && Self.identical(setup) == 0 && setup.result?.differences.count == 2)
        #expect(setup.result?.datesSayNothing == true && setup.marked == ["new"])
        #expect(!setup.bench.server.requests.contains { if case .setStat = $0 { true } else { false } })
    }

    @Test("Remembers the texts with other line endings when it compares by itself, and shows one again if it changes")
    func remembersTheSameText() async throws {
        let setup = try Self.clone()
        try setup.bench.file("n0", here: Self.new)
        try setup.bench.file("n1", here: Self.new)
        try await setup.compare()
        setup.model.checkContents()
        #expect(await SyncBench.eventually { setup.model.contentEnd != nil })
        let read = Self.reads(setup)
        try await setup.synchronize(only: "n0")
        #expect(setup.result?.sameText.count == 12 && Self.reads(setup) == read && setup.marked.isEmpty)
        // The same bytes and date, written again.
        try Data("a\nb\n".utf8).write(to: setup.bench.url("t5"))
        try Fixtures.setModified(setup.bench.url("t5"), 1_700_000_000)
        try await setup.synchronize(only: "n1")
        #expect(setup.result?.sameText.count == 11 && setup.result?.differences.count == 1)
        #expect(setup.marked.isEmpty)
        #expect(setup.bench.there.count { $0.hasPrefix("t") && $0.hasSuffix(" 6") } == 12)
    }

    @Test("Reads the contents by itself once it has compared, up to the bytes it was told, and says what was done all the same")
    func readsByItself() async throws {
        // Twelve of six bytes.
        for (most, files, reads) in [(72, 12, true), (71, 12, false), (72, 11, false)] as [(UInt64, Int, Bool)] {
            let setup = try Self.clone(changed: [3], readingByItself: most, mostFiles: files)
            // It says already that it is different: it is not one of those to read.
            try setup.bench.file("size", here: (100, 1_600_000_000), there: (1, 1_700_000_000))
            try setup.bench.file("new", here: Self.new)
            setup.model.compare()
            #expect(await SyncBench.eventually { setup.result != nil && (!reads || setup.model.contentEnd != nil) })
            #expect(setup.model.contentEnd == (reads ? .read(.init(sameText: 11, different: 2)) : nil))
            #expect(setup.marked.count == (reads ? 1 : 13))
            guard reads else {
                try await Task.sleep(for: .milliseconds(100))
                #expect(Self.reads(setup) == 0 && setup.model.contentEnd == nil)
                continue
            }
            let marks = try #require(setup.model.marks)
            #expect(setup.model.synchronize(marks) != nil)
            #expect(await SyncBench.eventually { setup.model.carrying == nil && setup.model.contentEnd != nil && setup.result != nil })
            // Only the one that is different is read again.
            #expect(setup.model.contentEnd == .read(.init(different: 2)) && setup.result?.sameText.count == 11)
            #expect(setup.model.accomplished == .synchronized(marks.totals.actions, .upload))
            #expect(setup.marked.isEmpty && setup.result?.differences.count == 2)
        }
    }

    @Test("Keeps what the person marked after knowing that the dates say nothing, when comparing again or leaving a name out")
    func keepsMarksPutAfterKnowing() async throws {
        let setup = try Self.clone(changed: [3, 5], readingByItself: 1_000)
        setup.model.compare()
        #expect(await SyncBench.eventually { setup.model.contentEnd != nil })
        #expect(setup.marked.isEmpty)
        setup.model.mark([try setup.id("t3")], true)
        setup.model.compare()
        #expect(await SyncBench.eventually { setup.model.contentEnd != nil && setup.result != nil })
        #expect(setup.marked == ["t3"] && setup.result?.datesSayNothing == true)
        setup.model.compare(leavingOut: ExclusionList(typed: "x"))
        #expect(await SyncBench.eventually { setup.model.contentEnd != nil && setup.result != nil })
        #expect(setup.marked == ["t3"])
    }

    @Test("Marks nothing for its date after knowing that the dates say nothing, though the contents are not read again", arguments: [true, false])
    func doesNotTrustDatesAgain(cancels: Bool) async throws {
        let setup = try Self.clone(changed: [3], readingByItself: cancels ? 1_000 : 0)
        setup.model.compare()
        if !cancels {
            #expect(await SyncBench.eventually { setup.result != nil })
            setup.model.checkContents()
        }
        #expect(await SyncBench.eventually { setup.model.contentEnd != nil })
        #expect(setup.marked.isEmpty)
        setup.bench.server.holdsReplies = { if case .read = $0 { true } else { false } }
        setup.model.compare()
        if cancels {
            #expect(await SyncBench.eventually { setup.bench.server.heldCount > 0 })
            setup.model.cancel()
        }
        #expect(await SyncBench.eventually { setup.result != nil })
        #expect(setup.result?.differences.count == 12 && setup.marked.isEmpty && setup.result?.datesSayNothing == true)
        for direction in SyncDirection.allCases {
            setup.model.direction = direction
            #expect(setup.marked.isEmpty)
        }
        setup.bench.server.holdsReplies = nil
        setup.bench.transport.release(setup.bench.server.takeHeld())
    }

    @Test("Shows what the sizes and the dates say when the reading it does by itself is cancelled")
    func cancelsReadingByItself() async throws {
        let setup = try Self.clone(readingByItself: 1_000)
        setup.bench.server.holdsReplies = { if case .read = $0 { true } else { false } }
        setup.model.compare()
        #expect(await SyncBench.eventually { setup.bench.server.heldCount > 0 })
        guard case .checking = setup.model.state else {
            Issue.record("It does not say that it is reading: \(setup.model.state)")
            return
        }
        setup.model.cancel()
        #expect(setup.result?.differences.count == 12 && setup.marked.count == 12 && setup.model.contentEnd == nil)
        setup.bench.server.holdsReplies = nil
        setup.bench.transport.release(setup.bench.server.takeHeld())
        setup.model.checkContents()
        #expect(await SyncBench.eventually { setup.model.contentEnd == .read(.init(sameText: 12)) })
    }

    // Another window on the same folders, which reads by itself, with the record the app keeps on the disk.
    private static func window(_ setup: Setup, _ folder: URL) async throws -> Setup {
        let next = try Setup(empty: true, readingByItself: 1_000, contents: ContentRecord(store: SiteStore(folder: folder)), on: setup.bench)
        next.model.compare()
        #expect(await SyncBench.eventually { next.result != nil })
        return next
    }

    @Test("Reads nothing again in a window opened later, marks nothing for what it remembers, and shows at once what has changed since")
    func remembersBetweenWindows() async throws {
        let folder = try Fixtures.folder("record")
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try Self.clone(changed: [3], readingByItself: 1_000, contents: ContentRecord(store: SiteStore(folder: folder)))
        first.model.compare()
        #expect(await SyncBench.eventually { first.model.contentEnd == .read(.init(sameText: 11, different: 1)) })
        let read = Self.reads(first)

        let second = try await Self.window(first, folder)
        #expect(second.result?.sameText.count == 11 && second.result?.differences.count == 1 && second.marked.isEmpty)
        // Only the one that is different: its six bytes and where it ends.
        #expect(Self.reads(first) == read + 2)

        // One more changed there, with the same size and another date.
        first.bench.server.put(.file(.init(data: Array("a\r\nC\r\n".utf8), modified: 1_600_000_001)), at: "/r/t7")
        let third = try await Self.window(first, folder)
        #expect(third.result?.sameText.count == 10)
        #expect(third.result?.differences.map { $0.local?.name } == [Fixtures.name("t3"), Fixtures.name("t7")])
    }

    @Test("Shows when asked to compare again what changed with the same size and date, which nothing else tells, and does not forget it")
    func readsAgainWhenAsked() async throws {
        let folder = try Fixtures.folder("record")
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try Self.clone(readingByItself: 1_000, contents: ContentRecord(store: SiteStore(folder: folder)))
        first.model.compare()
        #expect(await SyncBench.eventually { first.model.contentEnd != nil })
        first.bench.server.put(.file(.init(data: Array("a\r\nC\r\n".utf8), modified: 1_600_000_000)), at: "/r/t7")

        let second = try await Self.window(first, folder)
        #expect(second.result?.sameText.count == 12)
        second.model.compare()
        #expect(await SyncBench.eventually { second.model.contentEnd != nil && second.result != nil })
        #expect(second.model.contentEnd == .read(.init(sameText: 11, different: 1)))

        let third = try await Self.window(first, folder)
        #expect(third.result?.sameText.count == 11 && third.result?.differences.map { $0.local?.name } == [Fixtures.name("t7")])
    }

    @Test("Does not hide again what a window found different because another one still took it for known")
    func doesNotKeepWhatItDidNotRead() async throws {
        let folder = try Fixtures.folder("record")
        defer { try? FileManager.default.removeItem(at: folder) }
        let record = ContentRecord(store: SiteStore(folder: folder))
        let first = try Self.clone(changed: [3], readingByItself: 1_000, contents: record)
        first.model.compare()
        #expect(await SyncBench.eventually { first.model.contentEnd != nil })
        first.bench.server.put(.file(.init(data: Array("a\r\nC\r\n".utf8), modified: 1_600_000_000)), at: "/r/t7")
        let second = try Setup(empty: true, readingByItself: 1_000, contents: record, on: first.bench)
        second.model.compare()
        #expect(await SyncBench.eventually { second.model.contentEnd != nil })
        second.model.compare()
        #expect(await SyncBench.eventually { second.model.contentEnd == .read(.init(sameText: 10, different: 2)) })
        // The first one shows its old result still, and reads what is left in it.
        #expect(first.result?.sameText.count == 11)
        first.model.checkContents()
        #expect(await SyncBench.eventually { first.model.contentEnd == .read(.init(different: 1)) })
        let third = try await Self.window(first, folder)
        #expect(third.result?.differences.map { $0.local?.name } == [Fixtures.name("t3"), Fixtures.name("t7")])
    }

    @Test("Reads everything when asked to, taking nothing for known")
    func readsEverything() async throws {
        let setup = try Self.clone(readingByItself: 1_000)
        try setup.bench.file("alike", here: (1, 1_600_000_000))
        setup.bench.server.put(.file(.init(data: Array(try Data(contentsOf: setup.bench.url("alike"))), modified: 1_600_000_000)), at: "/r/alike")
        setup.model.compare()
        #expect(await SyncBench.eventually { setup.model.contentEnd != nil })
        #expect(setup.result?.sameText.count == 12 && setup.result?.sameFiles == 1)
        setup.bench.server.put(.file(.init(data: Array("a\r\nC\r\n".utf8), modified: 1_600_000_000)), at: "/r/t7")
        setup.model.checkContents(includingSame: true)
        #expect(await SyncBench.eventually { setup.model.contentEnd == .read(.init(identical: 1, sameText: 11, different: 1)) })
        #expect(setup.result?.differences.map { $0.local?.name } == [Fixtures.name("t7")] && setup.result?.identicalSame == 1)
        // Once more, and nothing of it is taken for known either.
        setup.model.checkContents(includingSame: true)
        #expect(setup.model.contentEnd == nil)
        #expect(await SyncBench.eventually { setup.model.contentEnd == .read(.init(identical: 1, sameText: 11, different: 1)) })
    }

    @Test("Takes nothing for known after asking to compare again, until the contents are read")
    func trustsNothingUntilRead() async throws {
        let setup = try Self.clone()
        try await setup.compare()
        setup.model.checkContents()
        #expect(await SyncBench.eventually { setup.model.contentEnd != nil })
        try await setup.compare()
        #expect(setup.result?.differences.count == 12)
        setup.model.compare(leavingOut: ExclusionList(typed: "x"))
        #expect(await SyncBench.eventually { setup.result != nil })
        #expect(setup.result?.differences.count == 12)
        setup.model.checkContents()
        #expect(await SyncBench.eventually { setup.model.contentEnd != nil })
        setup.model.compare(leavingOut: ExclusionList(typed: "y"))
        #expect(await SyncBench.eventually { setup.result != nil })
        #expect(setup.result?.differences.isEmpty == true && setup.result?.sameText.count == 12)
    }

    enum Touch: CaseIterable, Sendable {
        case thereDate, hereDate, thereSize, bytes, replaced
    }

    @Test("Shows again a file found identical that changed since, though its size and date are the ones it had", arguments: Touch.allCases)
    func forgetsIdenticalThatChanged(_ touch: Touch) async throws {
        let setup = try Self.withDates()
        try setup.bench.file("new", here: Self.new)
        try await setup.compare()
        setup.model.checkContents()
        #expect(await SyncBench.eventually { setup.model.contentEnd != nil })
        #expect(Self.identical(setup) == 1)
        let url = setup.bench.url("same")
        switch touch {
        case .thereDate: setup.bench.server.put(.file(.init(data: [1, 2, 3], modified: 1_600_000_001)), at: "/r/same")
        case .hereDate: try Fixtures.setModified(url, 1_700_000_001)
        case .thereSize: setup.bench.server.put(.file(.init(data: [1, 2, 3, 4], modified: 1_600_000_000)), at: "/r/same")
        case .bytes:
            let file = try FileHandle(forWritingTo: url)
            try file.write(contentsOf: Data([9, 9, 9]))
            try file.close()
            try Fixtures.setModified(url, 1_700_000_000)
        case .replaced:
            try FileManager.default.removeItem(at: url)
            try Data([1, 2, 3]).write(to: url)
            try Fixtures.setModified(url, 1_700_000_000)
        }
        try await setup.synchronize(only: "new")
        #expect(Self.identical(setup) == 0 && setup.result?.differences.count == 2)
    }

    @Test("Says what was carried out until something else is done", arguments: [0, 1, 2, 3])
    func forgetsWhatItDid(how: Int) async throws {
        let setup = try Self.withDates()
        try setup.bench.file("new", here: Self.new)
        try await setup.compare()
        setup.model.markAll(.all, false)
        setup.model.mark([try setup.id("new")], true)
        _ = try setup.synchronize()
        #expect(await SyncBench.eventually { setup.model.carrying == nil && setup.result != nil })
        #expect(setup.model.accomplished == .synchronized([.add(1)], .upload))
        // Marking takes nothing away: the rows would move under the pointer.
        setup.model.markAll(.all, true)
        #expect(setup.model.accomplished != nil)
        switch how {
        case 0: setup.model.compare()
        case 1: setup.model.direction = .download
        case 2: setup.model.checkContents()
        default: _ = try setup.synchronize()
        }
        #expect(setup.model.accomplished == nil)
        #expect(await SyncBench.eventually { setup.result != nil && !setup.model.isCarryingOut })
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
        measure("the plan") { _ = SyncPlan(setup.model.marks!, at: .somewhere) }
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
