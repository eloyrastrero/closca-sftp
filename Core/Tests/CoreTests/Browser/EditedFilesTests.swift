// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os
import Testing
@testable import Browser
@testable import Core

@Suite("Leaving alone the files open for editing", .timeLimit(.minutes(10)))
@MainActor
struct EditedFilesTests {
    private static let old = SyncBench.old
    private static let new = SyncBench.new

    // The files open are of the whole app: each test has a server nobody else has.
    private static func bench() throws -> SyncBench {
        let bench = try SyncBench(host: "h" + UUID().uuidString.lowercased())
        bench.server.put(.link(Array("/r".utf8)), at: "/cur")
        bench.remote = FilePath(absolute: Array("/cur".utf8))!
        return bench
    }

    private static func hold(_ path: String, _ bench: SyncBench) -> EditedFiles.Hold {
        hold(path, host: bench.host)
    }

    private nonisolated static func hold(_ path: String, host: String) -> EditedFiles.Hold {
        let server = TransferQueue.Server.named(host)
        return EditedFiles.shared.hold(Array(path.utf8), on: ServerIdentity(account: server.account, jumps: server.jumps, hostKey: nil))
    }

    @Test("Counts a file as open while anything holds it, on its server and nowhere else")
    func counts() throws {
        let files = EditedFiles()
        let (one, other) = (TransferQueue.Server.named("one"), TransferQueue.Server.named("other"))
        let identity = ServerIdentity(account: one.account, jumps: [], hostKey: nil)
        func path(_ text: String) -> FilePath { FilePath(absolute: Array(text.utf8))! }
        var first: EditedFiles.Hold? = files.hold(Array("/a/b/c".utf8), on: identity)
        var second: EditedFiles.Hold? = files.hold(Array("/a/b/c".utf8), on: identity)
        #expect(files.contains(path("/a/b/c"), on: one) && !files.contains(path("/a/b"), on: one) && !files.contains(path("/a/b/c"), on: other))
        #expect(files.contains(inside: path("/a"), on: one) && files.contains(inside: path("/"), on: one))
        #expect(!files.contains(inside: path("/a/b/c"), on: one) && !files.contains(inside: path("/a/b/"), on: other))
        #expect(!files.contains(inside: path("/a/bb"), on: one))
        let longer = files.hold(Array("/ab/c".utf8), on: identity)
        first = nil
        #expect(files.contains(path("/a/b/c"), on: one))
        second = nil
        #expect(!files.contains(path("/a/b/c"), on: one) && !files.contains(inside: path("/a"), on: one))
        withExtendedLifetime(longer) {}
        _ = (first, second)
    }

    @Test("Neither replaces, nor deletes, nor dates a file open for editing by either path of the folder, and does the rest", arguments: ["/cur", "/r"])
    func leavesOpenFiles(root: String) async throws {
        let bench = try Self.bench()
        for name in ["changed", "other"] {
            try bench.file(name, here: Self.new, there: Self.old)
        }
        let first = try await bench.plan(.upload)
        let held = Self.hold(root + "/changed", bench)
        #expect(try await bench.carryOut(first).reasons == ["changed": .openForEditing])
        #expect(bench.there == ["changed 3", "other 5"])

        for name in ["old/open", "old/shut", "z", "y"] {
            try bench.file(name, there: Self.old)
        }
        let comparison = try await bench.compare()
        var marks = SyncMarks(comparison, .upload)
        marks.set(.all, false)
        marks.set(.extra, true)
        let more = [Self.hold(root + "/old/open", bench), Self.hold(root + "/z", bench)]
        let report = try await bench.carryOut(SyncPlan(marks, at: bench.place))
        #expect(report.reasons == ["old/open": .openForEditing, "z": .openForEditing, "old": .notEmptied(names: ["open"])])
        #expect(Set(bench.removals) == ["old/shut", "y"])

        try bench.file("changed", here: (3, Self.new.date))
        try bench.file("dated", here: (3, Self.new.date), there: Self.old)
        let dates = try await bench.compare()
        let plan = SyncPlan(settingDatesOf: dates.differences, in: dates, at: bench.place, .upload)
        #expect(plan.dates.count == 2)
        let dated = try await bench.carryOut(plan)
        #expect(dated.reasons == ["changed": .openForEditing] && dated.datesSet == 1)
        withExtendedLifetime((held, more)) {}

        // Of another server they do not count.
        let elsewhere = Self.hold(root + "/z", host: "another-" + bench.host)
        _ = consume more
        #expect(try await bench.carryOut(try await bench.plan(.upload)).failures.allSatisfy { $0.name == "changed" })
        withExtendedLifetime(elsewhere) {}
    }

