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

@Suite("Listing many folders of the server at once", .timeLimit(.minutes(10)), .onOwnThreads)
struct RemoteListingsTests {
    // What was told of each folder: the names of its parts, and how it ended.
    private struct Told {
        var names: [Int: [String]] = [:]
        var ends: [Int: RemoteListings.Event] = [:]
    }

    private static func readAll(_ listings: RemoteListings) throws -> Told {
        var told = Told()
        while let event = try listings.next() {
            switch event {
            case .part(let tag, let entries):
                #expect(told.ends[tag] == nil)
                told.names[tag, default: []] += entries.map { String(decoding: $0.name.bytes, as: UTF8.self) }
            case .ended(let tag), .notFolder(let tag, _), .failed(let tag, _):
                #expect(told.ends[tag] == nil)
                told.ends[tag] = event
            }
        }
        return told
    }

    // Lists `/d` of a server.
    private static func list(_ server: MemorySFTPServer, isRoot: Bool = false, _ folder: String = "/d") throws -> Told {
        let session = try SFTPSession(transport: server.transport())
        defer { session.close() }
        let listings = RemoteListings(session: session, openFolders: 4, giveUp: { false })
        listings.add(path(folder), tag: 1, isRoot: isRoot)
        let told = try readAll(listings)
        listings.close()
        #expect(server.closesEverything())
        #expect(closesOnce(server))
        return told
    }

    // Tells whether every folder opened was closed once, after its last READDIR.
    private static func closesOnce(_ server: MemorySFTPServer) -> Bool {
        var closed: Set<[UInt8]> = []
        for request in server.requests {
            switch request {
            case .close(_, let handle):
                guard closed.insert(handle).inserted else {
                    return false
                }
            case .readDirectory(_, let handle) where closed.contains(handle):
                return false
            default:
                break
            }
        }
        return true
    }

    private static func server(files: Int = 3) -> MemorySFTPServer {
        let server = MemorySFTPServer()
        server.put(.folder, at: "/d")
        for index in 0..<files {
            server.put(.file(.init(data: [1])), at: "/d/f\(index)")
        }
        return server
    }

    @Test("Lists many folders, a few open at once, with every name of each")
    func listsManyFolders() throws {
        let server = MemorySFTPServer()
        server.listBatch = 7
        for folder in 0..<50 {
            server.put(.folder, at: "/d\(folder)")
            for file in 0..<folder {
                server.put(.file(.init(data: [])), at: "/d\(folder)/f\(file)")
            }
        }
        let session = try SFTPSession(transport: server.transport())
        defer { session.close() }
        let listings = RemoteListings(session: session, openFolders: 5, giveUp: { false })
        for folder in 0..<50 {
            listings.add(path("/d\(folder)"), tag: folder)
        }
        #expect(!listings.hasRoom)

        let told = try Self.readAll(listings)

        for folder in 0..<50 {
            #expect(told.ends[folder] == .ended(tag: folder))
            #expect(Set(told.names[folder] ?? []) == Set((0..<folder).map { "f\($0)" }))
            #expect(told.names[folder]?.count ?? 0 == folder)
        }
        #expect(server.mostOpenHandles == 5)
        #expect(listings.hasRoom)
        #expect(server.closesEverything())
        #expect(Self.closesOnce(server))
        #expect(server.requestsNotOfAComparison.isEmpty)
    }

    @Test("Asks what a folder is together with opening it: LSTAT, or STAT for the root, which may be a link")
    func asksTheKind() throws {
        let server = Self.server()
        server.put(.link(bytes("/d")), at: "/l")

        #expect(try Self.list(server, "/l").ends[1] == .notFolder(tag: 1, .link))
        guard case .linkStat? = server.requests.first, case .openDirectory? = server.requests.dropFirst().first else {
            Issue.record("LSTAT and OPENDIR do not go first: \(server.requests.prefix(2))")
            return
        }
        #expect(try Self.list(server, isRoot: true, "/l").ends[1] == .ended(tag: 1))
        #expect(server.requests.count { if case .stat = $0 { true } else { false } } == 1)
    }

