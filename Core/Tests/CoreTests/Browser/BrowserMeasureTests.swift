// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

// The clock is the result here: everything these measure is checked by counting in the tests that always run.
@Suite(
    "Measures of the panes and the server picker",
    .enabled(if: ProcessInfo.processInfo.environment["MEASURE"] != nil),
    .serialized
)
struct BrowserMeasureTests {
    // Times each round of a walk, whose own time to hand back is a twentieth of a second, and returns the longest.
    private static func longestRound(of walk: inout DeletionWalk, on source: any DirectorySource) throws -> Duration {
        let stop = StopFlag()
        var longest: Duration = .zero
        while !walk.isFinished {
            let start = ContinuousClock.now
            try walk.advance(on: source, stop: stop)
            longest = max(longest, ContinuousClock.now - start)
        }
        return longest
    }

    @Test("Measures the longest round of deleting a tree of 2,000 levels")
    func measuresDeepRounds() throws {
        let source = MemorySource()
        source.addFile("/t" + String(repeating: "/d", count: 2_000) + "/f")
        var walk = DeletionWalk(items: [MemorySource.path("/t")], in: .root, limits: DeletionWalk.Limits(budget: 0.05))

        let longest = try Self.longestRound(of: &walk, on: source)

        print("MEASURE longest round of a tree of 2,000 levels: \(longest)")
        #expect(longest < .milliseconds(300))
    }

    @Test("Measures the longest round of deleting a thousand folders with calls of 2 ms")
    func measuresRoundsOfManyCalls() throws {
        let source = MemorySource()
        source.busyDelay = .milliseconds(2)
        for index in 0..<1_000 {
            source.addDirectory("/a/d\(index)")
        }
        var walk = DeletionWalk(items: [MemorySource.path("/a")], in: .root, limits: DeletionWalk.Limits(budget: 0.05))

        let longest = try Self.longestRound(of: &walk, on: source)

        print("MEASURE longest round of a thousand folders with calls of 2 ms: \(longest)")
        #expect(longest < .milliseconds(300))
    }

    @Test("Measures working out the rows of a thousand sites and a thousand names")
    func measuresThePicker() throws {
        let sites = try (0..<1_000).map { try SavedSite(name: "site \($0)", target: try ConnectionTarget(parsing: "u@h\($0).example")) }
        let aliases = (0..<1_000).map { "alias\($0)" }

        let took = ContinuousClock().measure {
            _ = ServerPicker.rows(query: "a", sites: sites, recents: [], aliases: aliases)
        }

        print("MEASURE rows of a thousand sites and a thousand names: \(took)")
        #expect(took < .milliseconds(500))
    }

    @Test("Measures finding one new row, and marking the names that look alike, among a hundred thousand")
    func measuresManyRows() throws {
        let before = try (0..<100_000).map { index in
            FileItem(name: try #require(FileName(Array("file \(index)".utf8))), attributes: FileAttributes(permissions: 0o100644))
        }
        let after = before + [FileItem(name: try #require(FileName(Array("new".utf8))), attributes: FileAttributes(permissions: 0o100644))]

        let finding = ContinuousClock().measure { _ = RowChanges(from: before, to: after) }
        let marking = ContinuousClock().measure { _ = FileItem.markingLookalikes(before) }

        print("MEASURE among a hundred thousand rows: one new \(finding), the names that look alike \(marking)")
        #expect(finding < .seconds(10))
        #expect(marking < .seconds(10))
    }

    @Test("Measures changing the permissions of four thousand rows")
    @MainActor
    func measuresPermissions() async throws {
        let source = MemorySource()
        for index in 0..<4_000 {
            source.addFile("/d/f\(index)", mode: 0o644)
        }
        let worker = Worker(name: "measure permissions")
        defer { worker.shutDown() }
        let confined = Confined<any DirectorySource>(on: worker)
        try await worker.run { confined.value = source }
        let pane = PaneModel(worker: worker)
        await pane.attach(confined, at: MemorySource.path("/d"))
        let operations = PaneOperations(pane: pane, side: .remote)
        let names = Set(pane.items.map(\.name))

        let start = ContinuousClock.now
        await operations.setPermissions(PermissionChange(touched: 0o002, values: 0o002), of: names)
        let took = ContinuousClock.now - start

        print("MEASURE changing the permissions of four thousand rows: \(took)")
        #expect(pane.items.count == 4_000)
        #expect(took < .seconds(10))
    }

    @Test("Measures making 20 MiB of random bytes for the tests that copy files")
    func measuresRandomBytes() {
        let took = ContinuousClock().measure { _ = Fixtures.randomBytes(20 << 20) }

        print("MEASURE 20 MiB of random bytes: \(took)")
        #expect(took < .seconds(1))
    }
}