    // What happens to a file or a folder of a plan when it is opened once it has been looked at.
    private static func opening(_ path: String, _ bench: SyncBench, whenAsked asked: @escaping @Sendable (Request) -> Bool) -> OSAllocatedUnfairLock<EditedFiles.Hold?> {
        let held = OSAllocatedUnfairLock<EditedFiles.Hold?>(initialState: nil)
        let host = bench.host
        bench.server.answers = { request, _ in
            if asked(request) {
                held.withLock { $0 = $0 ?? Self.hold(path, host: host) }
            }
            return nil
        }
        return held
    }

    @Test("Leaves a file that is opened while its new version is sent, with nothing of ours beside it", arguments: [0, 1, 2, 3])
    func leavesAFileOpenedMeanwhile(how: Int) async throws {
        let bench = try Self.bench()
        switch how {
        case 1: bench.server.extensions = []
        case 2: bench.server.refusesTemporaryFiles = true
        default: break
        }
        try bench.connectAgain()
        try bench.file("f", here: Self.new, there: how == 3 ? nil : Self.old)
        try bench.file("z", there: Self.old)
        let plan = try await bench.plan(.upload)
        let held = Self.opening("/cur/f", bench) { request in
            // Its temporary file is made, or was refused.
            if case .open(_, _, let flags, _) = request { flags.contains(.create) } else { false }
        }
        let before = bench.there
        let report = try await bench.carryOut(plan)
        #expect(report.reasons == ["f": .openForEditing] && report.pendingDeletions == 1)
        #expect(bench.there == before)
        #expect(held.withLock { $0 != nil })
    }

    @Test("Leaves what is opened while it is looked at, and a folder with a file open inside that is not there any more")
    func leavesWhatIsOpenedMeanwhile() async throws {
        let bench = try Self.bench()
        bench.folders("empty")
        try bench.file("z", there: Self.old)
        let plan = try await bench.plan(.upload)
        let held = Self.opening("/cur/z", bench) { if case .linkStat(_, let path) = $0 { path == Array("/r/z".utf8) } else { false } }
        let inside = Self.hold("/r/empty/unsaved", bench)
        #expect(try await bench.carryOut(plan).reasons == ["z": .openForEditing, "empty": .openForEditing])
        #expect(bench.removals.isEmpty)
        held.withLock { $0 = nil }
        withExtendedLifetime(inside) {}

        try bench.file("z", here: (3, Self.new.date))
        let comparison = try await bench.compare()
        let dates = SyncPlan(settingDatesOf: comparison.differences, in: comparison, at: bench.place, .upload)
        #expect(dates.dates.count == 1)
        #expect(try await bench.carryOut(dates).reasons == ["z": .openForEditing])
        #expect(held.withLock { $0 != nil })
    }

    @Test("Says that it is open rather than what became of it, as after a save of its editor")
    func saysItIsOpen() async throws {
        let bench = try Self.bench()
        try bench.file("changed", here: Self.new, there: Self.old)
        let copy = try await bench.plan(.upload)
        try bench.file("z", there: Self.old)
        var marks = SyncMarks(try await bench.compare(), .upload)
        marks.set(.all, false)
        marks.set(.extra, true)
        let deletion = SyncPlan(marks, at: bench.place)
        try bench.file("dated", here: (3, Self.new.date), there: Self.old)
        let comparison = try await bench.compare()
        let dates = SyncPlan(settingDatesOf: comparison.differences, in: comparison, at: bench.place, .upload)
        let held = ["changed", "z", "dated"].map { Self.hold("/r/" + $0, bench) }
        for name in ["changed", "z", "dated"] {
            bench.put(name, (9, 9))
        }
        #expect(try await bench.carryOut(dates).reasons == ["dated": .openForEditing])
        #expect(try await bench.carryOut(copy).reasons == ["changed": .openForEditing])
        #expect(try await bench.carryOut(deletion).reasons == ["z": .openForEditing])
        withExtendedLifetime(held) {}
    }

    @Test("Copies from the server a file that is open: it changes nothing there")
    func downloadsOpenFiles() async throws {
        let bench = try Self.bench()
        try bench.file("f", there: Self.new)
        let held = Self.hold("/r/f", bench)
        #expect(try await bench.carryOut(try await bench.plan(.download)).done == 1)
        withExtendedLifetime(held) {}
    }
}
