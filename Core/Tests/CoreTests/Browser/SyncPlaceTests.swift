// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os
import Testing
@testable import Browser
@testable import Core

@Suite("Carrying out a plan only where the folders were compared", .timeLimit(.minutes(10)))
@MainActor
struct SyncPlaceTests {
    private static let old = SyncBench.old
    private static let new = SyncBench.new

    // Two releases with the same files, `current` leading to the first one, and a folder of this Mac to compare with it.
    private final class Site {
        let here: URL
        let there: URL
        let bench: SFTPServerBench
        let queue: TransferQueue
        private(set) var place: SyncPlace!

        @MainActor
        init(files: Int, _ direction: SyncDirection) throws {
            here = try Fixtures.folder("site-here")
            there = try Fixtures.folder("site-there")
            bench = try SFTPServerBench()
            queue = TransferQueue(
                local: PaneModel(worker: Worker(name: "local")), remote: PaneModel(worker: Worker(name: "remote")), log: { _ in },
                silenceNotice: CopyRunner.silenceNotice, localDirectory: LocalDirectory { _ in throw CocoaError(.featureUnsupported) }
            )
            queue.connected(bench.session, server: .named("server"), hostKey: .usual)
            for release in ["releases/41", "releases/42"] {
                try FileManager.default.createDirectory(at: there.appendingPathComponent(release), withIntermediateDirectories: true)
            }
            symlink("releases/41", there.appendingPathComponent("current").path)
            let isUpload = direction == .upload
            for (side, isSource) in [(here, isUpload), (there.appendingPathComponent("releases/41"), !isUpload), (there.appendingPathComponent("releases/42"), !isUpload)] {
                try Self.write("changed", isSource ? "newer" : "old", isSource ? 1_700_000_000 : 1_600_000_000, in: side)
                if isSource {
                    for index in 0..<files {
                        try Self.write("new\(index)", "new", 1_700_000_000, in: side)
                    }
                } else if isUpload {
                    try Self.write("extra", "extra", 1_600_000_000, in: side)
                }
            }
        }

        deinit {
            [here, there].forEach(Fixtures.removeTree)
        }

        private static func write(_ name: String, _ text: String, _ date: Int, in folder: URL) throws {
            let url = folder.appendingPathComponent(name)
            try Data(text.utf8).write(to: url)
            try Fixtures.setModified(url, date)
        }

        // Each file with what it holds.
        static func contents(_ folder: URL) -> [String: String] {
            Dictionary(uniqueKeysWithValues: Fixtures.names(in: folder).map { ($0, (try? String(contentsOf: folder.appendingPathComponent($0), encoding: .utf8)) ?? "") })
        }

        func release(_ number: Int) -> URL {
            there.appendingPathComponent("releases/\(number)")
        }

        // Makes `current` lead to the second one, as a release does.
        func goLive() {
            symlink("releases/42", there.appendingPathComponent("next").path)
            rename(there.appendingPathComponent("next").path, there.appendingPathComponent("current").path)
        }

        @MainActor
        func compare() async throws -> FolderComparison {
            place = try await SyncBench.place(SyncBench.path(here), SyncBench.path(there.appendingPathComponent("current")), bench.session)
            return try await SyncBench.compare(place, bench.session)
        }

        @MainActor
        func plan(_ direction: SyncDirection) async throws -> SyncPlan {
            let comparison = try await compare()
            return SyncBench.everything(comparison, direction, at: place)
        }

        @MainActor
        func state(_ id: TransferQueue.ID) -> TransferQueue.State? {
            queue.items.first { $0.id == id }?.state
        }

        @MainActor
        func report(_ id: TransferQueue.ID) async throws -> TransferQueue.Report {
            var report: TransferQueue.Report?
            let ended = await SyncBench.eventually { [self] in
                if case .finished(let ended)? = state(id) {
                    report = ended
                }
                return report != nil
            }
            #expect(ended)
            return try #require(report)
        }

        @MainActor
        var moved: TransferQueue.Failure {
            .init(name: SyncBench.path(there.appendingPathComponent("current")).displayText, reason: .placeChanged)
        }
    }

    // MARK: With the sftp-server of this Mac

