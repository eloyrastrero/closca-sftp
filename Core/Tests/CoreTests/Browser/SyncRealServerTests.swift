// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os
import Testing
@testable import Browser
@testable import Core

@Suite("Making two folders alike with the sftp-server of this Mac", .timeLimit(.minutes(10)))
@MainActor
struct SyncRealServerTests {
    // Two trees with something of everything that can be carried out, and the names of an accent written both ways.
    private final class Trees {
        let here: URL
        let there: URL
        let trash: URL
        let bench: SFTPServerBench
        let queue: TransferQueue
        private(set) var place: SyncPlace!
        nonisolated let trashed = OSAllocatedUnfairLock(initialState: 0)

        @MainActor
        init() throws {
            here = try Fixtures.folder("alike-here")
            there = try Fixtures.folder("alike-there")
            trash = try Fixtures.folder("alike-trash")
            bench = try SFTPServerBench()
            let (trash, trashed) = (trash, trashed)
            queue = TransferQueue(
                local: PaneModel(worker: Worker(name: "local")), remote: PaneModel(worker: Worker(name: "remote")), log: { _ in },
                silenceNotice: CopyRunner.silenceNotice,
                localDirectory: LocalDirectory {
                    try FileManager.default.moveItem(at: $0, to: trash.appendingPathComponent(UUID().uuidString))
                    trashed.withLock { $0 += 1 }
                }
            )
            queue.connected(bench.session, server: .named("server"), hostKey: .usual)
            for (side, other) in [(here, "there"), (there, "here")] {
                let isHere = side == here
                for (name, size, date) in [
                    ("same", 10, 1_700_000_000), ("d/size", isHere ? 10 : 20, isHere ? 1_700_000_000 : 1_600_000_000),
                    ("d/date", 10, isHere ? 1_700_000_000 : 1_600_000_000), ("d/newer-there", 10, isHere ? 1_600_000_000 : 1_700_000_000),
                    ("not-\(other)", 10, 1_650_000_000), ("d/not-\(other)/in/deep", 70_000, 1_650_000_000), ("d/not-\(other)/a b", 0, 1_650_000_000),
                    (isHere ? "cancio\u{301}n/e\u{301}" : "canci\u{F3}n/\u{E9}", isHere ? 5 : 6, isHere ? 1_700_000_000 : 1_600_000_000),
                ] as [(String, Int, Int)] {
                    let url = side.appendingPathComponent(name)
                    try FileManager.default.createDirectory(atPath: url.deletingLastPathComponent().path, withIntermediateDirectories: true)
                    try Data(Fixtures.randomBytes(size)).write(to: url)
                    try Fixtures.setModified(url, date)
                }
                try FileManager.default.createDirectory(at: side.appendingPathComponent("empty-not-\(other)"), withIntermediateDirectories: false)
            }
        }

        deinit {
            [here, there, trash].forEach { try? FileManager.default.removeItem(at: $0) }
        }

        @MainActor
        func compare() async throws -> FolderComparison {
            place = try await SyncBench.place(SyncBench.path(here), SyncBench.path(there), bench.session)
            return try await SyncBench.compare(place, bench.session)
        }

        @MainActor
        func carryOut(_ plan: SyncPlan) async throws -> TransferQueue.Report {
            let id = try #require(queue.synchronize(plan))
            var report: TransferQueue.Report?
            let ended = await SyncBench.eventually { [self] in
                if case .finished(let ended)? = queue.items.first(where: { $0.id == id })?.state {
                    report = ended
                }
                return report != nil
            }
            #expect(ended)
            return try #require(report)
        }
    }

    @Test("Leaves no difference after carrying out everything", arguments: SyncDirection.allCases)
    func leavesNoDifference(_ direction: SyncDirection) async throws {
        let trees = try Trees()
        let comparison = try await trees.compare()
        let plan = SyncBench.everything(comparison, direction, at: trees.place)
        #expect(plan.copies.count == 7 && plan.folders.count == 3 && plan.deletions.count == 6)

        let report = try await trees.carryOut(plan)

        #expect(report.failures.isEmpty)
        #expect(report.done == 7 && report.deleted == 6)
        #expect(try await trees.compare().differences.isEmpty)
        // One folder whole, one file and one empty folder; on the server nothing is.
        #expect(trees.trashed.withLock { $0 } == (direction == .upload ? 0 : 3))
        let (source, destination) = direction == .upload ? (trees.here, trees.there) : (trees.there, trees.here)
        for name in ["same", "d/size", "d/date", "d/newer-there"] where name != "same" {
            #expect(try Data(contentsOf: source.appendingPathComponent(name)) == Data(contentsOf: destination.appendingPathComponent(name)))
        }
        #expect(Fixtures.names(in: destination).filter { $0.hasPrefix("canci") }.count == 1)
        #expect(!Fixtures.names(in: destination).contains { $0.hasSuffix(".part") })
    }

    @Test("Leaves only what was there and not here, and what is newer there, with the marks it starts with")
    func leavesWhatWasNotMarked() async throws {
        let trees = try Trees()
        let comparison = try await trees.compare()
        let report = try await trees.carryOut(SyncPlan(SyncMarks(comparison, .upload), at: trees.place))
        #expect(report.failures.isEmpty && report.deleted == 0 && report.pendingDeletions == 0)
        let left = try await trees.compare().differences
        #expect(Set(left.map { String(decoding: ($0.local ?? $0.remote)!.name.bytes, as: UTF8.self) }) == [
            "newer-there", "not-here", "in", "deep", "a b", "empty-not-here",
        ])
        #expect(left.allSatisfy { $0.finding == .onlyRemote || $0.finding == .date })
    }

    @Test("Gives the date of the source with lsetstat, and compares nothing different after", arguments: SyncDirection.allCases)
    func setsDates(_ direction: SyncDirection) async throws {
        let trees = try Trees()
        let comparison = try await trees.compare()
        let plan = SyncPlan(settingDatesOf: comparison.differences, in: comparison, at: trees.place, direction)
        #expect(plan.dates.count == 2)
        let report = try await trees.carryOut(plan)
        #expect(report.datesSet == 2 && report.failures.isEmpty)
        #expect(!(try await trees.compare()).differences.contains { $0.finding == .date })
        let extended = trees.bench.recorder.sent.count { $0.first == 200 && String(decoding: $0, as: UTF8.self).contains("lsetstat@openssh.com") }
        #expect(extended == (direction == .upload ? 2 : 0))
        #expect(!trees.bench.recorder.sent.contains { $0.first == 9 })
    }

    @Test("Never deletes through a link put in the place of a folder of the server")
    func deletesThroughNoLink() async throws {
        let trees = try Trees()
        let comparison = try await trees.compare()
        let plan = SyncBench.everything(comparison, .upload, at: trees.place)
        let deletions = SyncPlan(.upload, at: trees.place, deletions: plan.deletions)
        let live = trees.trash.appendingPathComponent("live")
        try FileManager.default.moveItem(at: trees.there.appendingPathComponent("d"), to: live)
        symlink(live.path, trees.there.appendingPathComponent("d").path)
        let report = try await trees.carryOut(deletions)
        #expect(report.deleted == 2 && report.failureCount == 4)
        #expect(FileManager.default.fileExists(atPath: live.appendingPathComponent("not-here/in/deep").path))
        #expect(FileManager.default.fileExists(atPath: live.appendingPathComponent("not-here/a b").path))
    }
}