    @Test("Says that a folder of the listing that is a link, a file or a pipe is not one, even when its LSTAT comes last")
    func refusesWhatIsNotAFolder() throws {
        for (attributes, kind) in [(Listed.link, FileItem.Kind.link), (Listed.file(), .file), (FileAttributes(permissions: 0o010644), .other), (FileAttributes(), .unknown)] {
            let server = Self.server()
            server.answers = { request, path in
                if case .linkStat = request, path == bytes("/d") { .attributes(attributes) } else { nil }
            }
            #expect(try Self.list(server).ends[1] == .notFolder(tag: 1, kind))
        }
        let late = Self.server()
        late.put(.link(bytes("/d")), at: "/l")
        late.holdsReplies = { if case .linkStat = $0 { true } else { false } }
        let transport = late.transport()
        let session = try SFTPSession(transport: transport)
        defer { session.close() }
        let listings = RemoteListings(session: session, openFolders: 1, giveUp: { false })
        listings.add(path("/l"), tag: 1)
        guard case .part? = try listings.next() else {
            Issue.record("The names do not come before the LSTAT")
            return
        }
        // Everything but the LSTAT is answered: nothing says yet that the list is whole.
        Thread.detachNewThread {
            usleep(200_000)
            transport.release(late.takeHeld())
        }
        #expect(try Self.readAll(listings).ends[1] == .notFolder(tag: 1, .link))
    }

    @Test("Says why a folder that the server refuses to look at, open or read was not read", arguments: [0, 1, 2, 3])
    func tellsRefusals(step: Int) throws {
        let server = Self.server(files: 30)
        server.listBatch = 10
        let reads = OSAllocatedUnfairLock(initialState: 0)
        server.answers = { request, _ in
            switch request {
            case .linkStat where step == 0: return .status(3)
            case .openDirectory where step == 1: return .status(3)
            case .readDirectory:
                let read = reads.withLock { $0 += 1; return $0 }
                return read == step - 1 ? .status(3) : nil
            default: return nil
            }
        }
        #expect(try Self.list(server).ends[1] == .failed(tag: 1, .failed(.browse(.accessDenied))))
    }

    @Test("Does not take a list for whole when a READDIR sent with the one that said the end was answered with another error")
    func refusesAnErrorAfterTheEnd() throws {
        let server = Self.server()
        server.listBatch = 3
        let reads = OSAllocatedUnfairLock(initialState: 0)
        server.answers = { request, _ in
            guard case .readDirectory = request else { return nil }
            return reads.withLock { $0 += 1; return $0 } == 4 ? .status(4) : nil
        }
        // The first two give every name, the third says the end, and the fourth went with it.
        #expect(try Self.list(server).ends[1] == .failed(tag: 1, .failed(.browse(.refused(message: "")))))
    }

    @Test("Keeps the first 200 bytes at most of a message of the server, whole characters only", arguments: [
        "a", "\u{E9}", "x\u{E9}", "\u{20AC}", "\u{1F41A}", "x\u{1F41A}", "xy\u{1F41A}", "xyz\u{1F41A}",
    ])
    func cutsMessages(_ start: String) throws {
        let last = String(start.last!)
        let long = start + String(repeating: last, count: 50_000)
        let server = Self.server()
        server.answers = { request, _ in if case .readDirectory = request { .refusal(4, Array(long.utf8)) } else { nil } }
        guard case .failed(_, .failed(.browse(.refused(let message))))? = try Self.list(server).ends[1] else {
            Issue.record("It was not refused")
            return
        }
        #expect(message.utf8.count <= 200 && long.hasPrefix(message) && message.utf8.count > 200 - last.utf8.count)
        #expect(SFTPError.refusal(.failure, Array(long.utf8.prefix(200))) == .status(code: .failure, message: Array(long.utf8.prefix(200))))
        // Bytes that are no text are cut all the same.
        guard case .status(_, let bytes) = SFTPError.refusal(.failure, Array(repeating: 0x80, count: 1_000)) else {
            return
        }
        #expect((197...200).contains(bytes.count))
    }

    @Test("Takes the names that come after the end for names of the folder")
    func takesNamesAfterTheEnd() throws {
        let server = Self.server()
        let reads = OSAllocatedUnfairLock(initialState: 0)
        server.answers = { request, _ in
            guard case .readDirectory = request else { return nil }
            switch reads.withLock({ $0 += 1; return $0 }) {
            case 1: return .names(Listed.itself)
            case 2: return .names([(bytes("early"), Listed.file())])
            case 3: return .status(1)
            case 4: return .names([(bytes("late"), Listed.file())])
            default: return .status(1)
            }
        }
        let told = try Self.list(server)
        #expect(told.names[1] == ["early", "late"])
        #expect(told.ends[1] == .ended(tag: 1))
    }

