// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os
import Testing
@testable import Browser
@testable import Core

@Suite("Giving files the date of the ones they were compared with", .timeLimit(.minutes(10)))
@MainActor
struct SyncDatesTests {
    private static let old: SyncBench.Facts = (3, 1_600_000_000)
    private static let new: SyncBench.Facts = (3, 1_700_000_000)

    private static func dates(_ bench: SyncBench, _ direction: SyncDirection) async throws -> SyncPlan {
        let comparison = try await bench.compare()
        return SyncPlan(settingDatesOf: comparison.differences, in: comparison, at: bench.place, direction)
    }

    // The files of the server given a date, with the request that did it.
    private static func set(_ bench: SyncBench) -> [String] {
        bench.server.requests.compactMap { request in
            switch request {
            case .setStat(_, let path, _):
                return "setstat " + String(decoding: path, as: UTF8.self)
            case .extended(_, let name, let data) where name == Array("lsetstat@openssh.com".utf8):
                var reader = ByteReader(data)
                return "lsetstat " + String(decoding: (try? reader.readString()) ?? [], as: UTF8.self)
            default:
                return nil
            }
        }
    }

    @Test("Sets only the date on the server, keeping that of access, without following a link if the server has how", arguments: [false, true])
    func setsOnTheServer(hasExtension: Bool) async throws {
        let bench = try SyncBench()
        if hasExtension {
            bench.server.extensions.append(("lsetstat@openssh.com", "1"))
            try bench.connectAgain()
        }
        try bench.file("d/f", here: Self.new)
        bench.folders("d")
        bench.server.put(.file(.init(data: [1, 2, 3], modified: UInt32(Self.old.date), accessed: 77)), at: "/r/d/f")
        let plan = try await Self.dates(bench, .upload)
        let id = try bench.start(plan)
        let report = try await bench.report(id)
        #expect(report.datesSet == 1 && report.failureCount == 0 && report.done == 0)
        #expect(bench.queue.items.first?.kind == .setDates)
        #expect(Self.set(bench) == [(hasExtension ? "lsetstat" : "setstat") + " /r/d/f"])
        #expect(bench.server.node(at: "/r/d/f") == .file(.init(data: [1, 2, 3], modified: UInt32(Self.new.date), accessed: 77)))
        #expect(bench.changes(notIn: plan).isEmpty)
        #expect(try await bench.compare().differences.isEmpty)
        #expect(bench.log.last?.contains("1 dates set") == true)
    }

    @Test("Sets only the date here, and keeps that of access")
    func setsHere() async throws {
        let bench = try SyncBench()
        try bench.file("d/f", here: Self.old, there: Self.new)
        let accessed = Int(Self.new.date) + 1_000
        var times = [timeval(tv_sec: accessed, tv_usec: 0), timeval(tv_sec: Self.old.date, tv_usec: 0)]
        utimes(bench.url("d/f").path, &times)
        let report = try await bench.carryOut(try await Self.dates(bench, .download))
        #expect(report.datesSet == 1 && report.failureCount == 0)
        var info = stat()
        stat(bench.url("d/f").path, &info)
        #expect(info.st_atimespec.tv_sec == accessed && info.st_mtimespec.tv_sec == Self.new.date)
        #expect(Self.set(bench).isEmpty)
        #expect(try await bench.compare().differences.isEmpty)
    }

    enum Change: CaseIterable, Sendable {
        case size, date, link, gone, parentIsLink
    }

    @Test("Sets no date on what is not what was seen", arguments: SyncDirection.allCases, Change.allCases)
    func leavesWhatChanged(_ direction: SyncDirection, _ change: Change) async throws {
        let bench = try SyncBench()
        let isUpload = direction == .upload
        bench.server.followsLinksOnTheWay = true
        try bench.file("d/f", here: isUpload ? Self.new : Self.old, there: isUpload ? Self.old : Self.new)
        try bench.file("live/f", here: Self.old, there: Self.old)
        let plan = try await Self.dates(bench, direction)
        #expect(plan.dates.count == 1)
        let url = bench.url("d/f")
        switch change {
        case .size, .date:
            let facts = change == .size ? (4, Self.old.date) : (3, Self.old.date + 1)
            try bench.file("d/f", here: isUpload ? nil : facts, there: isUpload ? facts : nil)
        case .link where isUpload: bench.server.put(.link([1, 2, 3]), at: "/r/d/f")
        case .gone where isUpload: bench.server.remove(at: "/r/d/f")
        case .parentIsLink where isUpload:
            bench.server.remove(at: "/r/d/f")
            bench.server.put(.link(Array("/r/live".utf8)), at: "/r/d")
        case .link, .gone:
            try FileManager.default.removeItem(at: url)
            if change == .link { symlink("../live/f", url.path) }
        case .parentIsLink:
            try FileManager.default.removeItem(at: bench.url("d"))
            symlink("live", bench.url("d").path)
        }
        let report = try await bench.carryOut(plan)
        #expect(report.reasons == ["d/f": .changedSinceCompared])
        #expect(report.datesSet == 0)
        #expect(Self.set(bench).isEmpty)
        #expect(Fixtures.modified(bench.url("live/f")) == Self.old.date)
    }

