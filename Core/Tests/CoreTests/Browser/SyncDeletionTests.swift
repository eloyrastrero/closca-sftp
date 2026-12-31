// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os
import Testing
@testable import Browser
@testable import Core

@Suite("Deleting what a comparison marked", .timeLimit(.minutes(10)))
@MainActor
struct SyncDeletionTests {
    private static let old = SyncBench.old
    private static let new = SyncBench.new

    // MARK: Whether anything is deleted at all

    @Test("Deletes nothing unless marked, and only what is marked")
    func deletesOnlyWhatIsMarked() async throws {
        let bench = try SyncBench()
        try bench.file("new", here: Self.new)
        for name in ["a", "old/x", "old/y"] {
            try bench.file(name, there: Self.old)
        }
        let comparison = try await bench.compare()
        #expect(try await bench.carryOut(SyncPlan(SyncMarks(comparison, .upload), at: bench.place)).deleted == 0)
        #expect(bench.removals.isEmpty)

        let again = try await bench.compare()
        var marks = SyncMarks(again, .upload)
        marks.set(try #require(again.differences.first { $0.remote?.name == Fixtures.name("x") }).id, true)
        #expect(try await bench.carryOut(SyncPlan(marks, at: bench.place)).deleted == 1)
        #expect(bench.removals == ["old/x"])
        #expect(bench.there == ["a 3", "new 5", "old", "old/y 3"])
    }

    @Test("Deletes after everything is copied, never before")
    func copiesFirst() async throws {
        let bench = try SyncBench()
        for index in 0..<150 {
            try bench.file("new\(index)", here: Self.new)
        }
        try bench.file("old", there: Self.old)
        let plan = try await bench.plan(.upload)
        #expect(try await bench.carryOut(plan).deleted == 1)
        let requests = bench.server.requests
        let removal = try #require(requests.firstIndex { if case .remove(_, let path) = $0 { path == Array("/r/old".utf8) } else { false } })
        let placed = requests[..<removal].count { if case .rename = $0 { true } else { false } }
        #expect(placed == 150)
    }

    @Test("Deletes nothing when a single file could not be copied, and says how many are left", arguments: SyncDirection.allCases)
    func deletesNothingAfterAFailure(_ direction: SyncDirection) async throws {
        let bench = try SyncBench()
        let isUpload = direction == .upload
        for name in ["a", "b", "c"] {
            try bench.file(name, here: isUpload ? Self.new : nil, there: isUpload ? nil : Self.new)
        }
        for name in ["y", "z"] {
            try bench.file(name, here: isUpload ? nil : Self.old, there: isUpload ? Self.old : nil)
        }
        let plan = try await bench.plan(direction)
        if isUpload {
            chmod(bench.url("b").path, 0)
        } else {
            bench.server.answers = { request, path in
                if case .linkStat = request, path == Array("/r/b".utf8) { .status(3) } else { nil }
            }
        }
        let report = try await bench.carryOut(plan)
        #expect(report.done == 2 && report.failureCount == 1 && report.deleted == 0 && report.pendingDeletions == 2)
        #expect(bench.removals.isEmpty && bench.trashedNames.isEmpty)
        #expect(bench.log.last?.contains("2 not deleted") == true)
    }

    @Test("Deletes nothing when a folder could not be made")
    func deletesNothingWithoutAFolder() async throws {
        let bench = try SyncBench()
        try FileManager.default.createDirectory(at: bench.url("empty"), withIntermediateDirectories: false)
        try bench.file("z", there: Self.old)
        let plan = try await bench.plan(.upload)
        #expect(plan.folders.count == 1 && plan.copies.isEmpty)
        bench.folders("empty")
        let report = try await bench.carryOut(plan)
        #expect(report.failureCount == 1 && report.pendingDeletions == 1)
        #expect(bench.removals.isEmpty)
    }

    @Test("Deletes nothing when a file was left halfway on the server")
    func deletesNothingAfterLeavingAFileHalfway() async throws {
        let bench = try SyncBench()
        bench.server.refusesTemporaryFiles = true
        try bench.file("f", here: Self.new, there: Self.old)
        try bench.file("z", there: Self.old)
        let plan = try await bench.plan(.upload)
        bench.server.losesWrites = true
        let id = try bench.start(plan)
        let report = try await bench.report(id)
        #expect(report.reasons == ["f": .failedHalfway(.sizeMismatch)])
        #expect(report.pendingDeletions == 1 && report.deleted == 0)
        #expect(bench.removals.isEmpty)
    }

    // MARK: What the source says

    enum Source: CaseIterable, Sendable {
        case hasIt, hasALink, hasAFolder, parentIsLink, parentIsGone, parentIsFile, rootIsGone, refuses
    }

    @Test("Deletes nothing the source has now, nor when it does not say plainly that it has not", arguments: SyncDirection.allCases, Source.allCases)
    func keepsWhatTheSourceMayHave(_ direction: SyncDirection, _ source: Source) async throws {
        let bench = try SyncBench()
        let isUpload = direction == .upload
        try bench.file("d/same", here: Self.new, there: Self.new)
        try bench.file("d/z", here: isUpload ? nil : Self.old, there: isUpload ? Self.old : nil)
        try bench.file("d/old/a", here: isUpload ? nil : Self.old, there: isUpload ? Self.old : nil)
        try FileManager.default.createDirectory(at: bench.trash.appendingPathComponent("elsewhere"), withIntermediateDirectories: false)
        let plan = try await bench.plan(direction)
        #expect(plan.deletions.count == 3)
        let server = bench.server
        switch (source, isUpload) {
        case (.hasIt, _):
            for name in ["d/z", "d/old"] {
                try bench.file(name, here: isUpload ? Self.new : nil, there: isUpload ? nil : Self.new)
            }
        case (.hasALink, true):
            for name in ["d/z", "d/old"] { symlink("nowhere", bench.url(name).path) }
        case (.hasALink, false):
            for name in ["d/z", "d/old"] { server.put(.link(Array("/nowhere".utf8)), at: "/r/" + name) }
        case (.hasAFolder, true):
            for name in ["d/z", "d/old"] { try FileManager.default.createDirectory(at: bench.url(name), withIntermediateDirectories: false) }
        case (.hasAFolder, false):
            for name in ["d/z", "d/old"] { bench.folders(name) }
        case (.parentIsLink, true):
            try FileManager.default.removeItem(at: bench.url("d"))
            symlink(bench.trash.appendingPathComponent("elsewhere").path, bench.url("d").path)
        case (.parentIsLink, false):
            server.remove(at: "/r/d/same")
            server.put(.folder, at: "/elsewhere")
            server.put(.link(Array("/elsewhere".utf8)), at: "/r/d")
            server.followsLinksOnTheWay = true
        case (.parentIsGone, true):
            try FileManager.default.removeItem(at: bench.url("d"))
        case (.parentIsGone, false):
            server.remove(at: "/r/d/same")
            server.remove(at: "/r/d")
        case (.parentIsFile, true):
            try FileManager.default.removeItem(at: bench.url("d"))
            try Data().write(to: bench.url("d"))
        case (.parentIsFile, false):
            server.remove(at: "/r/d/same")
            server.put(.file(.init(data: [])), at: "/r/d")
        case (.rootIsGone, true):
            try FileManager.default.moveItem(at: bench.folder, to: bench.trash.appendingPathComponent("moved"))
        case (.rootIsGone, false):
            for path in ["/r", "/r/d", "/r/d/same"] { server.remove(at: path) }
        case (.refuses, true):
            chmod(bench.url("d").path, 0o600)
        case (.refuses, false):
            server.answers = { request, path in
                if case .linkStat = request, [Array("/r/d/z".utf8), Array("/r/d/old".utf8)].contains(path) { .status(3) } else { nil }
            }
        }

        let report = try await bench.carryOut(plan)

        guard source != .rootIsGone else {
            #expect(report.failures.map(\.reason) == [.placeChanged])
            #expect(report.pendingDeletions == 3 && report.deleted == 0)
            #expect(bench.removals.isEmpty && bench.trashedNames.isEmpty)
            return
        }
        #expect(report.failures.first { $0.name == "d/z" }?.reason == .appearedInSource)
        #expect(report.failures.allSatisfy { [.appearedInSource, .notEmptied(names: ["a"])].contains($0.reason) })
        #expect(report.deleted == 0)
        #expect(bench.removals.isEmpty && bench.trashedNames.isEmpty)
    }

    @Test("Looks at the source again in each batch")
    func looksAtTheSourceAgain() async throws {
        let bench = try SyncBench()
        for index in 0..<200 {
            try bench.file("old/\(1_000 + index)", there: Self.old)
        }
        let plan = try await bench.plan(.upload)
        let url = bench.url("old")
        let removals = OSAllocatedUnfairLock(initialState: 0)
        bench.server.answers = { request, _ in
            if case .remove = request, removals.withLock({ $0 += 1; return $0 }) == 1 {
                try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            }
            return nil
        }
        let report = try await bench.carryOut(plan)
        #expect(report.deleted == 64)
        #expect(bench.removals.count == 64)
        #expect(report.failureCount == 137)
        #expect(report.failures.allSatisfy { $0.reason == .appearedInSource })
    }

    // MARK: What the destination has

    @Test("Never deletes through a folder that is now a link to another with the same file", arguments: SyncDirection.allCases)
    func deletesThroughNoLink(_ direction: SyncDirection) async throws {
        let bench = try SyncBench()
        let isUpload = direction == .upload
        bench.server.followsLinksOnTheWay = true
        try bench.file("d/same", here: Self.new, there: Self.new)
        for name in ["d/z", "old/in/a"] {
            try bench.file(name, here: isUpload ? nil : Self.old, there: isUpload ? Self.old : nil)
        }
        let plan = try await bench.plan(direction)
        // `d` and `old` lead now to folders of `live`, which have the same inside.
        if isUpload {
            for name in ["d/z", "d/same", "old/in/a", "old/in"] { bench.server.remove(at: "/r/" + name) }
            for name in ["d", "old"] { bench.server.put(.link(Array("/r/live/\(name)".utf8)), at: "/r/" + name) }
            bench.put("live/d/z", Self.old)
            bench.put("live/d/same", Self.new)
            bench.put("live/old/in/a", Self.old)
        } else {
            try FileManager.default.createDirectory(at: bench.url("live"), withIntermediateDirectories: false)
            for name in ["d", "old"] {
                try FileManager.default.moveItem(at: bench.url(name), to: bench.url("live/" + name))
                symlink("live/" + name, bench.url(name).path)
            }
        }
        let before = (bench.here, bench.there)

        let report = try await bench.carryOut(plan)

        #expect(report.reasons["d/z"] == .changedSinceCompared)
        #expect(report.reasons["old"] == .changedSinceCompared)
        #expect(report.deleted == 0)
        #expect(bench.here == before.0)
        #expect(bench.there == before.1)
        #expect(bench.removals.isEmpty && bench.trashedNames.isEmpty)
    }

    enum Change: CaseIterable, Sendable {
        case size, date, link, folder
    }

    @Test("Never deletes a file that is not what was seen", arguments: SyncDirection.allCases, Change.allCases)
    func keepsWhatChanged(_ direction: SyncDirection, _ change: Change) async throws {
        let bench = try SyncBench()
        let isUpload = direction == .upload
        try bench.file("z", here: isUpload ? nil : Self.old, there: isUpload ? Self.old : nil)
        let plan = try await bench.plan(direction)
        let url = bench.url("z")
        switch change {
        case .size, .date:
            let facts = change == .size ? (4, Self.old.date) : (Self.old.size, Self.old.date + 1)
            try bench.file("z", here: isUpload ? nil : facts, there: isUpload ? facts : nil)
        case .link where isUpload:
            bench.server.put(.link([1, 2, 3]), at: "/r/z")
        case .folder where isUpload:
            bench.server.put(.folder, at: "/r/z")
        case .link, .folder:
            try FileManager.default.removeItem(at: url)
            change == .link ? _ = symlink("abc", url.path) : try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        }
        let report = try await bench.carryOut(plan)
        #expect(report.reasons == ["z": .changedSinceCompared])
        #expect(bench.removals.isEmpty && bench.trashedNames.isEmpty)
    }

    @Test("Never deletes something whose size or date nobody saw, though a plan had it", arguments: SyncDirection.allCases)
    func keepsWhatIsNotKnown(_ direction: SyncDirection) async throws {
        let bench = try SyncBench()
        let isUpload = direction == .upload
        bench.server.reportsTimes = false
        try bench.file("z", here: isUpload ? nil : Self.old, there: isUpload ? Self.old : nil)
        if !isUpload {
            // A date before 1970 has no place in the 32 bits of SFTP.
            try Fixtures.setModified(bench.url("z"), -5)
        }
        let path = RelativePath([Fixtures.name("z")])
        let plan = SyncPlan(direction, at: bench.place, deletions: [
            .init(destination: path, absentInSource: path, shared: 0, facts: .init(kind: .file, size: 3, modified: nil), isFolder: false, inside: 0),
        ])
        let report = try await bench.carryOut(plan)
        #expect(report.reasons == ["z": .changedSinceCompared])
        #expect(bench.removals.isEmpty && bench.trashedNames.isEmpty)
    }

    @Test("Never removes as a folder what was seen as a file, nor as a file what is a folder in the plan")
    func keepsKinds() async throws {
        let bench = try SyncBench()
        bench.folders("old")
        let plan = try await bench.plan(.upload)
        bench.server.put(.file(.init(data: [])), at: "/r/old")
        #expect(try await bench.carryOut(plan).reasons == ["old": .changedSinceCompared])
        #expect(bench.removals.isEmpty)
    }

    @Test("Counts as deleted what is already gone, alone or with the folder it was in", arguments: SyncDirection.allCases)
    func countsWhatIsGone(_ direction: SyncDirection) async throws {
        let bench = try SyncBench()
        let isUpload = direction == .upload
        for name in ["z", "old/in/a", "old/b"] {
            try bench.file(name, here: isUpload ? nil : Self.old, there: isUpload ? Self.old : nil)
        }
        let plan = try await bench.plan(direction)
        if isUpload {
            for name in ["z", "old/in/a", "old/in", "old/b", "old"] { bench.server.remove(at: "/r/" + name) }
        } else {
            try FileManager.default.removeItem(at: bench.url("z"))
            try FileManager.default.removeItem(at: bench.url("old"))
        }
        let report = try await bench.carryOut(plan)
        #expect(report.deleted == 5 && report.failureCount == 0)
        #expect(bench.removals.isEmpty && bench.trashedNames.isEmpty)
    }

    @Test("Does not say it is deleted when the whole folder compared is gone", arguments: SyncDirection.allCases)
    func saysTheRootIsGone(_ direction: SyncDirection) async throws {
        let bench = try SyncBench()
        let isUpload = direction == .upload
        try bench.file("z", here: isUpload ? nil : Self.old, there: isUpload ? Self.old : nil)
        let plan = try await bench.plan(direction)
        if isUpload {
            bench.server.remove(at: "/r/z")
            bench.server.remove(at: "/r")
        } else {
            try FileManager.default.moveItem(at: bench.folder, to: bench.trash.appendingPathComponent("moved"))
        }
        let report = try await bench.carryOut(plan)
        #expect(report.failures.map(\.reason) == [.placeChanged])
        #expect(report.deleted == 0 && report.pendingDeletions == 1)
    }

    @Test("Deletes nothing on the server when the folder of this Mac goes away once it began, which tells nothing of what it had")
    func keepsEverythingWithoutTheSource() async throws {
        let bench = try SyncBench()
        try bench.file("z", there: Self.old)
        try bench.file("old/a", there: Self.old)
        let plan = try await bench.plan(.upload)
        try FileManager.default.moveItem(at: bench.folder, to: bench.trash.appendingPathComponent("moved"))
        let deletion = SyncDeletion(plan: plan, session: bench.session, local: LocalDirectory(), isHalted: { false }, giveUp: { false })
        var reasons: [TransferQueue.FailureReason] = []
        try deletion.run(removed: []) { indices, outcome in
            guard case .failed(let reason) = outcome else {
                Issue.record("It says that \(indices) went")
                return
            }
            reasons.append(reason)
        }
        #expect(reasons.count == 3 && reasons.allSatisfy { $0 == .appearedInSource })
        #expect(bench.removals.isEmpty)
        #expect(bench.there == ["old", "old/a 3", "z 3"])
    }

    // MARK: Folders of the server

    @Test("Deletes of a folder of the server only what was seen, and leaves it with what appeared, whose name it says")
    func keepsWhatAppearedInAFolder() async throws {
        let bench = try SyncBench()
        for name in ["old/a", "old/in/b"] {
            try bench.file(name, there: Self.old)
        }
        let plan = try await bench.plan(.upload)
        for name in ["old/in/later\u{202E}", "old/in/more", "old/in/much", "old/in/zzz"] {
            bench.put(name, Self.new)
        }
        let report = try await bench.carryOut(plan)
        #expect(report.reasons == ["old/in": .notEmptied(names: ["later⟨202E⟩", "more", "much"]), "old": .notEmptied(names: ["in"])])
        #expect(report.deleted == 2)
        #expect(bench.removals == ["old/a", "old/in/b", "old/in/"] || bench.removals == ["old/in/b", "old/a", "old/in/"])
        #expect(bench.there.count == 6)
    }

    @Test("Says which names left out of the comparison keep a folder of the server")
    func saysWhatWasLeftOut() async throws {
        let bench = try SyncBench()
        try bench.file("old/a", there: Self.old)
        bench.put("old/.git/config", Self.old)
        let report = try await bench.carryOut(try await bench.plan(.upload))
        #expect(report.reasons == ["old": .notEmptied(names: [".git"])])
        #expect(bench.there == ["old", "old/.git", "old/.git/config 3"])
    }

    @Test("Does not ask for a folder to be removed when something inside it was not")
    func keepsAFolderWithAFailure() async throws {
        let bench = try SyncBench()
        for name in ["old/a", "old/in/b"] {
            try bench.file(name, there: Self.old)
        }
        let plan = try await bench.plan(.upload)
        bench.server.answers = { request, path in
            if case .remove = request, path == Array("/r/old/in/b".utf8) { .status(3) } else { nil }
        }
        let report = try await bench.carryOut(plan)
        #expect(report.reasons == [
            "old/in/b": .failed(.browse(.accessDenied)), "old/in": .notEmptied(names: ["b"]), "old": .notEmptied(names: ["in"]),
        ])
        #expect(!bench.removals.contains { $0.hasSuffix("/") })
        #expect(report.deleted == 1)
    }

    @Test("Says why the server refuses to remove an empty folder, or to look at something")
    func saysRefusals() async throws {
        let bench = try SyncBench()
        bench.folders("empty")
        bench.put("z", Self.old)
        let plan = try await bench.plan(.upload)
        bench.server.answers = { request, path in
            switch request {
            case .removeDirectory: .status(3)
            case .linkStat where path == Array("/r/z".utf8): .status(3)
            default: nil
            }
        }
        let report = try await bench.carryOut(plan)
        #expect(report.reasons == ["empty": .failed(.browse(.accessDenied)), "z": .failed(.browse(.accessDenied))])
    }

    // MARK: The Trash

    @Test("Sends a whole folder of this Mac to the Trash at once, with what the Finder left in it, and a file by itself")
    func trashesWholeFolders() async throws {
        let bench = try SyncBench()
        for name in ["old/a", "old/in/b", "z"] {
            try bench.file(name, here: Self.old)
        }
        let plan = try await bench.plan(.download)
        for name in ["old/.DS_Store", "old/in/._b"] {
            try Data([1]).write(to: bench.url(name))
        }
        let report = try await bench.carryOut(plan)
        #expect(report.deleted == 5 && report.failureCount == 0)
        #expect(bench.trashedNames == ["old", "z"])
        #expect(bench.here.isEmpty)
    }

    @Test("Sends only the files marked when a folder of this Mac is not marked whole")
    func trashesFilesByThemselves() async throws {
        let bench = try SyncBench()
        for name in ["old/a", "old/b", "old/in/c"] {
            try bench.file(name, here: Self.old)
        }
        let comparison = try await bench.compare()
        var marks = SyncMarks(comparison, .download)
        marks.set(0, true)
        marks.set(try #require(comparison.differences.first { $0.local?.name == Fixtures.name("b") }).id, false)
        let report = try await bench.carryOut(SyncPlan(marks, at: bench.place))
        #expect(report.deleted == 3)
        #expect(bench.trashedNames == ["old/a", "old/in"] || bench.trashedNames == ["old/in", "old/a"])
        #expect(bench.here == ["old", "old/b 3"])
    }

    enum Inside: CaseIterable, Sendable {
        case more, moreDeeper, less, size, date, link, folderNamedByTheFinder, linkNamedByTheFinder, leftOut, unreadable, moreAndLess, moreAndDate

        // Only what was not seen has names to tell: what was seen and is not there still has changed, whatever else there is.
        var reason: TransferQueue.FailureReason {
            switch self {
            case .more: .notEmptied(names: ["c⟨202E⟩"])
            case .moreDeeper: .notEmptied(names: ["in/c"])
            case .folderNamedByTheFinder: .notEmptied(names: ["._in"])
            case .linkNamedByTheFinder: .notEmptied(names: [".DS_Store"])
            case .leftOut: .notEmptied(names: [".git"])
            case .less, .size, .date, .link, .moreAndLess, .moreAndDate: .changedSinceCompared
            case .unreadable: .failed(.browse(.accessDenied))
            }
        }
    }

    @Test("Touches nothing of a folder of this Mac that does not hold exactly what was seen", arguments: Inside.allCases)
    func keepsFoldersThatChanged(_ inside: Inside) async throws {
        let bench = try SyncBench()
        for name in ["old/a", "old/in/b"] {
            try bench.file(name, here: Self.old)
        }
        let plan = try await bench.plan(.download)
        switch inside {
        case .more: try bench.file("old/c\u{202E}", here: Self.new)
        case .moreDeeper: try bench.file("old/in/c", here: Self.new)
        case .less: try FileManager.default.removeItem(at: bench.url("old/in/b"))
        case .size: try bench.file("old/in/b", here: (4, Self.old.date))
        case .date: try bench.file("old/in/b", here: (Self.old.size, Self.old.date + 1))
        case .link:
            try FileManager.default.moveItem(at: bench.url("old/in"), to: bench.trash.appendingPathComponent("in"))
            symlink(bench.trash.appendingPathComponent("in").path, bench.url("old/in").path)
        case .folderNamedByTheFinder: try bench.file("old/._in/c", here: Self.new)
        case .linkNamedByTheFinder: symlink("a", bench.url("old/.DS_Store").path)
        case .leftOut: try bench.file("old/.git/config", here: Self.old)
        case .unreadable: chmod(bench.url("old/in").path, 0)
        case .moreAndLess:
            try bench.file("old/c", here: Self.new)
            try FileManager.default.removeItem(at: bench.url("old/in/b"))
        case .moreAndDate:
            try bench.file("old/c", here: Self.new)
            try bench.file("old/in/b", here: (Self.old.size, Self.old.date + 1))
        }
        let report = try await bench.carryOut(plan)
        #expect(report.failures.map(\.name) == ["old"])
        #expect(report.failures.first?.reason == inside.reason)
        #expect(report.deleted == 0 && report.pendingDeletions == 0)
        #expect(bench.progressOfLast?.deletionsDone == 4)
        #expect(bench.trashedNames.isEmpty)
        #expect(FileManager.default.fileExists(atPath: bench.url("old/a").path))
    }

    @Test("Says the first three names of what keeps a folder of this Mac, wherever they are in it")
    func saysWhatKeepsAFolderHere() async throws {
        let bench = try SyncBench()
        try bench.file("old/in/b", here: Self.old)
        let plan = try await bench.plan(.download)
        for name in ["w", "x", "in/y", "in/z", ".DS_Store"] {
            try bench.file("old/" + name, here: Self.new)
        }
        let reason = try await bench.carryOut(plan).reasons["old"]
        guard case .notEmptied(let names)? = reason else {
            Issue.record("It says \(String(describing: reason))")
            return
        }
        #expect(names.count == 3 && Set(names).isSubset(of: ["w", "x", "in/y", "in/z"]) && Set(names).count == 3)
        #expect(bench.trashedNames.isEmpty)
    }

    @Test("Deletes nothing on a disk with no Trash, and says so")
    func needsATrash() async throws {
        let bench = try SyncBench()
        for name in ["old/a", "z"] {
            try bench.file(name, here: Self.old)
        }
        bench.hasNoTrash.withLock { $0 = true }
        let before = bench.here
        let report = try await bench.carryOut(try await bench.plan(.download))
        #expect(report.reasons == ["old": .noTrash, "z": .noTrash])
        #expect(bench.here == before)
    }

    // MARK: Pausing, stopping and losing the connection

    // Two hundred files of the server to delete, whose removals are not answered from one on.
    private static func many(_ bench: SyncBench, holdingFrom first: Int) async throws -> (SyncPlan, OSAllocatedUnfairLock<Int>) {
        for index in 0..<200 {
            try bench.file("old/\(1_000 + index)", there: old)
        }
        let plan = try await bench.plan(.upload)
        let removals = OSAllocatedUnfairLock(initialState: 0)
        bench.server.holdsReplies = { request in
            if case .remove = request { removals.withLock { $0 += 1; return $0 } > first } else { false }
        }
        return (plan, removals)
    }

    @Test("Pauses between two batches and goes on with the rest, removing nothing twice")
    func pausesWhileDeleting() async throws {
        let bench = try SyncBench()
        let (plan, removals) = try await Self.many(bench, holdingFrom: 64)
        let id = try bench.start(plan)
        #expect(await SyncBench.eventually { removals.withLock { $0 } == 128 })
        #expect(await SyncBench.eventually { bench.state(id) == .deleting && bench.progress(id)?.deletionsDone == 64 })
        #expect(bench.queue.isBusy && bench.queue.hasCopyUnderway && bench.queue.current?.id == id)
        bench.queue.pause(id)
        #expect(bench.state(id) == .pausing)
        bench.server.holdsReplies = nil
        bench.transport.release(bench.server.takeHeld())
        #expect(await SyncBench.eventually { bench.state(id) == .paused })
        #expect(bench.removals.count == 128)
        #expect(bench.progress(id)?.deletionsDone == 128)
        // Nor did it look at the next batch.
        let looked = Set(bench.server.requests.compactMap { if case .linkStat(_, let path) = $0, path.starts(with: Array("/r/old/".utf8)) { path } else { nil } })
        #expect(looked.count == 128)

        bench.queue.resume(id)
        let report = try await bench.report(id)
        #expect(report.deleted == 201 && report.failureCount == 0 && report.pendingDeletions == 0)
        #expect(Set(bench.removals).count == 201 && bench.removals.count == 201)
        #expect(bench.there.isEmpty)
    }

    @Test("Leaves what someone puts again where it deleted something before a pause, though it is the same")
    func leavesWhatIsMadeAgain() async throws {
        let bench = try SyncBench()
        for index in 0..<100 {
            bench.folders("e\(100 + index)")
        }
        try bench.file("z", there: Self.old)
        let plan = try await bench.plan(.upload)
        let removals = OSAllocatedUnfairLock(initialState: 0)
        bench.server.holdsReplies = { if case .removeDirectory = $0 { removals.withLock { $0 += 1; return $0 } > 0 } else { false } }
        let id = try bench.start(plan)
        #expect(await SyncBench.eventually { bench.server.heldCount == 64 })
        bench.queue.pause(id)
        bench.server.holdsReplies = nil
        bench.transport.release(bench.server.takeHeld())
        #expect(await SyncBench.eventually { bench.state(id) == .paused })
        #expect(bench.progress(id)?.deletionsDone == 65)
        let folder = try #require(bench.removals.last).dropLast()
        bench.folders(String(folder))
        bench.put("z", Self.old)
        bench.queue.resume(id)
        #expect(try await bench.report(id).deleted == 101)
        #expect(bench.there == [String(folder), "z 3"])
        #expect(bench.removals.count == 101)
    }

    @Test("Leaves here what someone puts again where it sent something to the Trash before a pause, though it is the same")
    func leavesHereWhatIsMadeAgain() async throws {
        let bench = try SyncBench()
        for name in ["a", "b", "c", "d"] {
            try bench.file("f" + name, here: Self.old)
            try FileManager.default.createDirectory(at: bench.url("e" + name), withIntermediateDirectories: false)
        }
        let plan = try await bench.plan(.download)
        let reached = OSAllocatedUnfairLock(initialState: 0)
        let gate = DispatchSemaphore(value: 0)
        bench.beforeTrash.withLock {
            $0 = { _ in
                if reached.withLock({ $0 += 1; return $0 }) == 6 {
                    _ = gate.wait(timeout: .now() + patience)
                }
            }
        }
        let id = try bench.start(plan)
        #expect(await SyncBench.eventually { reached.withLock { $0 } == 6 })
        bench.queue.pause(id)
        gate.signal()
        #expect(await SyncBench.eventually { bench.state(id) == .paused })
        let file = try #require(bench.trashedNames.first { $0.hasPrefix("f") })
        let folder = try #require(bench.trashedNames.first { $0.hasPrefix("e") })
        try bench.file(file, here: Self.old)
        try FileManager.default.createDirectory(at: bench.url(folder), withIntermediateDirectories: false)
        bench.queue.resume(id)
        #expect(try await bench.report(id).deleted == 8)
        #expect(bench.here == [folder, file + " 3"])
        #expect(bench.trashedNames.count == 8)
    }

    @Test("Goes on over another connection after losing one halfway, taking what is gone as deleted")
    func resumesDeleting() async throws {
        let bench = try SyncBench()
        let (plan, removals) = try await Self.many(bench, holdingFrom: 100)
        let id = try bench.start(plan)
        #expect(await SyncBench.eventually { removals.withLock { $0 } == 128 })
        bench.transport.close()
        bench.queue.connectionLost()
        #expect(await SyncBench.eventually { bench.state(id) == .interrupted })
        _ = bench.server.takeHeld()
        bench.server.holdsReplies = nil
        try bench.connectAgain()
        bench.queue.resume(id)
        let report = try await bench.report(id)
        #expect(report.deleted == 201 && report.failureCount == 0)
        #expect(bench.removals.count == 201)
        #expect(bench.there.isEmpty)
    }

    @Test("Stops between two batches, even with a server that does not answer, and says what is left")
    func stopsWhileDeleting() async throws {
        let bench = try SyncBench()
        let (plan, removals) = try await Self.many(bench, holdingFrom: 64)
        let id = try bench.start(plan)
        #expect(await SyncBench.eventually { removals.withLock { $0 } == 128 && bench.progress(id)?.deletionsDone == 64 })
        bench.queue.stop(id)
        let report = try await bench.report(id)
        #expect(report.stopped && report.deleted == 64 && report.unconfirmedDeletions == 64 && report.pendingDeletions == 73)
        #expect(bench.log.last?.contains("64 asked to delete, with no answer") == true)
        #expect(bench.removals.count == 128)
        #expect(!bench.queue.isBusy)
    }

    @Test("Counts what the server had answered when it was cut or stopped halfway, says apart what it did not, and looks at that again", arguments: [false, true])
    func countsAnswers(cutting: Bool) async throws {
        let bench = try SyncBench()
        for index in 0..<10 {
            try bench.file("z\(index)", there: Self.old)
        }
        let plan = try await bench.plan(.upload)
        // Of ten, three are removed and not answered.
        bench.server.holdsReplies = { if case .remove(_, let path) = $0 { [0x31, 0x32, 0x33].contains(path.last!) } else { false } }
        let id = try bench.start(plan)
        #expect(await SyncBench.eventually { bench.server.heldCount == 3 && bench.progress(id)?.deletionsDone == 7 })
        guard cutting else {
            bench.queue.stop(id)
            let report = try await bench.report(id)
            #expect(report.deleted == 7 && report.unconfirmedDeletions == 3 && report.pendingDeletions == 0 && report.failureCount == 0)
            return
        }
        bench.transport.close()
        bench.queue.connectionLost()
        #expect(await SyncBench.eventually { bench.state(id) == .interrupted })
        _ = bench.server.takeHeld()
        bench.server.holdsReplies = nil
        #expect(bench.log.last?.contains("7 deleted; 3 asked to delete, with no answer") == true)
        // One of the three is there after all.
        bench.put("z1", Self.old)
        try bench.connectAgain()
        bench.queue.resume(id)
        let report = try await bench.report(id)
        #expect(report.deleted == 10 && report.unconfirmedDeletions == 0 && report.pendingDeletions == 0)
        #expect(bench.removals.count == 11 && bench.there.isEmpty)
    }

    @Test("Keeps what is not known of a deletion that was cut when it is stopped without going on")
    func remembersWhatIsNotKnown() async throws {
        let bench = try SyncBench()
        let (plan, removals) = try await Self.many(bench, holdingFrom: 60)
        let id = try bench.start(plan)
        #expect(await SyncBench.eventually { removals.withLock { $0 } == 64 && bench.progress(id)?.deletionsDone == 60 })
        bench.transport.close()
        bench.queue.connectionLost()
        #expect(await SyncBench.eventually { bench.state(id) == .interrupted })
        bench.queue.stop(id)
        let report = try await bench.report(id)
        #expect(report.deleted == 60 && report.unconfirmedDeletions == 4 && report.pendingDeletions == 137)
    }

    @Test("Looks for what keeps a folder only for the failures it tells, and for none once told to pause")
    func namesFewFolders() async throws {
        let bench = try SyncBench()
        for index in 0..<50 {
            bench.folders("old\(index)")
        }
        let plan = try await bench.plan(.upload)
        for index in 0..<50 {
            bench.put("old\(index)/later", Self.new)
        }
        func listings() -> Int { bench.server.requests.count { if case .openDirectory = $0 { true } else { false } } }
        let before = listings()
        let report = try await bench.carryOut(plan)
        #expect(report.failureCount == 50 && report.failures.count == 20)
        #expect(report.failures.allSatisfy { $0.reason == .notEmptied(names: ["later"]) })
        #expect(listings() - before == 20)

        // The third folder is not listed: the server does not answer, and it is told to pause.
        let opened = OSAllocatedUnfairLock(initialState: 0)
        bench.server.holdsReplies = { if case .openDirectory = $0 { opened.withLock { $0 += 1; return $0 } == 3 } else { false } }
        let id = try bench.start(plan)
        #expect(await SyncBench.eventually { bench.server.heldCount == 1 })
        bench.queue.pause(id)
        #expect(await SyncBench.eventually { bench.state(id) == .paused })
        #expect(opened.withLock { $0 } == 3)
        bench.server.holdsReplies = nil
        bench.transport.release(bench.server.takeHeld())
    }

    @Test("Asks the source again when what it said of something is old by the time it is to go to the Trash")
    func asksTheSourceAgain() async throws {
        let bench = try SyncBench()
        for name in ["a", "b"] {
            try bench.file(name, here: Self.old)
        }
        let plan = try await bench.plan(.download)
        let server = bench.server
        let sent = OSAllocatedUnfairLock(initialState: 0)
        bench.beforeTrash.withLock {
            $0 = { path in
                guard sent.withLock({ $0 += 1; return $0 }) == 1 else {
                    return
                }
                // While the first one goes, the other appears in the source.
                let other = path.hasSuffix("a") ? "b" : "a"
                server.put(.file(.init(data: [1])), at: "/r/" + other)
                usleep(UInt32(SyncDeletion.sourceIsGoodFor * 1_000_000) + 50_000)
            }
        }
        let report = try await bench.carryOut(plan)
        #expect(report.deleted == 1 && report.failures.map(\.reason) == [.appearedInSource])
        #expect(bench.trashedNames.count == 1)
    }

    @Test("Removes nothing of a batch when told to pause while it looks at it")
    func pausesBeforeRemoving() async throws {
        let bench = try SyncBench()
        try bench.file("z", there: Self.old)
        let plan = try await bench.plan(.upload)
        bench.server.holdsReplies = { if case .linkStat(_, let path) = $0 { path == Array("/r/z".utf8) } else { false } }
        let id = try bench.start(plan)
        #expect(await SyncBench.eventually { bench.server.heldCount == 1 })
        bench.queue.pause(id)
        bench.server.holdsReplies = nil
        bench.transport.release(bench.server.takeHeld())
        #expect(await SyncBench.eventually { bench.state(id) == .paused })
        #expect(bench.removals.isEmpty)
        bench.queue.stop(id)
        let report = try await bench.report(id)
        #expect(report.stopped && report.pendingDeletions == 1 && report.deleted == 0)
    }

    @Test("Sends nothing more to the Trash once told to pause")
    func pausesTheTrash() async throws {
        let bench = try SyncBench()
        for index in 0..<10 {
            try bench.file("z\(index)", here: Self.old)
        }
        let plan = try await bench.plan(.download)
        let reached = OSAllocatedUnfairLock(initialState: 0)
        let gate = DispatchSemaphore(value: 0)
        bench.beforeTrash.withLock {
            $0 = { _ in
                if reached.withLock({ $0 += 1; return $0 }) == 4 {
                    _ = gate.wait(timeout: .now() + patience)
                }
            }
        }
        let id = try bench.start(plan)
        #expect(await SyncBench.eventually { reached.withLock { $0 } == 4 })
        bench.queue.pause(id)
        gate.signal()
        #expect(await SyncBench.eventually { bench.state(id) == .paused })
        #expect(bench.trashedNames.count == 4)
        bench.queue.resume(id)
        #expect(try await bench.report(id).deleted == 10)
        #expect(bench.trashedNames.count == 10)
    }

    @Test("Closes while it deletes, without waiting for a server that does not answer")
    func closesWhileDeleting() async throws {
        let bench = try SyncBench()
        let (plan, removals) = try await Self.many(bench, holdingFrom: 0)
        let id = try bench.start(plan)
        #expect(await SyncBench.eventually { removals.withLock { $0 } == 64 })
        await bench.queue.close()
        #expect(bench.state(id) == .interrupted)
        #expect(bench.removals.count == 64)
    }
}

extension SyncBench {
    /// How far the last item went.
    fileprivate var progressOfLast: TransferQueue.Progress? {
        queue.items.last?.progress
    }
}