    @Test("Makes a folder reached through a link like the other while the link leads where it did", arguments: SyncDirection.allCases)
    func followsTheLink(_ direction: SyncDirection) async throws {
        let site = try Site(files: 3, direction)
        let id = try #require(site.queue.synchronize(try await site.plan(direction)))
        let item = try #require(site.queue.items.first)
        #expect((direction == .upload ? item.to : item.from).hasSuffix("/current"))
        let report = try await site.report(id)
        #expect(report.failures.isEmpty && report.done == 4)
        #expect(Site.contents(site.release(41)) == Site.contents(site.here))
        #expect(Site.contents(site.release(42)) != Site.contents(site.release(41)) || direction == .download)
        #expect(try await site.compare().differences.isEmpty)
    }

    @Test("Does nothing when the link leads to another release by the time it is accepted, though it has the same files", arguments: SyncDirection.allCases)
    func stopsAtAnotherRelease(_ direction: SyncDirection) async throws {
        let site = try Site(files: 3, direction)
        let plan = try await site.plan(direction)
        #expect(plan.copies.count == 4)
        let before = [site.here, site.release(41), site.release(42)].map(Site.contents)
        site.goLive()
        let report = try await site.report(try #require(site.queue.synchronize(plan)))
        #expect(report.failures == [site.moved])
        #expect(report.done == 0 && report.deleted == 0 && report.pendingDeletions == plan.deletions.count)
        #expect([site.here, site.release(41), site.release(42)].map(Site.contents) == before)
    }

    @Test("Does nothing more when the link leads to another release by the time it resumes", arguments: SyncDirection.allCases)
    func stopsAtAnotherReleaseOnResuming(_ direction: SyncDirection) async throws {
        let site = try Site(files: 200, direction)
        let plan = try await site.plan(direction)
        let live = Site.contents(site.release(42))
        let id = try #require(site.queue.synchronize(plan))
        // At once, before this thread lets go: whatever it had time to copy, it is not all.
        site.queue.pause(id)
        #expect(await SyncBench.eventually { site.state(id) == .paused })
        let before = [site.here, site.release(41)].map(Site.contents)
        #expect(before[0] != before[1])
        site.goLive()
        site.queue.resume(id)
        let report = try await site.report(id)
        #expect(report.failures == [site.moved] && report.done == 0 && report.deleted == 0)
        #expect([site.here, site.release(41)].map(Site.contents) == before)
        #expect(Site.contents(site.release(42)) == live)
    }

    // MARK: With a server in memory

    @Test("Asks everything through the path the folder resolved to, and refreshes the pane by the one it shows")
    func usesTheResolvedPath() async throws {
        let bench = try SyncBench()
        bench.server.put(.link(Array("/r".utf8)), at: "/cur")
        bench.remote = FilePath(absolute: Array("/cur".utf8))!
        try bench.file("new", here: Self.new)
        try bench.file("old", there: Self.old)
        let plan = try await bench.plan(.upload)
        #expect(try await bench.carryOut(plan).deleted == 1)
        let named = bench.server.requests.filter { request in
            if case .realPath = request { false } else { request.encoded().contains(sequence: Array("/cur".utf8)) }
        }
        #expect(named.isEmpty)
        #expect(bench.there == ["new 5"])
    }

    @Test("Compares and reads the contents through the path the folder resolved to, whatever the link does meanwhile")
    func readsTheResolvedPath() async throws {
        let bench = try Self.linked()
        try bench.file("f", here: (3, Self.new.date), there: Self.old)
        let model = ComparisonModel(
            local: SyncBench.path(bench.folder), remote: bench.remote, direction: .upload, excluding: .standard, session: bench.session,
            server: .named("server"), hostKey: .usual, source: LocalDirectory(), transfers: bench.queue
        )
        defer { model.close() }
        model.compare()
        #expect(await SyncBench.eventually { model.filesToCheck(includingSame: false) == 1 })
        bench.server.put(.link(Array("/live".utf8)), at: "/cur")
        model.checkContents()
        #expect(await SyncBench.eventually { model.contentEnd != nil })
        // Its bytes are others: it was read, and not looked for in the other folder.
        #expect(model.contentEnd == .read(.init(different: 1)))
        let marks = try #require(model.marks)
        let id = try #require(model.synchronize(marks))
        #expect(try await bench.report(id).failures.map(\.reason) == [.placeChanged])
    }

    // Changes one of the two folders for another with the same things in it.
    private static func move(_ bench: SyncBench, here: Bool) throws {
        if here {
            let aside = bench.trash.appendingPathComponent("aside")
            try FileManager.default.moveItem(at: bench.folder, to: aside)
            try FileManager.default.copyItem(at: aside, to: bench.folder)
        } else {
            for path in bench.server.paths where path.hasPrefix("/r") {
                bench.server.put(try #require(bench.server.node(at: path)), at: "/live" + path.dropFirst(2))
            }
            bench.server.put(.link(Array("/live".utf8)), at: "/cur")
        }
    }

    private static func linked() throws -> SyncBench {
        let bench = try SyncBench()
        bench.server.put(.link(Array("/r".utf8)), at: "/cur")
        bench.remote = FilePath(absolute: Array("/cur".utf8))!
        return bench
    }

    @Test("Does nothing when either folder is another one, whatever the plan has to do", arguments: SyncDirection.allCases, [false, true])
    func stopsInAnotherPlace(_ direction: SyncDirection, here: Bool) async throws {
        let isUpload = direction == .upload
        for what in ["copies", "folders", "deletions", "dates"] {
            let bench = try Self.linked()
            func file(_ name: String, atSource: Bool, _ facts: SyncBench.Facts) throws {
                try bench.file(name, here: atSource == isUpload ? facts : nil, there: atSource == isUpload ? nil : facts)
            }
            switch what {
            case "copies":
                try file("f", atSource: true, Self.new)
            case "folders" where isUpload:
                try FileManager.default.createDirectory(at: bench.url("d"), withIntermediateDirectories: false)
            case "folders":
                bench.folders("d")
            case "deletions":
                try file("f", atSource: false, Self.old)
            default:
                try file("f", atSource: true, Self.new)
                try file("f", atSource: false, (Self.new.size, Self.old.date))
            }
            let comparison = try await bench.compare()
            let plan = what == "dates"
                ? SyncPlan(settingDatesOf: comparison.differences, in: comparison, at: bench.place, direction)
                : SyncBench.everything(comparison, direction, at: bench.place)
            #expect(!plan.isEmpty)
            try Self.move(bench, here: here)
            let before = (bench.here, bench.server.paths, bench.server.requests.count)
            let report = try await bench.carryOut(plan)
            #expect(report.failures == [.init(name: (here ? bench.place.local : bench.remote).displayText, reason: .placeChanged)], "\(what)")
            #expect(report.done + report.deleted + report.datesSet == 0)
            #expect(bench.here == before.0 && bench.server.paths == before.1 && bench.trashedNames.isEmpty)
            // It only asked where the folder is.
            #expect(bench.server.requests.dropFirst(before.2).allSatisfy { request in
                switch request {
                case .realPath, .linkStat, .extended: true
                default: false
                }
            })
        }
    }