    @Test("Does not take a list without its own `.` for whole unless the folder shows it can be looked inside", arguments: [
        (nil, true), (3, false), (2, false),
    ] as [(UInt32?, Bool)])
    func asksItself(refusal: UInt32?, isWhole: Bool) throws {
        let server = Self.server()
        server.listsItself = { _ in false }
        server.answers = { request, path in
            guard case .linkStat = request, path == bytes("/d/.") else { return nil }
            return refusal.map { .status($0) }
        }
        #expect(try Self.list(server).ends[1] == (isWhole ? .ended(tag: 1) : .failed(tag: 1, .hidden)))
        #expect(server.requests.contains { if case .linkStat(_, bytes("/d/.")) = $0 { true } else { false } })
    }

    @Test("Does not take a list without its own `.` for whole when that `.` is said to be something else")
    func refusesAnotherItself() throws {
        let server = Self.server()
        server.listsItself = { _ in false }
        server.answers = { request, path in
            guard case .linkStat = request, path == bytes("/d/.") else { return nil }
            return .attributes(Listed.file())
        }
        #expect(try Self.list(server).ends[1] == .failed(tag: 1, .hidden))
    }

    @Test("Asks nothing more of a folder that lists its own `.`, and asks the root of the server for `/.`")
    func asksItselfOnlyWithout() throws {
        let usual = Self.server()
        #expect(try Self.list(usual).ends[1] == .ended(tag: 1))
        #expect(usual.requests.count { if case .linkStat = $0 { true } else { false } } == 1)
        let root = Self.server()
        root.listsItself = { _ in false }
        #expect(try Self.list(root, isRoot: true, "/").ends[1] == .ended(tag: 1))
        #expect(root.requests.contains { if case .linkStat(_, bytes("/.")) = $0 { true } else { false } })
    }

    @Test("Does not take a part without names for the end")
    func refusesAnEmptyPart() throws {
        let server = Self.server()
        let reads = OSAllocatedUnfairLock(initialState: 0)
        server.answers = { request, _ in
            guard case .readDirectory = request else { return nil }
            return reads.withLock { $0 += 1; return $0 } == 2 ? .names([]) : nil
        }
        #expect(try Self.list(server).ends[1] == .failed(tag: 1, .hidden))
    }

    @Test("Refuses a name that is not safe, or a second `.`", arguments: ["a/b", "", ".", ".."])
    func refusesNames(text: String) throws {
        let server = Self.server()
        server.extraNames = [bytes(text)]
        #expect(try Self.list(server).ends[1] == .failed(tag: 1, .failed(.browse(.invalidName))))
    }

    @Test("Keeps 256 KB of listings on their way at most, counting 8 KB for the first two of a folder and 16 KB for the next")
    func boundsWhatIsUnderway() throws {
        let server = MemorySFTPServer()
        server.listBatch = 1
        for folder in 0..<40 {
            server.put(.folder, at: "/d\(folder)")
            for file in 0..<12 {
                server.put(.file(.init(data: [])), at: "/d\(folder)/f\(file)")
            }
        }
        server.holdsReplies = { if case .readDirectory = $0 { true } else { false } }
        let transport = server.transport()
        let session = try SFTPSession(transport: transport)
        defer { session.close() }
        let done = OSAllocatedUnfairLock(initialState: false)
        Thread.detachNewThread {
            let listings = RemoteListings(session: session, openFolders: 32, giveUp: { false })
            for folder in 0..<40 {
                listings.add(path("/d\(folder)"), tag: folder)
            }
            while (try? listings.next()) != nil {}
            done.withLock { $0 = true }
        }
        let deadline = Date().addingTimeInterval(patience)
        while server.heldCount < 32, Date() < deadline {
            usleep(1_000)
        }
        var answered = 0
        var most = 0
        while !done.withLock({ $0 }), Date() < deadline {
            // What is held no longer grows once everything that may be on its way is.
            var before = -1
            while server.heldCount != before {
                before = server.heldCount
                usleep(20_000)
            }
            var reads: [[UInt8]: Int] = [:]
            var underway: [Int] = []
            for case .readDirectory(_, let handle) in server.requests {
                underway.append((reads[handle] ?? 0) < 2 ? 8_192 : 16_384)
                reads[handle, default: 0] += 1
            }
            most = max(most, underway.dropFirst(answered).reduce(0, +))
            let held = server.takeHeld()
            answered += held.count
            transport.release(held)
        }
        #expect(done.withLock { $0 })
        #expect(most == 256 * 1_024)
        #expect(server.mostOpenHandles == 32)
    }

