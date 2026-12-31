// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os
import Testing
@testable import Browser
@testable import Core

private func path(_ text: String) -> FilePath {
    FilePath(absolute: Array(text.utf8))!
}

private func bytes(_ text: String) -> [UInt8] {
    Array(text.utf8)
}

private func text(_ path: RelativePath?) -> String {
    path.map { $0.components.map { String(decoding: $0.bytes, as: UTF8.self) }.joined(separator: "/") } ?? "-"
}

@Suite("Comparing two folders", .timeLimit(.minutes(10)), .onOwnThreads)
struct ComparisonWalkTests {
    // A folder of this Mac, removed at the end, and the server with a folder to compare it with, `/r`.
    private final class Setup {
        let folder: URL
        let server = MemorySFTPServer()

        init() throws {
            folder = try Fixtures.folder("compare")
            server.put(.folder, at: "/r")
        }

        deinit {
            _ = try? FileManager.default.subpathsOfDirectory(atPath: folder.path).map { chmod(folder.path + "/" + $0, 0o700) }
            try? FileManager.default.removeItem(at: folder)
        }

        // Makes a file on both sides, or one, with this size and date.
        func file(_ name: String, here: (size: Int, date: Int)? = nil, there: (size: Int, date: UInt32)? = nil) throws {
            if let here {
                let url = folder.appendingPathComponent(name)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(repeating: 1, count: here.size).write(to: url)
                try Fixtures.setModified(url, here.date)
            }
            if let there {
                folders((name as NSString).deletingLastPathComponent)
                server.put(.file(.init(data: Array(repeating: 1, count: there.size), modified: there.date)), at: "/r/" + name)
            }
        }

        // Makes a folder of the server and those above it.
        func folders(_ name: String) {
            var path = "/r"
            for part in name.split(separator: "/") {
                path += "/" + part
                server.put(.folder, at: path)
            }
        }

        func localFolder(_ name: String) throws {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(name), withIntermediateDirectories: true)
        }