    @Test("Deletes nothing when the folder became another one while it copied", arguments: [false, true])
    func looksAgainBeforeDeleting(here: Bool) async throws {
        let bench = try Self.linked()
        try bench.file("new", here: Self.new)
        try bench.file("z", there: Self.old)
        let plan = try await bench.plan(.upload)
        bench.server.holdsReplies = { if case .rename = $0 { true } else { false } }
        let id = try bench.start(plan)
        #expect(await SyncBench.eventually { bench.server.heldCount == 1 })
        try Self.move(bench, here: here)
        bench.server.holdsReplies = nil
        bench.transport.release(bench.server.takeHeld())
        let report = try await bench.report(id)
        #expect(report.done == 1 && report.deleted == 0 && report.pendingDeletions == 1)
        #expect(report.failures.map(\.reason) == [.placeChanged])
        #expect(bench.removals.isEmpty)
    }

    // A server that leaves the links of a path as they are, with two releases that hold the same and `/cur` leading to the first.
    private static func unresolved(here: Bool = true) throws -> SyncBench {
        let bench = try SyncBench()
        bench.server.followsLinksOnTheWay = true
        bench.server.realPaths = [Array("/cur/public".utf8): Array("/cur/public".utf8)]
        for release in ["/41", "/42"] {
            bench.server.put(.folder, at: release)
            bench.server.put(.folder, at: release + "/public")
            bench.server.put(.file(.init(data: [1, 2, 3], modified: UInt32(Self.old.date))), at: release + "/public/extra")
        }
        bench.server.put(.link(Array("/41".utf8)), at: "/cur")
        bench.remote = FilePath(absolute: Array("/cur/public".utf8))!
        try bench.file("new", here: Self.new)
        return bench
    }

    private static func model(_ bench: SyncBench) -> ComparisonModel {
        ComparisonModel(
            local: SyncBench.path(bench.folder), remote: bench.remote, direction: .upload, excluding: .standard, session: bench.session,
            server: .named("server"), hostKey: .usual, source: LocalDirectory(), transfers: bench.queue
        )
    }