    @Test("Keeps two READDIR of a folder on their way")
    func readsTwoAtOnce() throws {
        let server = Self.server()
        server.holdsReplies = { if case .readDirectory = $0 { true } else { false } }
        let session = try SFTPSession(transport: server.transport())
        defer { session.close() }
        let stop = StopFlag()
        let listings = RemoteListings(session: session, openFolders: 1, giveUp: { stop.isStopped })
        listings.add(path("/d"), tag: 1)
        Thread.detachNewThread {
            let deadline = Date().addingTimeInterval(patience)
            while server.heldCount < 2, Date() < deadline {
                usleep(1_000)
            }
            usleep(100_000)
            stop.stop()
        }
        #expect(throws: SFTPError.gaveUp) { try listings.next() }
        #expect(server.heldCount == 2)
        listings.close()
        #expect(server.closesEverything())
    }

    @Test("Reads a small folder with two READDIR, and a larger one two by two", arguments: [(3, 2), (7, 2), (8, 4), (30, 6)])
    func readsTwoByTwo(files: Int, reads: Int) throws {
        let server = Self.server(files: files)
        server.listBatch = 9
        #expect(try Self.list(server).names[1]?.count == files)
        #expect(server.requests.count { if case .readDirectory = $0 { true } else { false } } == reads)
    }

    @Test("Leaves a folder halfway: nothing more is told of it, and it is closed once")
    func leavesAFolder() throws {
        let server = Self.server(files: 50)
        server.put(.folder, at: "/e")
        server.listBatch = 2
        let session = try SFTPSession(transport: server.transport())
        defer { session.close() }
        let listings = RemoteListings(session: session, openFolders: 2, giveUp: { false })
        listings.add(path("/d"), tag: 1)
        listings.add(path("/e"), tag: 2)
        while let event = try listings.next() {
            if case .part(1, _) = event {
                listings.leave(1)
                break
            }
        }
        let rest = try Self.readAll(listings)
        #expect(rest.names[1] == nil && rest.ends[1] == nil)
        #expect(server.closesEverything())
        #expect(Self.closesOnce(server))
        #expect(server.requests.count { if case .readDirectory = $0 { true } else { false } } < 20)
    }

    @Test("Gives no names of a folder left while an answer about it was on its way")
    func leavesAFolderWithAnAnswerDue() throws {
        let server = Self.server(files: 10)
        server.listBatch = 4
        let reads = OSAllocatedUnfairLock(initialState: 0)
        server.holdsReplies = { request in
            guard case .readDirectory = request else { return false }
            return reads.withLock { $0 += 1; return $0 } == 2
        }
        let transport = server.transport()
        let session = try SFTPSession(transport: transport)
        defer { session.close() }
        let listings = RemoteListings(session: session, openFolders: 2, giveUp: { false })
        listings.add(path("/d"), tag: 1)
        guard case .part(1, _) = try listings.next() else {
            Issue.record("The first names did not come")
            return
        }
        #expect(comingBack { while server.heldCount == 0 { usleep(1_000) }; return true } == true)
        listings.leave(1)
        transport.release(server.takeHeld())
        let rest = try Self.readAll(listings)
        #expect(rest.names.isEmpty && rest.ends.isEmpty)
        #expect(server.closesEverything())
    }

    @Test("Closes what is open, and what the server opens afterwards, when it is given up")
    func closesWhatItOpened() throws {
        for held in [false, true] {
            let server = MemorySFTPServer()
            for folder in 0..<4 {
                server.put(.folder, at: "/d\(folder)")
            }
            server.holdsReplies = { request in
                switch request {
                case .openDirectory: held
                case .readDirectory: true
                default: false
                }
            }
            let transport = server.transport()
            let session = try SFTPSession(transport: transport)
            defer { session.close() }
            let stop = StopFlag()
            let listings = RemoteListings(session: session, openFolders: 4, giveUp: { stop.isStopped })
            for folder in 0..<4 {
                listings.add(path("/d\(folder)"), tag: folder)
            }
            Thread.detachNewThread {
                let deadline = Date().addingTimeInterval(patience)
                while server.heldCount < (held ? 4 : 8), Date() < deadline {
                    usleep(1_000)
                }
                stop.stop()
            }
            #expect(throws: SFTPError.gaveUp) { try listings.next() }
            listings.close()
            listings.close()
            transport.release(server.takeHeld())
            #expect(server.closesEverything())
            #expect(Self.closesOnce(server))
        }
    }

