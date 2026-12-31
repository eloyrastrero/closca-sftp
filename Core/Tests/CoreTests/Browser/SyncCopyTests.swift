// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os
import Testing
@testable import Browser
@testable import Core

@Suite("Copying what a comparison marked", .timeLimit(.minutes(10)))
@MainActor
struct SyncCopyTests {
    private static let old = SyncBench.old
    private static let new = SyncBench.new

    @Test("Says how many files it had copied when it is stopped paused, or before it goes through them again", arguments: [false, true])
    func countsWhatWasCopied(resuming: Bool) async throws {
        let bench = try SyncBench()
        for index in 100..<700 {
            try bench.file("f\(index)", here: SyncBench.new)
        }
        try bench.file("old", there: SyncBench.old)
        let plan = try await bench.plan(.upload)
        let writes = OSAllocatedUnfairLock(initialState: 0)
        bench.server.holdsWrites = { _ in writes.withLock { $0 += 1; return $0 > 60 } }
        let id = try bench.start(plan)
        #expect(await SyncBench.eventually { (bench.progress(id)?.filesDone ?? 0) == 60 && bench.server.heldCount > 0 })
        bench.queue.pause(id)
        bench.server.holdsWrites = nil
        bench.transport.release(bench.server.takeHeld())
        #expect(await SyncBench.eventually { bench.state(id) == .paused })
        let copied = bench.there.count { $0.hasPrefix("f") }
        #expect(copied >= 60 && copied < 600)
        if resuming {
            bench.server.holdsReplies = { if case .realPath = $0 { true } else { false } }
            bench.queue.resume(id)
            #expect(await SyncBench.eventually { bench.server.heldCount == 1 })
        }
        bench.queue.stop(id)
        let report = try await bench.report(id)
        #expect(report.stopped && report.done == copied && report.deleted == 0 && report.pendingDeletions == 1)
    }