    @Test("Has nothing to do for a file that has the date already, and says what is refused", arguments: SyncDirection.allCases)
    func leavesWhatIsDone(_ direction: SyncDirection) async throws {
        let bench = try SyncBench()
        let isUpload = direction == .upload
        try bench.file("f", here: isUpload ? Self.new : Self.old, there: isUpload ? Self.old : Self.new)
        let plan = try await Self.dates(bench, direction)
        if isUpload {
            bench.server.refusesSettingDates = true
            #expect(try await bench.carryOut(plan).reasons == ["f": .failed(.browse(.accessDenied))])
        }
        try bench.file("f", here: Self.new, there: Self.new)
        let before = Self.set(bench).count
        #expect(try await bench.carryOut(plan).datesSet == 1)
        #expect(Self.set(bench).count == before)
    }

    @Test("Does not count a date the server said it set and did not", arguments: [false, true])
    func looksAtTheDates(hasExtension: Bool) async throws {
        let bench = try SyncBench()
        if hasExtension {
            bench.server.extensions.append(("lsetstat@openssh.com", "1"))
            try bench.connectAgain()
        }
        try bench.file("f", here: Self.new, there: Self.old)
        bench.server.ignoresSettingDates = true
        let report = try await bench.carryOut(try await Self.dates(bench, .upload))
        #expect(report.datesSet == 0 && report.reasons == ["f": .dateNotSet])
        #expect(bench.log.contains { $0.contains("the server said it had set the date, and did not") })
    }

    @Test("Says what became of a file the server said it had given a date, if it is not there with it", arguments: ["other date", "gone", "refused", "other size"])
    func looksAtWhatIsThere(_ what: String) async throws {
        let bench = try SyncBench()
        try bench.file("f", here: Self.new, there: Self.old)
        let plan = try await Self.dates(bench, .upload)
        let wasAsked = OSAllocatedUnfairLock(initialState: false)
        bench.server.answers = { request, path in
            if case .setStat = request {
                wasAsked.withLock { $0 = true }
            }
            guard case .linkStat = request, path == Array("/r/f".utf8), wasAsked.withLock({ $0 }) else {
                return nil
            }
            return switch what {
            case "other date": .attributes(Listed.file(size: 3, modified: 1_650_000_000))
            case "gone": .status(2)
            case "refused": .status(3)
            default: .attributes(Listed.file(size: 4, modified: 1_700_000_000))
            }
        }
        let report = try await bench.carryOut(plan)
        let reason: TransferQueue.FailureReason = switch what {
        case "other date": .dateNotSet
        case "refused": .failed(.browse(.accessDenied))
        default: .changedSinceCompared
        }
        #expect(report.datesSet == 0 && report.reasons == ["f": reason])
    }

    @Test("Sets no date on a folder, though a plan had it", arguments: SyncDirection.allCases)
    func leavesFolders(_ direction: SyncDirection) async throws {
        let bench = try SyncBench()
        bench.folders("d")
        try FileManager.default.createDirectory(at: bench.url("d"), withIntermediateDirectories: false)
        let plan = SyncPlan(direction, at: bench.place, dates: [
            .init(destination: RelativePath([Fixtures.name("d")]), facts: .init(kind: .directory, size: nil, modified: nil), modified: 5),
        ])
        #expect(try await bench.carryOut(plan).reasons == ["d": .changedSinceCompared])
        #expect(Self.set(bench).isEmpty)
        #expect(Fixtures.modified(bench.url("d")) != 5)
    }