    @Test("Stops with a server that never stops answering")
    func stopsAnEndlessFolder() throws {
        let server = Self.server()
        let count = OSAllocatedUnfairLock(initialState: 0)
        server.answers = { request, _ in
            guard case .readDirectory = request else { return nil }
            return .names([(bytes("f\(count.withLock { $0 += 1; return $0 })"), Listed.file())])
        }
        let session = try SFTPSession(transport: server.transport())
        defer { session.close() }
        let listings = RemoteListings(session: session, openFolders: 1, giveUp: { count.withLock { $0 } > 100 })
        listings.add(path("/d"), tag: 1)
        #expect(throws: SFTPError.gaveUp) { while try listings.next() != nil {} }
        listings.close()
        #expect(server.closesEverything())
    }

    @Test("Passes on that the connection was lost")
    func passesOnALostConnection() throws {
        let server = Self.server()
        server.holdsReplies = { if case .readDirectory = $0 { true } else { false } }
        let session = try SFTPSession(transport: server.transport())
        let listings = RemoteListings(session: session, openFolders: 1, giveUp: { false })
        listings.add(path("/d"), tag: 1)
        Thread.detachNewThread {
            usleep(100_000)
            session.close()
        }
        #expect(throws: SFTPError.connectionClosed) { while try listings.next() != nil {} }
        listings.close()
    }

    @Test("Asks what many paths are, 64 at a time, and says nothing of those the server refuses")
    func asksManyKinds() throws {
        let server = Self.server(files: 200)
        server.holdsReplies = { _ in true }
        let transport = server.transport()
        let held = OSAllocatedUnfairLock(initialState: 0)
        let ended = OSAllocatedUnfairLock(initialState: false)
        // The VERSION is not held: it answers no request.
        let session = try SFTPSession(transport: transport)
        defer { session.close() }
        Thread.detachNewThread {
            while !ended.withLock({ $0 }) {
                var before = -1
                while server.heldCount != before {
                    before = server.heldCount
                    usleep(10_000)
                }
                let count = before
                held.withLock { $0 = max($0, count) }
                transport.release(server.takeHeld())
            }
        }
        let listings = RemoteListings(session: session, openFolders: 1, giveUp: { false })
        let found = try listings.look(count: 201) { path("/d/f\($0)") }
        ended.withLock { $0 = true }
        #expect(found.count { if case .found(let attributes) = $0 { attributes.size == 1 } else { false } } == 200)
        guard case .absent = found[200] else {
            Issue.record("It said \(found[200])")
            return
        }
        #expect(held.withLock { $0 } == 64)
        let stopped = RemoteListings(session: session, openFolders: 1, giveUp: { true })
        #expect(throws: SFTPError.gaveUp) { try stopped.look(count: 1) { _ in path("/d") } }
    }

    @Test("Does not take a folder of OpenSSH that can be read and not entered for an empty one")
    func seesWhatOpenSSHHides() throws {
        guard getuid() != 0 else {
            return
        }
        let folder = try Fixtures.folder("hidden")
        let closed = folder.appendingPathComponent("closed")
        try FileManager.default.createDirectory(at: closed, withIntermediateDirectories: false)
        defer {
            chmod(closed.path, 0o700)
            try? FileManager.default.removeItem(at: folder)
        }
        for name in ["a", "b", "c"] {
            try Data([1]).write(to: closed.appendingPathComponent(name))
        }
        chmod(closed.path, 0o444)
        let bench = try SFTPServerBench()
        defer { bench.session.close() }
        // What the panes read: the end, without a name and without an error.
        var names = 0
        try bench.session.listDirectory(Array(closed.path.utf8)) { names += $0.count }
        #expect(names == 0)

        let listings = RemoteListings(session: bench.session, openFolders: 4, giveUp: { false })
        listings.add(path(closed.path), tag: 1)
        listings.add(path(folder.path), tag: 2)
        let told = try Self.readAll(listings)

        #expect(told.ends[1] == .failed(tag: 1, .hidden))
        #expect(told.ends[2] == .ended(tag: 2))
        #expect(told.names[2] == ["closed"])
    }
}