    @Test("Makes one side like the other, asking nothing and touching nothing else, both ways", arguments: SyncDirection.allCases)
    func makesThemAlike(_ direction: SyncDirection) async throws {
        let bench = try SyncBench()
        for (name, here, there) in [
            ("same", Self.new, Self.new), ("d/changed", Self.new, Self.old), ("d/new", Self.new, nil), ("n/in/new", Self.new, nil),
            ("extra", nil, Self.old), ("old/a", nil, Self.old), ("old/in/b", nil, Self.old),
        ] as [(String, SyncBench.Facts?, SyncBench.Facts?)] {
            try bench.file(name, here: direction == .upload ? here : there, there: direction == .upload ? there : here)
        }
        let plan = try await bench.plan(direction)
        #expect(plan.copies.count == 3 && plan.folders.count == 2 && plan.deletions.count == 5)

        let id = try bench.start(plan)
        let item = try #require(bench.queue.items.first { $0.id == id })
        let report = try await bench.report(id)

        #expect(report == .init(
            done: 3, skipped: 0, omitted: 0, failures: [], failureCount: 0, stopped: false, lostConnection: false, deleted: 5, pendingDeletions: 0
        ))
        #expect(bench.here == bench.there)
        #expect(bench.here == ["d", "d/changed 5", "d/new 5", "n", "n/in", "n/in/new 5", "same 5"])
        #expect(try await bench.compare().differences.isEmpty)
        #expect(bench.changes(notIn: plan).isEmpty)
        #expect(item.kind == .synchronize)
        #expect(item.count == 10)
        let progress = try #require(bench.progress(id))
        #expect(progress.totalFiles == 3 && progress.filesDone == 3 && progress.totalBytes == 15 && progress.confirmedBytes == 15)
        #expect(progress.deletions == 5 && progress.deletionsDone == 5)
        #expect(bench.log.last?.contains("5 deleted") == true)
    }

    @Test("Takes no plan with nothing in it, nor one made for another server or with no connection")
    func refusesPlans() async throws {
        let bench = try SyncBench()
        try bench.file("new", here: Self.new)
        let plan = try await bench.plan(.upload)
        #expect(bench.queue.synchronize(SyncPlan(.upload, at: bench.place)) == nil)
        bench.queue.connected(bench.session, server: .named("other"), hostKey: .usual)
        #expect(bench.queue.synchronize(plan) == nil)
        bench.queue.connected(bench.session, server: .named("server"), hostKey: .usual)
        bench.queue.connectionLost()
        #expect(bench.queue.synchronize(plan) == nil)
        #expect(bench.queue.items.isEmpty)
    }

    enum Change: CaseIterable, Sendable {
        case sourceSize, sourceDate, sourceGone, sourceLink, destinationSize, destinationDate, destinationGone, destinationLink, destinationFolder
    }

    @Test("Leaves a file that is not what was seen on either side, and then deletes nothing", arguments: SyncDirection.allCases, Change.allCases)
    func leavesWhatChanged(_ direction: SyncDirection, _ change: Change) async throws {
        let bench = try SyncBench()
        let isUpload = direction == .upload
        try bench.file("d/f", here: isUpload ? Self.new : Self.old, there: isUpload ? Self.old : Self.new)
        try bench.file("z", here: isUpload ? nil : Self.old, there: isUpload ? Self.old : nil)
        let plan = try await bench.plan(direction)
        #expect(plan.copies.count == 1 && plan.deletions.count == 1)
        let isSource = [.sourceSize, .sourceDate, .sourceGone, .sourceLink].contains(change)
        let isHere = isSource == isUpload
        let facts = isSource ? Self.new : Self.old
        let url = bench.url("d/f")
        switch change {
        case .sourceSize, .destinationSize:
            try bench.file("d/f", here: isHere ? (9, facts.date) : nil, there: isHere ? nil : (9, facts.date))
        case .sourceDate, .destinationDate:
            try bench.file("d/f", here: isHere ? (facts.size, facts.date + 1) : nil, there: isHere ? nil : (facts.size, facts.date + 1))
        case .sourceGone, .destinationGone:
            isHere ? try FileManager.default.removeItem(at: url) : bench.server.remove(at: "/r/d/f")
        case .sourceLink, .destinationLink:
            try bench.file("target", here: isHere ? facts : nil, there: isHere ? nil : facts)
            if isHere {
                try FileManager.default.removeItem(at: url)
                symlink("../target", url.path)
            } else {
                bench.server.put(.link(Array("/r/target".utf8)), at: "/r/d/f")
            }
        case .destinationFolder:
            if isHere {
                try FileManager.default.removeItem(at: url)
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            } else {
                bench.server.put(.folder, at: "/r/d/f")
            }
        }
        let before = (bench.here, bench.there)

        let report = try await bench.carryOut(plan)

        #expect(report.reasons == ["d/f": .changedSinceCompared])
        #expect(report.done == 0 && report.deleted == 0 && report.pendingDeletions == 1)
        #expect(bench.here == before.0)
        #expect(bench.there == before.1)
        #expect(bench.removals.isEmpty && bench.trashedNames.isEmpty)
    }

    @Test("Puts nothing where nothing was and something is now, and makes nothing in a folder that was going to be new", arguments: SyncDirection.allCases)
    func leavesWhatAppeared(_ direction: SyncDirection) async throws {
        let bench = try SyncBench()
        let isUpload = direction == .upload
        func file(_ name: String, atSource: Bool, _ facts: SyncBench.Facts) throws {
            try bench.file(name, here: atSource == isUpload ? facts : nil, there: atSource == isUpload ? nil : facts)
        }
        try file("f", atSource: true, Self.new)
        try file("n/in/a", atSource: true, Self.new)
        try file("z", atSource: false, Self.old)
        let plan = try await bench.plan(direction)
        // The very same file, too: nobody saw it.
        try file("f", atSource: false, Self.new)
        try file("n/theirs", atSource: false, Self.old)
        let before = (bench.here, bench.there)

        let report = try await bench.carryOut(plan)

        #expect(report.reasons == [
            "f": .changedSinceCompared, "n": .changedSinceCompared, "n/in": .changedSinceCompared, "n/in/a": .changedSinceCompared,
        ])
        #expect(report.pendingDeletions == 1)
        #expect(bench.here == before.0)
        #expect(bench.there == before.1)
    }

    @Test("Copies nothing through a folder of the destination that is now a link to another with the same file", arguments: SyncDirection.allCases, [false, true])
    func copiesThroughNoLinkOfTheDestination(_ direction: SyncDirection, isNew: Bool) async throws {
        let bench = try SyncBench()
        let isUpload = direction == .upload
        bench.server.followsLinksOnTheWay = true
        try bench.file("d/in/f", here: isUpload ? Self.new : (isNew ? nil : Self.old), there: isUpload ? (isNew ? nil : Self.old) : Self.new)
        try bench.file("d/in/same", here: Self.new, there: Self.new)
        let plan = try await bench.plan(direction)
        #expect(plan.copies.count == 1)
        // `d` leads now to `live`, which has the same inside.
        if isUpload {
            for name in ["d/in/f", "d/in/same", "d/in"] { bench.server.remove(at: "/r/" + name) }
            bench.server.put(.link(Array("/r/live".utf8)), at: "/r/d")
            if !isNew { bench.put("live/in/f", Self.old) }
            bench.put("live/in/same", Self.new)
        } else {
            try FileManager.default.moveItem(at: bench.url("d"), to: bench.url("live"))
            symlink("live", bench.url("d").path)
        }
        let before = (bench.here, bench.there)

        let report = try await bench.carryOut(plan)

        #expect(report.reasons == ["d/in/f": .changedSinceCompared])
        #expect(bench.here == before.0)
        #expect(bench.there == before.1)
    }

    @Test("Copies nothing out of a folder of the source that is now a link to another with the same file", arguments: SyncDirection.allCases)
    func copiesThroughNoLinkOfTheSource(_ direction: SyncDirection) async throws {
        let bench = try SyncBench()
        let isUpload = direction == .upload
        bench.server.followsLinksOnTheWay = true
        try bench.file("d/f", here: isUpload ? Self.new : nil, there: isUpload ? nil : Self.new)
        try bench.file("d/same", here: Self.new, there: Self.new)
        try bench.file("n/g", here: isUpload ? Self.new : nil, there: isUpload ? nil : Self.new)
        let plan = try await bench.plan(direction)
        for name in ["d", "n"] {
            if isUpload {
                try FileManager.default.moveItem(at: bench.url(name), to: bench.url("live-" + name))
                symlink("live-" + name, bench.url(name).path)
            } else {
                for inside in ["f", "g", "same"] { bench.server.remove(at: "/r/\(name)/\(inside)") }
                bench.server.put(.link(Array("/r/live-\(name)".utf8)), at: "/r/" + name)
                bench.put("live-\(name)/f", Self.new)
                bench.put("live-\(name)/g", Self.new)
            }
        }
        let before = (bench.here, bench.there)

        let report = try await bench.carryOut(plan)

        #expect(report.reasons == ["d/f": .changedSinceCompared, "n": .changedSinceCompared, "n/g": .changedSinceCompared])
        #expect(isUpload ? bench.there == before.1 : bench.here == before.0)
    }

    @Test("Looks at the folders on the way again in each batch: one that turns into a link halfway stops there")
    func looksAgainInEachBatch() async throws {
        let bench = try SyncBench()
        bench.server.followsLinksOnTheWay = true
        for index in 0..<200 {
            try bench.file("d/\(1_000 + index)", here: Self.new)
        }
        bench.folders("d")
        bench.folders("live")
        let plan = try await bench.plan(.upload)
        #expect(plan.copies.count == 200)
        let looks = OSAllocatedUnfairLock(initialState: 0)
        bench.server.beforeLinkStat = { path, _ in
            guard path == Array("/r/d".utf8) else {
                return nil
            }
            return looks.withLock { $0 += 1; return $0 } == 2 ? .link(Array("/r/live".utf8)) : nil
        }

        let report = try await bench.carryOut(plan)

        #expect(report.failureCount == 136)
        #expect(report.failures.allSatisfy { $0.reason == .changedSinceCompared })
        #expect(looks.withLock { $0 } == 4)
    }

    @Test("Opens the folders of this Mac on the way again in each batch, and stops where one turned into a link")
    func opensAgainInEachBatch() async throws {
        let bench = try SyncBench()
        for index in 0..<200 {
            bench.put("d/\(1_000 + index)", Self.new)
        }
        try FileManager.default.createDirectory(at: bench.url("d"), withIntermediateDirectories: false)
        let live = bench.trash.appendingPathComponent("live")
        try FileManager.default.createDirectory(at: live, withIntermediateDirectories: false)
        let plan = try await bench.plan(.download)
        let looks = OSAllocatedUnfairLock(initialState: 0)
        let (folder, away) = (bench.url("d"), bench.trash.appendingPathComponent("d"))
        bench.server.beforeLinkStat = { path, _ in
            if path == Array("/r/d".utf8), looks.withLock({ $0 += 1; return $0 }) == 3 {
                try? FileManager.default.moveItem(at: folder, to: away)
                symlink(live.path, folder.path)
            }
            return nil
        }

        let report = try await bench.carryOut(plan)

        #expect(report.failureCount == 72)
        #expect(report.failures.allSatisfy { $0.reason == .changedSinceCompared })
        #expect(Fixtures.names(in: live).isEmpty)
    }

    @Test("Leaves a file of the destination that changes after it was looked at and before it is replaced")
    func looksAgainBeforeReplacing() async throws {
        let bench = try SyncBench()
        try bench.file("f", here: Self.new, there: Self.old)
        let plan = try await bench.plan(.upload)
        let other = MemorySFTPServer.Node.file(.init(data: [9, 9, 9, 9], modified: UInt32(Self.old.date)))
        let looks = OSAllocatedUnfairLock(initialState: 0)
        bench.server.beforeLinkStat = { path, _ in
            guard path == Array("/r/f".utf8) else {
                return nil
            }
            return looks.withLock { $0 += 1; return $0 } == 2 ? other : nil
        }
        let report = try await bench.carryOut(plan)
        #expect(report.reasons == ["f": .changedSinceCompared])
        #expect(bench.server.node(at: "/r/f") == other)
    }

    @Test("Says why a folder on the way, the file there or the new folder cannot be looked at, and writes nothing", arguments: ["/r/d", "/r/d/f", "/r/n"])
    func leavesWhatIsRefused(_ refused: String) async throws {
        let bench = try SyncBench()
        try bench.file("d/f", here: Self.new, there: Self.old)
        try bench.file("n/g", here: Self.new)
        let plan = try await bench.plan(.upload)
        bench.server.answers = { request, path in
            if case .linkStat = request, path == Array(refused.utf8) { .status(3) } else { nil }
        }
        let report = try await bench.carryOut(plan)
        #expect(report.failures.allSatisfy { $0.reason == .failed(.browse(.accessDenied)) })
        #expect(report.failures.map(\.name) == (refused == "/r/n" ? ["n", "n/g"] : ["d/f"]))
    }

    @Test("Says that a new folder was refused, and puts nothing inside it")
    func tellsRefusedFolders() async throws {
        let bench = try SyncBench()
        try bench.file("n/in/g", here: Self.new)
        let plan = try await bench.plan(.upload)
        bench.server.answers = { request, _ in
            if case .makeDirectory = request { .status(3) } else { nil }
        }
        let report = try await bench.carryOut(plan)
        #expect(report.reasons.keys.sorted() == ["n", "n/in", "n/in/g"])
        #expect(bench.there.isEmpty)

        var walk = try SyncWalk(
            plan: plan, session: bench.session, resuming: false,
            done: SyncDone(), giveUp: { false }
        )
        var made: Set<RelativePath> = []
        try walk.makeFolders(making: { made.insert($0) }, notMade: { made.remove($0) }, failed: { _, _ in })
        #expect(made.isEmpty)
    }

    @Test("Fails everything when the folder of this Mac cannot be opened", arguments: SyncDirection.allCases)
    func failsWithoutTheFolder(_ direction: SyncDirection) async throws {
        let bench = try SyncBench()
        let isUpload = direction == .upload
        try bench.file("n/g", here: isUpload ? Self.new : nil, there: isUpload ? nil : Self.new)
        try bench.file("z", here: isUpload ? nil : Self.old, there: isUpload ? Self.old : nil)
        let plan = try await bench.plan(direction)
        try FileManager.default.moveItem(at: bench.folder, to: bench.trash.appendingPathComponent("moved"))
        let report = try await bench.carryOut(plan)
        #expect(report.failures == [.init(name: bench.place.local.displayText, reason: .placeChanged)])
        #expect(report.pendingDeletions == 1)
        #expect(bench.removals.isEmpty)
    }

    @Test("Asks nothing about a file of the server that says it is empty and is not: it fails")
    func neverAsks() async throws {
        let bench = try SyncBench()
        bench.server.claimedSize = 0
        bench.put("proc", Self.new)
        let plan = try await bench.plan(.download)
        #expect(plan.copies.first?.from.size == 0)
        let report = try await bench.carryOut(plan)
        #expect(report.reasons == ["proc": .largerThanListed])
        #expect(bench.here.isEmpty)
    }

    // MARK: Pausing, and losing the connection

    @Test("Goes on after a pause or a cut halfway: copies nothing twice, and deletes only then", arguments: [false, true])
    func resumesCopying(cutting: Bool) async throws {
        let bench = try SyncBench()
        for index in 0..<100 {
            try bench.file("n/\(index)", here: Self.new)
        }
        try bench.file("z", there: Self.old)
        let plan = try await bench.plan(.upload)
        let renames = OSAllocatedUnfairLock(initialState: 0)
        bench.server.holdsReplies = { request in
            if case .rename = request { renames.withLock { $0 += 1; return $0 } > 30 } else { false }
        }
        let id = try bench.start(plan)
        #expect(await SyncBench.eventually { bench.server.heldCount > 0 })
        if cutting {
            bench.transport.close()
            bench.queue.connectionLost()
            #expect(await SyncBench.eventually { bench.state(id) == .interrupted })
            _ = bench.server.takeHeld()
        } else {
            bench.queue.pause(id)
            bench.server.holdsReplies = nil
            bench.transport.release(bench.server.takeHeld())
            #expect(await SyncBench.eventually { bench.state(id) == .paused })
        }
        #expect(bench.removals.isEmpty)
        bench.server.holdsReplies = nil
        if cutting {
            try bench.connectAgain()
        }
        bench.queue.resume(id)

        let report = try await bench.report(id)

        #expect(report.done == 100 && report.failureCount == 0 && report.deleted == 1)
        #expect(bench.there.count == 101)
        #expect(bench.removals == ["z"])
        #expect(bench.changes(notIn: plan).isEmpty)
        let placed = bench.server.requests.compactMap { if case .rename(_, _, let to) = $0 { to } else { nil } }
        #expect(placed.count == 100)
        #expect(Set(placed).count == 100)
    }

    @Test("Does not look again, when it resumes, at a file it copied: what became of it since is not its business")
    func remembersWhatItCopied() async throws {
        let bench = try SyncBench()
        for index in 0..<100 {
            try bench.file("\(index)", here: Self.new)
        }
        try bench.file("z", there: Self.old)
        let plan = try await bench.plan(.upload)
        let renames = OSAllocatedUnfairLock(initialState: 0)
        bench.server.holdsReplies = { request in
            if case .rename = request { renames.withLock { $0 += 1; return $0 } > 30 } else { false }
        }
        let id = try bench.start(plan)
        #expect(await SyncBench.eventually { bench.server.heldCount > 0 })
        bench.queue.pause(id)
        bench.server.holdsReplies = nil
        bench.transport.release(bench.server.takeHeld())
        #expect(await SyncBench.eventually { bench.state(id) == .paused })
        let copied = try #require(bench.server.requests.compactMap { if case .rename(_, _, let to) = $0 { to } else { nil } }.first)
        bench.put(String(decoding: copied.dropFirst(3), as: UTF8.self), (9, 5))
        bench.queue.resume(id)
        let report = try await bench.report(id)
        #expect(report.done == 100 && report.failureCount == 0 && report.deleted == 1)
    }

    @Test("Does not take a folder that is there for its own when it resumes, if it did not make it", arguments: SyncDirection.allCases)
    func makesNoFolderItsOwn(_ direction: SyncDirection) async throws {
        let bench = try SyncBench()
        let isUpload = direction == .upload
        try bench.file("n/g", here: isUpload ? Self.new : nil, there: isUpload ? nil : Self.new)
        let plan = try await bench.plan(direction)
        let walk = { (done: SyncDone, resuming: Bool) in
            var walk = try SyncWalk(
                plan: plan, session: bench.session, resuming: resuming, done: done,
                giveUp: { false }
            )
            var failed: [TransferQueue.FailureReason] = []
            try walk.makeFolders(making: { _ in }, notMade: { _ in }, failed: { failed.append($1) })
            return failed
        }
        isUpload ? bench.folders("n") : try FileManager.default.createDirectory(at: bench.url("n"), withIntermediateDirectories: false)
        let ours = SyncDone(folders: [plan.folders[0].destination])
        #expect(try walk(SyncDone(), true) == [.changedSinceCompared])
        #expect(try walk(ours, false) == [.changedSinceCompared])
        #expect(try walk(ours, true).isEmpty)
    }

    @Test("Takes a file with the size and date of the original for copied only when it resumes")
    func takesCopiedOnesOnResuming() async throws {
        let bench = try SyncBench()
        try bench.file("f", here: Self.new, there: Self.old)
        let plan = try await bench.plan(.upload)
        bench.put("f", Self.new)
        for resuming in [false, true] {
            var walk = try SyncWalk(
                plan: plan, session: bench.session, resuming: resuming,
                done: SyncDone(), giveUp: { false }
            )
            switch try walk.decide(0..<1, repair: { _ in nil }).first {
            case .done: #expect(resuming)
            case .failed(let reason): #expect(!resuming && reason == .changedSinceCompared)
            default: Issue.record("It would be copied")
            }
        }
    }

    @Test("Does not take a file for copied, when it resumes, if what it replaces had the size and date of the original already")
    func copiesAnotherContentOnResuming() async throws {
        let bench = try SyncBench()
        try bench.file("f", here: Self.new, there: Self.new)
        let facts = SyncPlan.Facts(kind: .file, size: UInt64(Self.new.size), modified: UInt32(Self.new.date))
        let path = RelativePath([Fixtures.name("f")])
        let plan = SyncPlan(.upload, at: bench.place, copies: [.init(source: path, destination: path, from: facts, replacing: facts)])
        var walk = try SyncWalk(
            plan: plan, session: bench.session, resuming: true,
            done: SyncDone(), giveUp: { false }
        )
        guard case .copy(let request)? = try walk.decide(0..<1, repair: { _ in nil }).first else {
            Issue.record("It was not copied")
            return
        }
        #expect(request.replacing == .remote)
    }

    @Test("Never replaces a file whose size or date nobody saw, though a plan had it", arguments: SyncDirection.allCases)
    func replacesOnlyWhatIsKnown(_ direction: SyncDirection) async throws {
        let bench = try SyncBench()
        bench.server.reportsTimes = direction == .download
        try bench.file("f", here: direction == .upload ? Self.new : Self.old, there: direction == .upload ? Self.old : Self.new)
        if direction == .download {
            // A date before 1970 has no place in the 32 bits of SFTP.
            try Fixtures.setModified(bench.url("f"), -5)
        }
        let from = SyncPlan.Facts(kind: .file, size: UInt64(Self.new.size), modified: UInt32(Self.new.date))
        let path = RelativePath([Fixtures.name("f")])
        let plan = SyncPlan(direction, at: bench.place, copies: [
            .init(source: path, destination: path, from: from, replacing: .init(kind: .file, size: UInt64(Self.old.size), modified: nil)),
        ])
        let before = (bench.here, bench.there)
        #expect(try await bench.carryOut(plan).reasons == ["f": .changedSinceCompared])
        #expect(bench.here == before.0)
        #expect(bench.there == before.1)
    }

    @Test("Puts back the old version of a file whose replacement was cut, and replaces it when it resumes")
    func repairsACut() async throws {
        let bench = try SyncBench()
        bench.server.extensions = []
        try bench.connectAgain()
        try bench.file("f", here: Self.new, there: Self.old)
        try bench.file("z", there: Self.old)
        let plan = try await bench.plan(.upload)
        // The connection is lost once the old version was set aside, before the new one takes its place.
        let renames = OSAllocatedUnfairLock(initialState: 0)
        bench.server.holdsReplies = { request in
            if case .rename = request { renames.withLock { $0 += 1; return $0 } == 1 } else { false }
        }
        let id = try bench.start(plan)
        #expect(await SyncBench.eventually { bench.server.heldCount == 1 })
        bench.transport.close()
        bench.queue.connectionLost()
        #expect(await SyncBench.eventually { bench.state(id) == .interrupted })
        _ = bench.server.takeHeld()
        #expect(bench.server.node(at: "/r/f") == nil)
        bench.server.holdsReplies = nil
        try bench.connectAgain()
        bench.queue.resume(id)

        let report = try await bench.report(id)

        #expect(report.failureCount == 0 && report.done == 1 && report.deleted == 1)
        #expect(bench.there == ["f 5"])
    }
}