    @Test("Fails every date when the folder of this Mac is gone, and sets none after a pause until it resumes")
    func failsAndPauses() async throws {
        let bench = try SyncBench()
        for index in 0..<100 {
            try bench.file("f\(index)", here: Self.new, there: Self.old)
        }
        let up = try await Self.dates(bench, .upload)
        bench.server.holdsReplies = { if case .setStat = $0 { true } else { false } }
        let id = try bench.start(up)
        #expect(await SyncBench.eventually { bench.server.heldCount == 64 })
        bench.queue.pause(id)
        bench.server.holdsReplies = nil
        bench.transport.release(bench.server.takeHeld())
        #expect(await SyncBench.eventually { bench.state(id) == .paused })
        #expect(Self.set(bench).count == 64)
        // It looked at each before and after, and not at the others.
        #expect(bench.server.requests.count { if case .linkStat(_, let path) = $0 { path != Array("/r".utf8) } else { false } } == 128)
        // Told to pause while it looks, it sets none.
        bench.server.holdsReplies = { if case .linkStat(_, let path) = $0 { path != Array("/r".utf8) } else { false } }
        bench.queue.resume(id)
        #expect(await SyncBench.eventually { bench.server.heldCount == 64 })
        bench.queue.pause(id)
        bench.server.holdsReplies = nil
        bench.transport.release(bench.server.takeHeld())
        #expect(await SyncBench.eventually { bench.state(id) == .paused })
        #expect(Self.set(bench).count == 64)
        bench.queue.resume(id)
        #expect(try await bench.report(id).datesSet == 100)
        #expect(Self.set(bench).count == 100)

        for index in 0..<100 {
            bench.put("f\(index)", Self.old)
        }
        let down = try await Self.dates(bench, .download)
        try FileManager.default.moveItem(at: bench.folder, to: bench.trash.appendingPathComponent("moved"))
        let report = try await bench.carryOut(down)
        #expect(report.failures.map(\.reason) == [.placeChanged] && report.datesSet == 0)
    }

    @Test("Sets no date of a batch when told to pause while it looks at it")
    func pausesBeforeSetting() async throws {
        let bench = try SyncBench()
        for index in 0..<10 {
            try bench.file("f\(index)", here: Self.new, there: Self.old)
        }
        let plan = try await Self.dates(bench, .upload)
        bench.server.holdsReplies = { if case .linkStat(_, let path) = $0 { path != Array("/r".utf8) } else { false } }
        let id = try bench.start(plan)
        #expect(await SyncBench.eventually { bench.server.heldCount == 10 })
        bench.queue.pause(id)
        bench.server.holdsReplies = nil
        bench.transport.release(bench.server.takeHeld())
        #expect(await SyncBench.eventually { bench.state(id) == .paused })
        #expect(Self.set(bench).isEmpty)
        bench.queue.resume(id)
        #expect(try await bench.report(id).datesSet == 10)
        #expect(Self.set(bench).count == 10)
    }

    @Test("Says apart the dates the server was asked to set and nobody saw set, though it said so of some, when it is stopped or cut", arguments: [false, true])
    func countsAnswers(cutting: Bool) async throws {
        let bench = try SyncBench()
        for index in 0..<10 {
            try bench.file("f\(index)", here: Self.new, there: Self.old)
        }
        let plan = try await Self.dates(bench, .upload)
        bench.server.holdsReplies = { if case .setStat(_, let path, _) = $0 { path.last! >= 0x38 } else { false } }
        let id = try bench.start(plan)
        #expect(await SyncBench.eventually { bench.server.heldCount == 2 })
        guard cutting else {
            bench.queue.stop(id)
            let report = try await bench.report(id)
            #expect(report.datesSet == 0 && report.unconfirmedDates == 10 && report.failureCount == 0)
            return
        }
        bench.transport.close()
        bench.queue.connectionLost()
        #expect(await SyncBench.eventually { bench.state(id) == .interrupted })
        #expect(bench.log.last?.contains("10 dates sent, with no answer") == true)
        _ = bench.server.takeHeld()
        bench.server.holdsReplies = nil
        try bench.connectAgain()
        bench.queue.resume(id)
        let report = try await bench.report(id)
        #expect(report.datesSet == 10 && report.unconfirmedDates == 0)
        #expect(Self.set(bench).count == 10)
    }
}