        func compare(
            excluding: ExclusionList = .standard, foldsCase: Bool = true, listsSame: Bool = false, limits: ComparisonWalk.Limits = .standard,
            source: any DirectorySource = LocalDirectory(), local: FilePath? = nil, stop: StopFlag = StopFlag(),
            progress: (ComparisonWalk.Progress) -> Void = { _ in }
        ) throws -> FolderComparison {
            let session = try SFTPSession(transport: server.transport())
            defer { session.close() }
            defer {
                #expect(server.closesEverything())
                #expect(server.requestsNotOfAComparison.isEmpty)
            }
            let walk = ComparisonWalk(local: local ?? path(folder.path), remote: path("/r"), excluding: excluding, foldsCase: foldsCase, listsSame: listsSame, limits: limits)
            return try walk.run(session: session, on: source, stop: stop, progress: progress)
        }
    }

    // One line for each difference: what it is and its path on each side.
    private static func lines(_ result: FolderComparison) -> [String] {
        result.differences.map { "\($0.finding) \(text(result.path(of: $0, on: .local))) \(text(result.path(of: $0, on: .remote)))" }
    }

    private static let usual: (size: Int, date: Int) = (1, 1_700_000_000)
    private static let usualThere: (size: Int, date: UInt32) = (1, 1_700_000_000)

    // MARK: The table of what is said

    @Test("Says of each file what the size and the date tell, and only counts those with both the same")
    func comparesFiles() throws {
        let setup = try Setup()
        try setup.file("same", here: (3, 1_000), there: (3, 1_000))
        try setup.file("size", here: (3, 1_000), there: (4, 1_000))
        try setup.file("both", here: (3, 1_000), there: (4, 2_000))
        try setup.file("date", here: (3, 1_000), there: (3, 1_001))
        try setup.file("here", here: (3, 1_000))
        try setup.file("there", there: (3, 1_000))

        let result = try setup.compare()

        #expect(Self.lines(result) == ["size both both", "date date date", "onlyLocal here -", "size size size", "onlyRemote - there"])
        #expect(result.differences.map(\.id) == Array(0..<5))
        #expect(result.sameFiles == 1)
        #expect(result.filesSeen == 6)
        #expect(result.foldersSeen == 1)
        #expect(result.differences.map { $0.meaning(.upload) } == [.changed, .changed, .new, .changed, .extra])
        #expect(result.differences.map { $0.meaning(.download) } == [.changed, .changed, .extra, .changed, .new])
        #expect(result.differences.map { $0.isNewerAtDestination(.upload) } == [true, true, false, false, false])
        #expect(result.differences[0].local == ComparedFile(name: Fixtures.name("both"), kind: .file, size: 3, modified: 1_000))
        #expect(result.differences[0].remote == ComparedFile(name: Fixtures.name("both"), kind: .file, size: 4, modified: 2_000))
    }

    @Test("Lists the files with the same size and date apart, when asked, with their place among the differences")
    func listsTheSame() throws {
        let setup = try Setup()
        for name in ["a", "in/c", "z"] {
            try setup.file(name, here: (3, 1_000), there: (3, 1_000))
        }
        try setup.file("b", here: (3, 1_000), there: (3, 1_001))
        try setup.file("in/d", here: (3, 1_000))

        let plain = try setup.compare()
        #expect(plain.unchecked.isEmpty && plain.sameFiles == 3)
        let result = try setup.compare(listsSame: true)
        #expect(Self.lines(result) == ["date b b", "onlyLocal in/d -"])
        #expect(result.differences.map(\.id) == [0, 1])
        #expect(result.unchecked.map { text(result.path(of: $0, on: .remote)) } == ["a", "in/c", "z"])
        #expect(result.unchecked.map(\.id) == [0, 1, 2])
        #expect(result.unchecked.allSatisfy { $0.finding == .unchecked })
        #expect(result.sameFiles == 3)

        var limits = ComparisonWalk.Limits.standard
        limits.differences = 4
        #expect(throws: ComparisonWalk.Stop.tooManyNames) { _ = try setup.compare(listsSame: true, limits: limits) }
        #expect(try setup.compare(limits: limits).differences.count == 2)
    }

    @Test("Says that it is not known when the server gives no sizes or no dates")
    func comparesWithoutFacts() throws {
        for (hidesSize, finding) in [(true, "unknown"), (false, "unknown")] {
            let setup = try Setup()
            setup.server.reportsSize = !hidesSize
            setup.server.reportsTimes = hidesSize
            try setup.file("a", here: Self.usual, there: Self.usualThere)
            try setup.file("b", here: Self.usual, there: (2, 1_700_000_000))
            let result = try setup.compare()
            #expect(Self.lines(result) == ["\(finding) a a", hidesSize ? "unknown b b" : "size b b"])
            #expect(result.sameFiles == 0)
        }
    }

    @Test("Goes into the folders of either side, and gives each one that is on one side only before what it has inside")
    func entersFolders() throws {
        let setup = try Setup()
        try setup.file("both/same", here: Self.usual, there: Self.usualThere)
        try setup.file("both/in/changed", here: Self.usual, there: (2, 5))
        try setup.file("new/in/a", here: Self.usual)
        try setup.file("new/b", here: Self.usual)
        try setup.localFolder("new/empty")
        try setup.file("old/in/a", there: Self.usualThere)
        setup.folders("old/empty")
        try setup.file("new.txt", here: Self.usual)

        let result = try setup.compare()

        #expect(Self.lines(result) == [
            "size both/in/changed both/in/changed",
            "onlyLocal new -", "onlyLocal new/b -", "onlyLocal new/empty -", "onlyLocal new/in -", "onlyLocal new/in/a -",
            "onlyLocal new.txt -",
            "onlyRemote - old", "onlyRemote - old/empty", "onlyRemote - old/in", "onlyRemote - old/in/a",
        ])
        // The root, `both`, `both/in` and the three of each side.
        #expect(result.foldersSeen == 9)
        #expect(result.filesSeen == 6)
        #expect(result.sameFiles == 1)
        for difference in result.differences {
            let isFolder = (difference.local ?? difference.remote)?.kind == .directory
            #expect((difference.folder != nil) == isFolder)
            if let folder = difference.folder {
                #expect(result.folders[folder] == ComparedFolder(parent: difference.parent, local: difference.local?.name, remote: difference.remote?.name))
            }
        }
        #expect(result.folders.first == ComparedFolder(parent: nil, local: nil, remote: nil))
        // `both` and `both/in` are kept for the change they have inside.
        #expect(result.folders.count == 9)
    }

    @Test("Compares neither links, nor pipes, nor a file with a folder, and enters none of them")
    func leavesOtherKinds() throws {
        let setup = try Setup()
        try setup.file("inside/a", here: Self.usual)
        symlink("inside", setup.folder.appendingPathComponent("link").path)
        setup.folders("link")
        try setup.file("link/x", there: Self.usualThere)
        symlink("inside", setup.folder.appendingPathComponent("here").path)
        setup.server.put(.link(bytes("/r")), at: "/r/there")
        mkfifo(setup.folder.appendingPathComponent("pipe").path, 0o600)
        setup.server.put(.fifo, at: "/r/pipes")
        try setup.file("kind", here: Self.usual)
        try setup.file("kind/x", there: Self.usualThere)
        try setup.file("mixed/x", here: Self.usual)
        try setup.file("mixed", there: Self.usualThere)

        let result = try setup.compare()

        #expect(Self.lines(result) == [
            "link here -", "onlyLocal inside -", "onlyLocal inside/a -", "otherKind kind kind", "link link link", "otherKind mixed mixed",
            "special pipe -", "special - pipes", "link - there",
        ])
        #expect(result.differences.filter { $0.finding == .link }.allSatisfy { $0.meaning(.upload) == .notCompared })
    }

    @Test("Asks what a name listed without its kind is, and takes it for special when the server does not say")
    func asksUnknownKinds() throws {
        let setup = try Setup()
        try setup.file("a", here: Self.usual, there: Self.usualThere)
        try setup.file("d/b", here: Self.usual, there: Self.usualThere)
        try setup.file("lost", here: Self.usual, there: Self.usualThere)
        setup.server.put(.link(bytes("/r/a")), at: "/r/l")
        setup.server.answers = { request, path in
            switch request {
            case .readDirectory where path == bytes("/r"):
                .names(Listed.itself + ["a", "d", "lost", "l"].map { (bytes($0), FileAttributes()) })
            case .linkStat where path == bytes("/r/lost"): .status(3)
            default: nil
            }
        }
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let answers = setup.server.answers
        setup.server.answers = { request, path in
            if case .readDirectory = request, path == bytes("/r"), reads.withLock({ $0 += 1; return $0 }) > 1 {
                return .status(1)
            }
            return answers?(request, path)
        }

        let result = try setup.compare()

        #expect(Self.lines(result) == ["link - l", "special lost lost"])
        #expect(result.sameFiles == 2)
    }

    @Test("Does not enter a folder of the listing that is a link, on one side or both")
    func entersNoLinkOfTheServer() throws {
        let setup = try Setup()
        setup.server.listsLinkTargets = true
        setup.server.put(.folder, at: "/elsewhere")
        setup.server.put(.file(.init(data: [1])), at: "/elsewhere/secret")
        setup.server.put(.link(bytes("/elsewhere")), at: "/r/both")
        setup.server.put(.link(bytes("/elsewhere")), at: "/r/there")
        try setup.file("both/a", here: Self.usual)

        let result = try setup.compare()

        #expect(Self.lines(result) == ["link both both", "link - there"])
        #expect(result.differences.allSatisfy { $0.remote?.kind == .link })
    }

    @Test("Does not enter a folder of this Mac in whose place a link has been put since it was listed")
    func entersNoLinkOfThisMac() throws {
        let setup = try Setup()
        let source = MemorySource()
        source.listsLinksAsDirectories = true
        source.addFile("/elsewhere/secret")
        source.addDirectory("/l")
        source.addLink("/l/only", to: "/elsewhere")
        source.addLink("/l/both", to: "/elsewhere")
        try setup.file("both/a", there: Self.usualThere)

        let result = try setup.compare(source: source, local: path("/l"))

        #expect(Self.lines(result) == ["link both both", "link only -"])
        #expect(result.differences.allSatisfy { $0.local?.kind == .link })
    }

    // MARK: Names

    @Test("Pairs names whatever their Unicode form, and compares none that this Mac would take for another")
    func pairsNames() throws {
        let setup = try Setup()
        let source = MemorySource()
        source.addDirectory("/l")
        for name in ["cancio\u{301}n", "Readme", "a.txt", "d\u{E9}/x"] {
            source.addFile("/l/" + name)
        }
        for name in ["canci\u{F3}n", "README", "A.txt", "a.txt", "de\u{301}/x"] {
            try setup.file(name, there: (0, 5))
        }

        let result = try setup.compare(source: source, local: path("/l"))

        #expect(Self.lines(result) == [
            "clashes - A.txt", "otherCase Readme README", "unknown a.txt a.txt", "unknown cancio\u{301}n canci\u{F3}n",
            "unknown d\u{E9}/x de\u{301}/x",
        ])
        #expect(try setup.compare(foldsCase: false, source: source, local: path("/l")).differences.map(\.finding) == [
            .onlyRemote, .onlyRemote, .onlyLocal, .unknown, .unknown, .unknown,
        ])
    }

    @Test("Leaves out what the list says and what is always left out, without entering it or saying that it is only on one side")
    func excludes() throws {
        let setup = try Setup()
        try setup.file(".git/config", here: Self.usual)
        try setup.file(".git/config", there: Self.usualThere)
        try setup.file("x.log", there: Self.usualThere)
        try setup.file("sub/y.log", here: Self.usual)
        try setup.file("sub/keep", here: Self.usual, there: Self.usualThere)
        try setup.file(".DS_Store", here: Self.usual)
        try setup.file("._a", there: Self.usualThere)
        let temporary = String(decoding: PartialName.remote(for: Fixtures.name("a"), marker: 7).bytes, as: UTF8.self)
        try setup.file(temporary, here: Self.usual, there: (2, 5))
        // A partial file of a download is left out by its mark, here and with the same name there.
        try setup.file("ours.part", here: Self.usual, there: Self.usualThere)
        try setup.file("theirs.part", here: Self.usual)
        let mark = ResumeRecord(size: 10, modified: 5, safe: 0).bytes
        setxattr(setup.folder.appendingPathComponent("ours.part").path, ResumeRecord.attributeName, mark, mark.count, 0, 0)

        let result = try setup.compare(excluding: ExclusionList(typed: ".git *.LOG"))

        #expect(Self.lines(result) == ["onlyLocal theirs.part -"])
        #expect(result.excluded == 7)
        #expect(result.sameFiles == 1)
        #expect(!setup.server.requests.contains { if case .openDirectory(_, bytes("/r/.git")) = $0 { true } else { false } })
        #expect(try setup.compare(excluding: ExclusionList(typed: "")).differences.count == 3)
    }

    // MARK: What was not read whole

    // A failure a test provokes in the folder `/r/bad` of the server.
    enum Fault: CaseIterable, Sendable {
        case look, open, firstRead, secondRead, afterTheEnd, hidden, emptyPart, repeatedName, unsafeName, repeatedItself
    }

    // Makes `bad`, with things only here, only there and changed, listed 2 at a time so that parts of it come before the failure.
    private static func bad(_ setup: Setup, _ fault: Fault) throws {
        for name in ["bad/a", "bad/b", "bad/c", "bad/in/x"] {
            try setup.file(name, here: usual, there: (2, 5))
        }
        try setup.file("bad/here", here: usual)
        try setup.file("bad/there", there: usualThere)
        try setup.file("good", here: usual, there: (2, 5))
        let server = setup.server
        server.listBatch = 2
        let reads = OSAllocatedUnfairLock(initialState: 0)
        server.listsItself = { _ in fault != .hidden }
        server.answers = { request, path in
            switch request {
            case .linkStat where fault == .look && path == bytes("/r/bad"): return .status(3)
            case .linkStat where fault == .hidden && path == bytes("/r/bad/."): return .status(3)
            case .openDirectory where fault == .open && path == bytes("/r/bad"): return .status(3)
            case .readDirectory where path == bytes("/r/bad"):
                // The fifth says the end, and the sixth went with it.
                switch (fault, reads.withLock { $0 += 1; return $0 }) {
                case (.firstRead, 1), (.secondRead, 2), (.afterTheEnd, 6): return .status(4)
                case (.emptyPart, 3): return .names([])
                case (.repeatedName, 3): return .names([(bytes("a"), Listed.file())])
                case (.unsafeName, 3): return .names([(bytes("../x"), Listed.file())])
                case (.repeatedItself, 3): return .names([Listed.itself[0]])
                default: return nil
                }
            default: return nil
            }
        }
    }

    @Test("Says nothing of what is inside a folder of the server that was not read whole, on both sides or only there", arguments: Fault.allCases)
    func saysNothingOfAFolderNotRead(fault: Fault) throws {
        for isHereToo in [true, false] {
            let setup = try Setup()
            try Self.bad(setup, fault)
            if !isHereToo {
                try FileManager.default.removeItem(at: setup.folder.appendingPathComponent("bad"))
            }

            let result = try setup.compare()

            #expect(result.differences.count == 2, "\(fault): \(Self.lines(result))")
            #expect(text(result.path(of: result.differences[0], on: .remote)) == "bad")
            #expect((result.differences[0].local != nil) == isHereToo)
            guard case .unread(.remote, let why) = result.differences[0].finding else {
                Issue.record("\(fault) gives \(result.differences[0].finding)")
                continue
            }
            let expected: FolderDifference.Unread = switch fault {
            case .look, .open: .failed(.browse(.accessDenied))
            case .firstRead, .secondRead, .afterTheEnd: .failed(.browse(.refused(message: "")))
            case .hidden, .emptyPart: .hidden
            case .repeatedName: .repeatedName
            case .unsafeName, .repeatedItself: .failed(.browse(.invalidName))
            }
            #expect(why == expected)
            #expect(result.differences[0].folder == nil)
            #expect(result.differences[0].meaning(.upload) == .notCompared && result.differences[0].meaning(.download) == .notCompared)
            #expect(Self.lines(result)[1] == "size good good")
        }
    }

    @Test("Gives no result when the root of the server was not read whole", arguments: Fault.allCases)
    func needsTheRootOfTheServer(fault: Fault) throws {
        guard fault != .look else {
            return
        }
        let setup = try Setup()
        try Self.bad(setup, fault)
        let session = try SFTPSession(transport: setup.server.transport())
        defer { session.close() }
        let walk = ComparisonWalk(local: path(setup.folder.path + "/bad"), remote: path("/r/bad"), excluding: .standard, foldsCase: true)
        let thrown = #expect(throws: ComparisonWalk.Stop.self) { try walk.run(session: session, on: LocalDirectory(), stop: StopFlag()) }
        guard case .unreadableRoot(.remote, _) = thrown else {
            Issue.record("\(fault) gives \(String(describing: thrown))")
            return
        }
        #expect(setup.server.closesEverything())
    }

    @Test("Gives no result when a root is a file, is not there, or is a folder this Mac cannot read")
    func needsBothRoots() throws {
        let setup = try Setup()
        try setup.file("a", here: Self.usual, there: Self.usualThere)
        #expect(throws: ComparisonWalk.Stop.unreadableRoot(.local, .failed(.browse(.notFound)))) {
            try setup.compare(local: path(setup.folder.path + "/none"))
        }
        #expect(throws: ComparisonWalk.Stop.unreadableRoot(.local, .failed(.browse(.notADirectory)))) {
            try setup.compare(local: path(setup.folder.path + "/a"))
        }
        setup.server.remove(at: "/r")
        #expect(throws: ComparisonWalk.Stop.unreadableRoot(.remote, .failed(.browse(.notFound)))) { try setup.compare() }
        setup.server.put(.file(.init(data: [])), at: "/r")
        #expect(throws: ComparisonWalk.Stop.unreadableRoot(.remote, .failed(.browse(.notADirectory)))) { try setup.compare() }
    }

    @Test("Says nothing of what is inside a folder of this Mac that cannot be read, on both sides or only here")
    func saysNothingOfAFolderOfThisMacNotRead() throws {
        guard getuid() != 0 else {
            return
        }
        let setup = try Setup()
        for name in ["both", "only"] {
            try setup.file(name + "/a", here: Self.usual)
            chmod(setup.folder.appendingPathComponent(name).path, 0o300)
        }
        try setup.file("both/a", there: (2, 5))
        try setup.file("both/b", there: (2, 5))
        let result = try setup.compare()
        #expect(result.differences.map(\.finding) == Array(repeating: .unread(.local, .failed(.browse(.accessDenied))), count: 2))
        #expect(result.differences.allSatisfy { $0.folder == nil })
        #expect(result.differences[1].remote == nil)
    }

    @Test("Says nothing of a folder of this Mac that stops being read halfway or gives a name twice")
    func saysNothingOfAFolderOfThisMacReadHalfway() throws {
        let setup = try Setup()
        let source = MemorySource()
        for name in ["halfway", "twice"] {
            source.addFile("/l/\(name)/a")
            try setup.file("\(name)/a", there: (0, 5))
            try setup.file("\(name)/b", there: (0, 5))
        }
        source.failsReading = [path("/l/halfway")]
        source.ghosts = [path("/l/twice/a")]
        let result = try setup.compare(source: source, local: path("/l"))
        #expect(result.differences.map(\.finding) == [.unread(.local, .failed(.browse(.accessDenied))), .unread(.local, .repeatedName)])
    }

    @Test("Takes a name of this Mac whose data cannot be read for not compared, never for one that is not there")
    func keepsNamesOfThisMacWithoutData() throws {
        guard getuid() != 0 else {
            return
        }
        let setup = try Setup()
        try setup.file("d/a", here: Self.usual, there: Self.usualThere)
        try setup.file("d/b", here: Self.usual)
        chmod(setup.folder.appendingPathComponent("d").path, 0o400)
        #expect(Self.lines(try setup.compare()) == ["special d/a d/a", "special d/b -"])
    }

    @Test("Takes an honest server that lists no `.` for what it is")
    func takesAServerWithoutItself() throws {
        let setup = try Setup()
        setup.server.listsItself = { _ in false }
        try setup.file("d/a", here: Self.usual, there: Self.usualThere)
        setup.folders("empty")
        #expect(Self.lines(try setup.compare()) == ["onlyRemote - empty"])
    }

    // MARK: Limits

    @Test("Goes 64 levels down a tree without an end, and says where it stopped", arguments: [true, false])
    func stopsAtTheDeepest(isHereToo: Bool) throws {
        let setup = try Setup()
        setup.server.answers = { request, path in
            switch request {
            case .openDirectory: return .opens
            case .linkStat, .stat: return .attributes(Listed.folder)
            case .readDirectory: return nil
            default: return nil
            }
        }
        let read = OSAllocatedUnfairLock<Set<[UInt8]>>(initialState: [])
        let answers = setup.server.answers
        setup.server.answers = { request, path in
            if case .readDirectory = request, read.withLock({ $0.insert(path).inserted }) {
                return .names(Listed.itself + [(bytes("d"), Listed.folder)])
            }
            if case .readDirectory = request {
                return .status(1)
            }
            return answers?(request, path)
        }
        let source = MemorySource()
        source.endless = isHereToo
        if !isHereToo {
            source.addDirectory("/l")
        }

        let result = try setup.compare(source: source, local: path(isHereToo ? "/" : "/l"))

        let deepest = result.differences.filter { if case .unread = $0.finding { true } else { false } }
        #expect(deepest.map(\.finding) == [.unread(.remote, .tooDeep)])
        #expect(result.path(of: deepest[0], on: .remote)?.components.count == 65)
        #expect(result.foldersSeen == 65)
        #expect(result.differences.count == (isHereToo ? 65 * 10 + 1 : 65))
    }

    @Test("Goes 64 levels down on this Mac too")
    func stopsAtTheDeepestOfThisMac() throws {
        let setup = try Setup()
        let source = MemorySource()
        source.endless = true
        let result = try setup.compare(source: source, local: path("/"))
        #expect(result.differences.count { $0.finding == .unread(.local, .tooDeep) } == 1)
        #expect(result.foldersSeen == 65)
    }

    @Test("Does not read a folder whose path is longer than any system takes")
    func boundsPaths() throws {
        let setup = try Setup()
        setup.folders("aaaa/bbbb")
        var limits = ComparisonWalk.Limits()
        limits.pathBytes = "/r/aaaa".count
        let result = try setup.compare(limits: limits)
        #expect(Self.lines(result) == ["onlyRemote - aaaa", "unread(Browser.NewName.Side.remote, Browser.FolderDifference.Unread.tooDeep) - aaaa/bbbb"])
    }

    // What the server says of a name of this Mac that it did not list, whose path is as long as the limit or one byte longer.
    @Test("Does not believe that a name with a long path is not on the server until it says so plainly", arguments: [false, true])
    func asksAboutLongPaths(isLong: Bool) throws {
        let setup = try Setup()
        try setup.file("deep/both", here: Self.usual, there: Self.usualThere)
        try setup.file("deep/new", here: Self.usual)
        try setup.file("deep/there", there: Self.usualThere)
        var limits = ComparisonWalk.Limits()
        limits.surePathBytes = "/r/deep/new".utf8.count - (isLong ? 1 : 0)
        let asked = bytes("/r/deep/new")
        func times() -> Int { setup.server.requests.count { $0 == .linkStat(id: MemorySFTPServer.id(of: $0), path: asked) } }
        // It is not there: the folder is compared as any other.
        let plain = try setup.compare(limits: limits)
        #expect(Self.lines(plain) == ["onlyLocal deep/new -", "onlyRemote - deep/there"])
        #expect(times() == (isLong ? 1 : 0))
        for answer in [MemorySFTPServer.Answer.status(3), .status(5), .attributes(Listed.file())] {
            setup.server.answers = { request, path in
                if case .linkStat = request, path == asked { answer } else { nil }
            }
            let result = try setup.compare(limits: limits)
            #expect(isLong ? result.differences.map(\.finding) == [.unread(.remote, .hidden)] : Self.lines(result) == Self.lines(plain))
            #expect(result.foldersSeen == (isLong ? 1 : 2))
        }
    }

    @Test("Does not take for missing what OpenSSH leaves out of a list because its path is too long")
    func seesWhatOpenSSHCannotName() throws {
        let here = try Fixtures.folder("long-here")
        let there = try Fixtures.folder("long-there")
        defer { [here, there].forEach(Fixtures.removeTree) }
        // The folder of the server is as deep as its path can be, less than a name.
        var folder = try LocalFolder(opening: bytes(there.path))
        let name = String(repeating: "n", count: 250)
        // Just past what OpenSSH takes on a Mac, 1024 bytes: asking only from some more on would not see it.
        while folder.path.count + 1 + name.utf8.count <= 1_030 {
            folder = try folder.folder(named: Fixtures.name(String(repeating: "e", count: 40)), creating: true)
        }
        for name in [name, "short"] {
            close(LocalFolder.withName(Fixtures.name(name)) { openat(folder.descriptor, $0, O_CREAT | O_WRONLY, 0o600) })
            try Data().write(to: here.appendingPathComponent(name))
        }
        defer { _ = LocalFolder.withName(Fixtures.name(name)) { unlinkat(folder.descriptor, $0, 0) } }
        let bench = try SFTPServerBench()
        defer { bench.session.close() }
        #expect(throws: ComparisonWalk.Stop.unreadableRoot(.remote, .hidden)) {
            try ComparisonWalk(local: path(here.path), remote: FilePath(absolute: folder.path)!, excluding: .standard, foldsCase: true)
                .run(session: bench.session, on: LocalDirectory(), stop: StopFlag())
        }
    }

    @Test("Leaves a folder with more names than the limit, or that never ends, without saying what it has, and goes on")
    func boundsAFolder() throws {
        let setup = try Setup()
        try setup.file("big/a", here: Self.usual)
        try setup.file("good", here: Self.usual, there: (2, 5))
        setup.folders("big")
        let count = OSAllocatedUnfairLock(initialState: 0)
        setup.server.answers = { request, path in
            guard case .readDirectory = request, path == bytes("/r/big") else { return nil }
            return .names([(bytes("f\(count.withLock { $0 += 1; return $0 })"), Listed.file())])
        }
        var limits = ComparisonWalk.Limits()
        limits.namesInFolder = 100
        let result = try setup.compare(limits: limits)
        #expect(result.differences.map(\.finding) == [.unread(.remote, .tooLarge), .size])
        #expect(count.withLock { $0 } < 110)
    }

    @Test("Bounds the names of a folder of this Mac too, and takes as many as the limit on either side")
    func boundsAFolderOfThisMac() throws {
        let setup = try Setup()
        for index in 0..<5 {
            try setup.file("d/\(index)", here: Self.usual, there: Self.usualThere)
        }
        var limits = ComparisonWalk.Limits()
        limits.namesInFolder = 5
        #expect(try setup.compare(limits: limits).differences.isEmpty)
        try setup.file("d/5", here: Self.usual)
        #expect(try setup.compare(limits: limits).differences.map(\.finding) == [.unread(.local, .tooLarge)])
    }

    @Test("Stops when both sides have more names than the limit, or their names more bytes")
    func boundsAllNames() throws {
        let setup = try Setup()
        for index in 0..<5 {
            try setup.file("d/\(index)", here: Self.usual, there: Self.usualThere)
        }
        // `d` and five names on each side, of a byte each.
        var limits = ComparisonWalk.Limits()
        limits.names = 12
        limits.nameBytes = 12
        #expect(try setup.compare(limits: limits).differences.isEmpty)
        limits.names = 11
        #expect(throws: ComparisonWalk.Stop.tooManyNames) { try setup.compare(limits: limits) }
        limits.names = 12
        limits.nameBytes = 11
        #expect(throws: ComparisonWalk.Stop.tooManyNames) { try setup.compare(limits: limits) }
    }

    @Test("Stops when there are more differences than the limit, or they take more bytes")
    func boundsDifferences() throws {
        let setup = try Setup()
        for index in 0..<5 {
            try setup.file("\(index)", there: Self.usualThere)
        }
        var limits = ComparisonWalk.Limits()
        limits.differences = 5
        limits.keptBytes = 5 * 257
        #expect(try setup.compare(limits: limits).differences.count == 5)
        limits.differences = 4
        #expect(throws: ComparisonWalk.Stop.tooManyDifferences) { try setup.compare(limits: limits) }
        limits.differences = 5
        limits.keptBytes -= 1
        #expect(throws: ComparisonWalk.Stop.tooManyDifferences) { try setup.compare(limits: limits) }
    }

    @Test("Stops when the folders not read yet take more bytes than the limit, and counts none that has been read")
    func boundsWaitingFolders() throws {
        let setup = try Setup()
        for folder in 0..<5 {
            try setup.localFolder("\(folder)")
            try setup.localFolder("\(folder)/x")
            setup.folders("\(folder)/x")
        }
        var limits = ComparisonWalk.Limits()
        limits.keptBytes = 5 * 258
        #expect(try setup.compare(limits: limits).differences.isEmpty)
        limits.keptBytes -= 1
        #expect(throws: ComparisonWalk.Stop.tooManyNames) { try setup.compare(limits: limits) }
    }

    // MARK: Stopping

    @Test("Ends at once when it is stopped with a server that does not answer, at any step", arguments: [0, 1, 2, 3])
    func stopsWithASilentServer(step: Int) throws {
        let setup = try Setup()
        setup.server.announcedHandles = 100
        setup.folders("d")
        setup.server.holdsReplies = { request in
            switch request {
            case .extended: step == 0
            case .stat: step == 1
            case .openDirectory: step == 2
            case .readDirectory: step == 3
            default: false
            }
        }
        let transport = setup.server.transport()
        let session = try SFTPSession(transport: transport)
        defer { session.close() }
        let stop = StopFlag()
        let stopped = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)
        let server = setup.server
        Thread.detachNewThread {
            let deadline = Date().addingTimeInterval(patience)
            while server.heldCount == 0, Date() < deadline {
                usleep(1_000)
            }
            stopped.withLock { $0 = .now }
            stop.stop()
        }
        let walk = ComparisonWalk(local: path(setup.folder.path), remote: path("/r"), excluding: .standard, foldsCase: true)
        #expect(throws: ComparisonWalk.Stop.canceled) { try walk.run(session: session, on: LocalDirectory(), stop: stop) }
        let took = try ContinuousClock.now - #require(stopped.withLock { $0 })
        #expect(took < .seconds(1))
        setup.server.holdsReplies = nil
        transport.release(setup.server.takeHeld())
        #expect(setup.server.closesEverything())
    }

    @Test("Ends when it is stopped while it reads this Mac")
    func stopsOnThisMac() throws {
        let setup = try Setup()
        let source = MemorySource()
        source.endless = true
        let stop = StopFlag()
        var last = ComparisonWalk.Progress()
        #expect(throws: ComparisonWalk.Stop.canceled) {
            try setup.compare(source: source, local: path("/"), stop: stop) { progress in
                last = progress
                if progress.folders == 10 {
                    stop.stop()
                }
            }
        }
        #expect(last.folders == 10)
        #expect(last.files == 100)
        #expect(source.openListings == 0)
    }

    @Test("Ends when it is stopped between two empty folders of this Mac, and halfway through a large one")
    func stopsBetweenFoldersAndParts() throws {
        let setup = try Setup()
        let source = MemorySource()
        for index in 0..<20 {
            source.addDirectory("/l/\(index)")
        }
        let stop = StopFlag()
        var folders = 0
        #expect(throws: ComparisonWalk.Stop.canceled) {
            try setup.compare(source: source, local: path("/l"), stop: stop) { progress in
                folders = progress.folders
                if folders == 5 {
                    stop.stop()
                }
            }
        }
        #expect(folders == 5)

        let large = MemorySource()
        for index in 0..<1_000 {
            large.addFile("/l/\(index)")
        }
        large.batchSize = 1
        large.batchDelay = 0.005
        let second = StopFlag()
        Thread.detachNewThread {
            usleep(100_000)
            second.stop()
        }
        #expect(throws: ComparisonWalk.Stop.canceled) { try setup.compare(source: large, local: path("/l"), stop: second) }
        #expect(large.rowsHanded < 900)
    }

    @Test("Gives no result when the connection is cut, at any step")
    func givesNothingWithoutAConnection() throws {
        let setup = try Setup()
        try setup.file("d/a", there: Self.usualThere)
        try setup.file("d/e/a", there: Self.usualThere)
        let whole = try setup.compare()
        #expect(whole.differences.count == 4)
        let steps = setup.server.requests.count
        for step in 0..<steps {
            let server = setup.server
            let count = OSAllocatedUnfairLock(initialState: 0)
            let holder = OSAllocatedUnfairLock<ScriptedTransport?>(initialState: nil)
            server.answers = { request, _ in
                if count.withLock({ $0 += 1; return $0 }) == step + 1 {
                    holder.withLock { $0 }?.close()
                }
                return nil
            }
            let transport = server.transport()
            holder.withLock { $0 = transport }
            let session = try SFTPSession(transport: transport)
            let walk = ComparisonWalk(local: path(setup.folder.path), remote: path("/r"), excluding: .standard, foldsCase: true)
            do {
                // Only what goes after the last list, the CLOSE of a folder already read, can be cut with a result.
                let result = try walk.run(session: session, on: LocalDirectory(), stop: StopFlag())
                #expect(result == whole)
            } catch {
                #expect(error as? ComparisonWalk.Stop == .connectionLost)
            }
            session.close()
        }
    }

    @Test("Tells how far it goes after each folder")
    func tellsProgress() throws {
        let setup = try Setup()
        try setup.file("a/x", here: Self.usual, there: Self.usualThere)
        try setup.file("b/x", here: Self.usual)
        var told: [ComparisonWalk.Progress] = []
        _ = try setup.compare { told.append($0) }
        #expect(told.contains { $0.folders == 1 && $0.foldersPending == 2 })
        #expect(told.last == ComparisonWalk.Progress(files: 2, folders: 3, foldersPending: 0))
    }

    // MARK: A real server

    // A tree of folders and files of this Mac, by path, with its size and date; a path that ends in `/` is an empty folder.
    private static func build(_ root: URL, _ files: [(String, Int, Int)]) throws {
        for (name, size, date) in files {
            let url = root.appendingPathComponent(name)
            if name.hasSuffix("/") {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                continue
            }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 1, count: size).write(to: url)
            try Fixtures.setModified(url, date)
        }
    }

    @Test("Compares two trees through the sftp-server of this Mac, row by row, sending nothing that writes")
    func comparesWithOpenSSH() throws {
        guard getuid() != 0 else {
            return
        }
        let folder = try Fixtures.folder("compare-real")
        let here = folder.appendingPathComponent("here")
        let there = folder.appendingPathComponent("there")
        defer {
            for name in ["there/closed", "there/onlyclosed", "there/shut"] {
                chmod(folder.appendingPathComponent(name).path, 0o700)
            }
            try? FileManager.default.removeItem(at: folder)
        }
        try Self.build(here, [
            ("same", 3, 1_000), ("size", 3, 1_000), ("date", 3, 1_000), ("css/deep/a.css", 5, 1_000), ("css/same", 1, 1), ("new/a", 1, 1),
            ("new/empty/", 0, 0), ("kind", 1, 1), ("closed/a", 1, 1), ("closed/b", 1, 1), ("shut/a", 1, 1), (".git/HEAD", 1, 1), ("empty/", 0, 0),
        ])
        try Self.build(there, [
            ("same", 3, 1_000), ("size", 4, 1_000), ("date", 3, 2_000), ("css/deep/a.css", 5, 2_000), ("css/same", 1, 1), ("old/b/c", 1, 1),
            ("kind/x", 1, 1), ("closed/a", 1, 1), ("closed/c", 1, 1), ("onlyclosed/a", 1, 1), ("shut/a", 1, 1), ("empty/", 0, 0),
        ])
        symlink("css", there.appendingPathComponent("link").path)
        chmod(there.appendingPathComponent("closed").path, 0o444)
        chmod(there.appendingPathComponent("onlyclosed").path, 0o444)
        chmod(there.appendingPathComponent("shut").path, 0o000)
        let bench = try SFTPServerBench()
        defer { bench.session.close() }

        let result = try ComparisonWalk(local: path(here.path), remote: path(there.path), excluding: .standard, foldsCase: true)
            .run(session: bench.session, on: LocalDirectory(), stop: StopFlag())

        #expect(result.differences.map { "\(text(result.path(of: $0, on: .local))) \(text(result.path(of: $0, on: .remote)))" } == [
            "closed closed", "css/deep/a.css css/deep/a.css", "date date", "kind kind", "- link", "new -", "new/a -", "new/empty -",
            "- old", "- old/b", "- old/b/c", "- onlyclosed", "shut shut", "size size",
        ])
        #expect(result.differences.map(\.finding) == [
            .unread(.remote, .hidden), .date, .date, .otherKind, .link, .onlyLocal, .onlyLocal, .onlyLocal,
            .onlyRemote, .onlyRemote, .onlyRemote, .unread(.remote, .hidden), .unread(.remote, .failed(.browse(.accessDenied))), .size,
        ])
        #expect(result.sameFiles == 2)
        #expect(result.excluded == 1)
        // INIT, CLOSE, LSTAT, OPENDIR, READDIR, STAT and the extension that asks for the limits.
        #expect(Set(bench.recorder.sent.compactMap(\.first)).isSubset(of: [1, 4, 7, 11, 12, 17, 200]))
        #expect(bench.recorder.sent.filter { $0.first == 200 } == [Request.limits(id: 1).encoded()])
        #expect(bench.recorder.sent.count { $0.first == 17 } == 1)
        #expect(bench.recorder.sent.count { $0.first == 11 } == bench.recorder.sent.count { $0.first == 4 } + 1)
    }

    @Test("Finds no difference between a tree and its copy, whichever way the queue copied it", arguments: [true, false])
    @MainActor
    func findsNothingAfterACopy(uploads: Bool) async throws {
        let folder = try Fixtures.folder("compare-copy")
        defer { try? FileManager.default.removeItem(at: folder) }
        let here = folder.appendingPathComponent("here")
        let there = folder.appendingPathComponent("there")
        try Self.build(uploads ? here : there, [
            ("a", 3, 1_000), ("d/b", 0, 2_000), ("d/e/canci\u{F3}n", 70_000, 1_700_000_000), ("d/empty/", 0, 0), ("\u{F1}/c", 1, 5),
        ])
        try FileManager.default.createDirectory(at: uploads ? there : here, withIntermediateDirectories: true)
        let bench = try SFTPServerBench()
        defer { bench.session.close() }
        let queue = TransferQueue(local: PaneModel(worker: Worker(name: "local")), remote: PaneModel(worker: Worker(name: "remote")), log: { _ in })
        queue.connected(bench.session, server: .named("h"), hostKey: .usual)
        let rows = Fixtures.names(in: uploads ? here : there).map {
            FileItem(name: Fixtures.name($0), attributes: FileAttributes(permissions: $0 == "a" ? 0o100644 : 0o040755))
        }
        _ = uploads ? queue.upload(rows, from: path(here.path), to: path(there.path)) : queue.download(rows, from: path(there.path), to: path(here.path))
        let deadline = Date().addingTimeInterval(patience)
        while queue.hasCopyUnderway, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let session = bench.session
        let walk = ComparisonWalk(local: path(here.path), remote: path(there.path), excluding: .standard, foldsCase: true)
        let worker = Worker(name: "compare")
        defer { worker.shutDown() }

        let result = try await worker.run { try walk.run(session: session, on: LocalDirectory(), stop: StopFlag()) }

        #expect(result.differences.isEmpty, "\(Self.lines(result))")
        #expect(result.sameFiles == 4)
        #expect(result.foldersSeen == 5)
        await queue.close()
    }
}