    private static func result(_ model: ComparisonModel) -> FolderComparison? {
        if case .done(let comparison) = model.state { comparison } else { nil }
    }

    @Test("Compares but carries out nothing in a folder reached through a link the server does not resolve")
    func refusesAnUnresolvedLink() async throws {
        let bench = try Self.unresolved()
        let model = Self.model(bench)
        defer { model.close() }
        model.compare()
        #expect(await SyncBench.eventually { Self.result(model) != nil })
        #expect(Self.result(model)?.differences.count == 2 && model.isBehindLink)
        model.markAll(.all, true)
        bench.server.put(.link(Array("/42".utf8)), at: "/cur")
        let id = model.synchronize(try #require(model.marks))
        #expect(id == nil)
        if let id {
            _ = try await bench.report(id)
        }
        #expect(bench.server.node(at: "/42/public/new") == nil && bench.server.node(at: "/42/public/extra") != nil)
        #expect(bench.server.node(at: "/41/public/new") == nil && bench.server.node(at: "/41/public/extra") != nil)

        // Nor are the dates of what is identical matched.
        try Data([1, 2, 3]).write(to: bench.url("extra"))
        model.compare()
        #expect(await SyncBench.eventually { Self.result(model) != nil })
        model.checkContents()
        #expect(await SyncBench.eventually { model.contentEnd != nil })
        #expect(Self.result(model)?.identical.count == 1 && model.matchDates() == nil)
        #expect(bench.queue.items.isEmpty)
    }

    @Test("Carries out a plan below folders the account may not look at, and not below one the server fails to look at", arguments: [3, 4] as [UInt32])
    func looksAtTheWay(code: UInt32) async throws {
        let bench = try Self.unresolved()
        bench.server.put(.folder, at: "/cur")
        bench.server.put(.folder, at: "/cur/public")
        bench.server.answers = { request, path in
            if case .linkStat = request, path == Array("/cur".utf8) { .status(code) } else { nil }
        }
        let model = Self.model(bench)
        defer { model.close() }
        model.compare()
        #expect(await SyncBench.eventually { Self.result(model) != nil })
        #expect(!model.isBehindLink)
        let marks = try #require(model.marks)
        let id = try #require(model.synchronize(marks))
        let report = try await bench.report(id)
        #expect(report.failures.map(\.reason) == (code == 3 ? [] : [.failed(.browse(.refused(message: "")))]))
        #expect((bench.server.node(at: "/cur/public/new") != nil) == (code == 3))
    }

    @Test("Looks at every folder on the way at once")
    func looksAtTheWayAtOnce() async throws {
        let bench = try Self.unresolved()
        bench.server.holdsReplies = { if case .linkStat = $0 { true } else { false } }
        let model = Self.model(bench)
        model.compare()
        #expect(await SyncBench.eventually { bench.server.heldCount == 2 })
        model.close()
    }

    @Test("Does nothing on a server with another key, or whose key is not known, from the start and on resuming", arguments: [false, true], [false, true])
    func stopsAtAnotherKey(isKnown: Bool, resuming: Bool) async throws {
        let bench = try SyncBench()
        try bench.file("new", here: Self.new)
        try bench.file("old", there: Self.old)
        let plan = try await bench.plan(.upload)
        // One not known is only that of its own connection.
        #expect(TransferQueue.HostKey(nil) != TransferQueue.HostKey(nil))
        let other = isKnown ? TransferQueue.HostKey.named("b") : TransferQueue.HostKey(nil)
        let id: TransferQueue.ID
        if resuming {
            bench.server.holdsReplies = { if case .realPath = $0 { true } else { false } }
            id = try bench.start(plan)
            #expect(await SyncBench.eventually { bench.server.heldCount == 1 })
            bench.transport.close()
            bench.queue.connectionLost()
            #expect(await SyncBench.eventually { bench.state(id) == .interrupted })
            _ = bench.server.takeHeld()
            bench.server.holdsReplies = nil
            try bench.connectAgain(hostKey: other)
            bench.queue.resume(id)
        } else {
            try bench.connectAgain(hostKey: other)
            id = try bench.start(plan)
        }
        let report = try await bench.report(id)
        #expect(report.failures == [.init(name: "/r", reason: .placeChanged)] && report.done == 0 && report.deleted == 0)
        #expect(bench.there == ["old 3"])
    }

    @Test("Does nothing when a folder on the way became a link the server does not resolve")
    func stopsAtANewLink() async throws {
        let bench = try Self.unresolved()
        bench.server.put(.folder, at: "/cur")
        bench.server.put(.folder, at: "/cur/public")
        bench.server.put(.file(.init(data: [1, 2, 3], modified: UInt32(Self.old.date))), at: "/cur/public/extra")
        let plan = try await bench.plan(.upload)
        #expect(plan.copies.count == 1 && plan.deletions.count == 1)
        for path in bench.server.paths where path.hasPrefix("/cur/") {
            bench.server.remove(at: path)
        }
        bench.server.put(.link(Array("/42".utf8)), at: "/cur")
        let report = try await bench.report(try bench.start(plan))
        #expect(report.failures.map(\.reason) == [.placeChanged])
        #expect(bench.server.node(at: "/42/public/new") == nil && bench.server.node(at: "/42/public/extra") != nil)
    }

    @Test("Does nothing with a server that says another place each time, and says why when it refuses to say it")
    func survivesAServerThatLies() async throws {
        for answer in ["another", "relative", "gone", "refused", "a file", "hidden"] {
            let bench = try SyncBench()
            try bench.file("f", here: Self.new)
            try bench.file("z", there: Self.old)
            let plan = try await bench.plan(.upload)
            let count = OSAllocatedUnfairLock(initialState: 0)
            bench.server.answers = { request, _ in
                switch (request, answer) {
                case (.realPath, "another"): .names([(Array("/r\(count.withLock { $0 += 1; return $0 })".utf8), FileAttributes())])
                case (.realPath, "relative"): .names([(Array("r".utf8), FileAttributes())])
                case (.realPath, "gone"): .status(2)
                case (.realPath, "refused"): .refusal(4, Array(repeating: 0x61, count: 1_000))
                case (.linkStat(_, let path), "a file") where path == Array("/r".utf8): .attributes(Listed.file())
                case (.linkStat(_, let path), "hidden") where path == Array("/r".utf8): .status(3)
                default: nil
                }
            }
            let report = try await bench.carryOut(plan)
            #expect(report.failures.map(\.reason) == [
                answer == "refused" ? .failed(.browse(.refused(message: String(repeating: "a", count: 200))))
                    : answer == "hidden" ? .failed(.browse(.accessDenied)) : .placeChanged,
            ], "\(answer)")
            // It is told once and of the folder: nothing inside it was tried.
            #expect(report.failures.map(\.name) == ["/r"], "\(answer)")
            #expect(bench.there == ["z 3"])
        }
    }

    @Test("Looks at the folder of this Mac again each time it opens it")
    func opensTheSameFolder() async throws {
        let bench = try SyncBench()
        _ = try SyncFolders(bench.place)
        try Self.move(bench, here: true)
        #expect(throws: SyncPlace.Moved.self) { _ = try SyncFolders(bench.place) }
        try FileManager.default.removeItem(at: bench.folder)
        #expect(throws: SyncPlace.Moved.self) { _ = try SyncFolders(bench.place) }
        #expect(SyncFolders.reason(SyncPlace.Moved()) == .placeChanged)
        // One that could not be told when it was compared is never the same.
        #expect(throws: SyncPlace.Moved.self) {
            _ = try SyncPlace(server: .named("server"), hostKey: .usual, remote: SyncBench.remote, resolved: SyncBench.remote, local: SyncBench.path(bench.trash), identity: nil).openLocal()
        }
    }

    @Test("Pauses while it asks where the folder is, with a server that does not answer, and does nothing until it resumes")
    func pausesWhileAsking() async throws {
        let bench = try SyncBench()
        try bench.file("f", here: Self.new)
        let plan = try await bench.plan(.upload)
        bench.server.holdsReplies = { if case .realPath = $0 { true } else { false } }
        let id = try bench.start(plan)
        #expect(await SyncBench.eventually { bench.server.heldCount == 1 })
        bench.queue.pause(id)
        #expect(await SyncBench.eventually { bench.state(id) == .paused })
        #expect(bench.there.isEmpty)
        bench.server.holdsReplies = nil
        bench.transport.release(bench.server.takeHeld())
        bench.queue.resume(id)
        #expect(try await bench.report(id).done == 1)
    }
}

extension Array where Element == UInt8 {
    fileprivate func contains(sequence: [UInt8]) -> Bool {
        indices.contains { self[$0...].starts(with: sequence) }
    }
}
