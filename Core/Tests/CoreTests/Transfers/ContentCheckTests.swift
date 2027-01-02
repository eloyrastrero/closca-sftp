// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os
import Testing
@testable import Core

@Suite("Comparing the contents of files", .timeLimit(.minutes(10)), .onOwnThreads)
struct ContentCheckTests {
    private static let date: UInt32 = 1_700_000_000

    // A folder of this Mac, removed at the end, and the server with a folder `/r`.
    private final class Setup {
        let url: URL
        let server = MemorySFTPServer()
        var files: [ContentCheck.File] = []

        init() throws {
            url = try Fixtures.folder("contents")
            server.put(.folder, at: "/r")
        }

        deinit {
            try? FileManager.default.removeItem(at: url)
        }

        func path(_ name: String) -> URL {
            url.appendingPathComponent(name)
        }

        func write(_ data: [UInt8], here name: String) throws {
            try Data(data).write(to: path(name))
            try Fixtures.setModified(path(name), Int(ContentCheckTests.date))
        }

        // Makes a file on each side and adds it to those to check, with this size as the listings say it.
        func add(_ name: String = "a", here: [UInt8], there: [UInt8], size: Int? = nil) throws {
            try write(here, here: name)
            server.put(.file(.init(data: there, modified: ContentCheckTests.date + 5)), at: "/r/" + name)
            try expect(name, size: size ?? here.count, there: size ?? there.count)
        }

        func expect(_ name: String, size: Int, there: Int? = nil) throws {
            files.append(ContentCheck.File(
                tag: files.count, remote: Array("/r/\(name)".utf8), folder: try LocalFolder(opening: Array(url.path.utf8)),
                name: Fixtures.name(name), size: (UInt64(size), UInt64(there ?? size)),
                modified: (ContentCheckTests.date, ContentCheckTests.date + 5)
            ))
        }

        // Checks every file and returns the verdicts by tag; each has to come once, with all of its bytes done with.
        func check(limits: SFTPLimits = .standard, transport: ScriptedTransport? = nil) throws -> [ContentCheck.Verdict?] {
            let session = try SFTPSession(transport: transport ?? server.transport())
            defer { session.close() }
            var left = files[...]
            var verdicts = [ContentCheck.Verdict?](repeating: nil, count: files.count)
            var done: UInt64 = 0
            try ContentCheck(session: session, limits: limits, giveUp: { false }).run(next: { left.popFirst() }, tell: { tag, verdict in
                #expect(verdicts[tag] == nil)
                verdicts[tag] = verdict
            }, progress: { done += $0 })
            #expect(done == files.reduce(0) { $0 + $1.size.remote })
            #expect(server.closesEverything())
            #expect(server.requestsNotOfReading.isEmpty)
            return verdicts
        }
    }

    private static func reads(_ server: MemorySFTPServer) -> [Range<UInt64>] {
        server.requests.compactMap { if case .read(_, _, let offset, let length) = $0 { offset..<offset + UInt64(length) } else { nil } }
    }

    @Test("Says that files with the same bytes are identical, whatever their size, reading each byte once and one past the end")
    func findsIdentical() throws {
        let setup = try Setup()
        for size in [0, 1, 65_535, 65_536, 65_537, 300_000] {
            let data = Fixtures.randomBytes(size)
            try setup.add("f\(size)", here: data, there: data)
        }
        #expect(try setup.check() == Array(repeating: .identical, count: 6))
        #expect(Self.reads(setup.server).filter { $0.count > 1 }.reduce(0) { $0 + $1.count } == 65_535 + 65_536 + 65_537 - 1 + 300_000)
        for size in [0, 1, 65_535, 65_536, 65_537, 300_000] as [UInt64] {
            #expect(Self.reads(setup.server).contains(size..<size + 1))
        }
    }

    @Test("Says that files are different for one byte, wherever it is", arguments: [0, 1, 65_535, 65_536, 150_000, 299_999])
    func findsOneByte(position: Int) throws {
        let setup = try Setup()
        let data = Fixtures.randomBytes(300_000)
        var other = data
        other[position] ^= 1
        try setup.add(here: data, there: other)
        #expect(try setup.check() == [.different])
    }

    // A text of this many lines, each with its number and as many bytes more as it takes to be long.
    private static func text(lines: Int, width: Int = 30, ending: (Int) -> String) -> [UInt8] {
        (0..<lines).flatMap { Array("\($0) \(String(repeating: "x", count: width))\(ending($0))".utf8) }
    }

    private static let plain: @Sendable (Int) -> String = { _ in "\n" }
    private static let windows: @Sendable (Int) -> String = { _ in "\r\n" }

    @Test("Says that two files are the same text when only their line endings differ, and never that they are identical")
    func findsTheSameText() throws {
        let setup = try Setup()
        let few: [(@Sendable (Int) -> String, @Sendable (Int) -> String)] = [(Self.plain, Self.windows), (Self.windows, Self.plain), (Self.plain, { $0 % 3 == 0 ? "\r\n" : "\n" }), ({ $0 % 2 == 0 ? "\r\n" : "\n" }, Self.windows)]
        for (index, endings) in few.enumerated() {
            try setup.add("short\(index)", here: Self.text(lines: 3, ending: endings.0), there: Self.text(lines: 3, ending: endings.1))
            try setup.add("long\(index)", here: Self.text(lines: 9_000, ending: endings.0), there: Self.text(lines: 9_000, ending: endings.1))
        }
        // A CR at the end of each piece that is read, and its LF at the start of the next one.
        let line = [UInt8](repeating: 0x61, count: 65_535)
        try setup.add("cut", here: line + [0x0A] + line + [0x0A], there: line + [0x0D, 0x0A] + line + [0x0D, 0x0A])
        try setup.add("cut here", here: line + [0x0D, 0x0A] + line + [0x0D, 0x0A], there: line + [0x0A] + line + [0x0A])
        // With no ending in the last line.
        try setup.add("open", here: Array("a\nb".utf8), there: Array("a\r\nb".utf8))
        #expect(try setup.check() == Array(repeating: .sameText, count: 11))
        // Each byte once, and one past the end.
        #expect(Self.reads(setup.server).reduce(0) { $0 + $1.count } == setup.files.reduce(0) { $0 + Int($1.size.remote) + 1 })
    }

    @Test("Says that two texts are different when anything else does too, wherever it is")
    func findsAnotherText() throws {
        let setup = try Setup()
        let there = Self.text(lines: 9_000, ending: Self.windows)
        for position in [0, 65_535, 65_536, there.count / 2, there.count - 3] {
            var other = there
            other[position] = other[position] == 0x41 ? 0x42 : 0x41
            try setup.add("byte\(position)", here: Self.text(lines: 9_000, ending: Self.plain), there: other)
        }
        for (name, here, there) in [
            ("one line less there", "a\n\n\n", "a\r\n\r\n"), ("one line more there", "a\n\n", "a\n\n\n\n"), ("a CR by itself", "a\nb\n", "a\rb\r\n"),
            ("a CR at the end", "a\n", "a\n\r"), ("a CR at the end here", "a\n\r", "a\r\n"), ("one line more here", "a\nb\n\n", "a\r\nb\r\n"),
        ] {
            try setup.add(name, here: Array(here.utf8), there: Array(there.utf8))
        }
        #expect(try setup.check() == Array(repeating: .different, count: 11))
    }

    @Test("Asks nothing of the server when the file of this Mac says that it cannot be the same text")
    func asksNothing() throws {
        let setup = try Setup()
        // A byte 0 is of no text, though all else matches.
        try setup.add("binary", here: [0x61, 0, 0x0A], there: [0x61, 0, 0x0D, 0x0A])
        try setup.add("binary late", here: Self.text(lines: 9_000, ending: Self.plain) + [0, 0x0A], there: Self.text(lines: 9_000, ending: Self.windows) + [0, 0x0A])
        // Nor is one with a byte few texts have, as one sent as a text and broken: its LF became CR LF.
        try setup.add("broken", here: [0x8B, 0x03, 0x0A, 0xFF, 0x91], there: [0x8B, 0x03, 0x0D, 0x0A, 0xFF, 0x91])
        try setup.add("lone CR", here: Array("a\rb\n".utf8), there: Array("a\rb\r\n".utf8))
        try setup.add("too large", here: Array("a\nb\n".utf8), there: Array("a\r\nb\r\nc".utf8))
        try setup.add("too small", here: Array("a\nb\n".utf8), there: Array("a\nb".utf8))
        try setup.add("too small for its CR LF", here: Array("a\r\nb\r\n".utf8), there: Array("a\nb".utf8))
        #expect(try setup.check() == Array(repeating: .different, count: 7))
        #expect(setup.server.requests.isEmpty)
    }

    @Test("Tells by their sizes whether two files can be the same text")
    func tellsByTheSize() {
        let most = ContentCheck.largestText
        for (one, other, can) in [(1, 2, true), (10, 20, true), (10, 21, false), (0, 1, false), (most - 1, most, true), (most, most + 1, false)] as [(UInt64, UInt64, Bool)] {
            #expect(ContentCheck.canBeSameText(one, other) == can && ContentCheck.canBeSameText(other, one) == can, "\(one) \(other)")
        }
    }

    @Test("Puts in order the pieces of a text that come backwards, and waits for no more than it can keep")
    func ordersPieces() throws {
        for isSame in [true, false] {
            let setup = try Setup()
            var there = Self.text(lines: 60_000, ending: Self.windows)
            if !isSame {
                there[there.count - 3] ^= 1
            }
            try setup.add(here: Self.text(lines: 60_000, ending: Self.plain), there: there)
            let server = setup.server
            let transport = server.transport()
            server.holdsReads = { _ in true }
            let isDone = OSAllocatedUnfairLock(initialState: false)
            let most = OSAllocatedUnfairLock(initialState: 0)
            Thread.detachNewThread {
                while !isDone.withLock({ $0 }) {
                    usleep(3_000)
                    let held = server.takeHeld()
                    most.withLock { $0 = max($0, held.reduce(0) { $0 + $1.count }) }
                    transport.release(held.reversed())
                }
            }
            defer { isDone.withLock { $0 = true } }
            #expect(try setup.check(transport: transport) == [isSame ? .sameText : .different])
            #expect(most.withLock { $0 } <= ContentCheck.textSpan + 1_024 && most.withLock { $0 } > 65_536)
        }
    }

    @Test("Completes the short answers of a text, and fails with a server that stalls in one")
    func readsATextInBits() throws {
        let here = Self.text(lines: 9_000, ending: Self.plain)
        let there = Self.text(lines: 9_000, ending: Self.windows)
        let short = try Setup()
        short.server.shortReads = true
        try short.add(here: here, there: there)
        #expect(try short.check() == [.sameText])

        let empty = try Setup()
        empty.server.emptyReads = true
        try empty.add(here: here, there: there)
        #expect(try empty.check() == [.failed(.serverStalls)])
    }

    @Test("Never says that it is the same text of a file that ends before its size, or goes on past it")
    func looksAtTheEndOfAText() throws {
        let here = Self.text(lines: 3, ending: Self.plain)
        let there = Self.text(lines: 3, ending: Self.windows)
        let cut = try Setup()
        cut.server.endOfFileAt = 0
        try cut.add(here: here, there: there)
        #expect(try cut.check() == [.different])

        // What is missing is the last line, which has nothing but its ending.
        let short = try Setup()
        short.server.claimedSize = UInt64(there.count)
        try short.write(here, here: "a")
        short.server.put(.file(.init(data: Array(there.dropLast()), modified: Self.date + 5)), at: "/r/a")
        try short.expect("a", size: here.count, there: there.count)
        #expect(try short.check() == [.different])

        let long = try Setup()
        long.server.claimedSize = UInt64(there.count)
        try long.write(here, here: "a")
        long.server.put(.file(.init(data: there + [0x61], modified: Self.date + 5)), at: "/r/a")
        try long.expect("a", size: here.count, there: there.count)
        #expect(try long.check() == [.different])
    }

    @Test("Says that a file of this Mac changed when it is written while it is read, though it is given back its size and its date")
    func noticesADateGivenBack() throws {
        let setup = try Setup()
        let data = Fixtures.randomBytes(1_000)
        try setup.add(here: data, there: data)
        let path = setup.path("a").path
        var before = stat()
        #expect(stat(path, &before) == 0)
        let times = [before.st_atimespec, before.st_mtimespec]
        let isDone = OSAllocatedUnfairLock(initialState: false)
        // Once its bytes were compared: what is asked last is whether the file ends there.
        setup.server.holdsReplies = { request in
            if case .read(_, _, 1_000, _) = request, !isDone.withLock({ $0 }) {
                let descriptor = open(path, O_WRONLY)
                _ = [data[0] ^ 1].withUnsafeBytes { pwrite(descriptor, $0.baseAddress, 1, 0) }
                _ = futimens(descriptor, times)
                close(descriptor)
                isDone.withLock { $0 = true }
            }
            return false
        }
        #expect(try setup.check() == [.changed])
        var after = stat()
        #expect(stat(path, &after) == 0 && isDone.withLock { $0 })
        #expect(after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec && after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec)
    }

    @Test("Says that a text of this Mac changed when it is written while it is read, and tells what it was only when it did not")
    func noticesAChangedText() throws {
        for changes in [true, false] {
            let setup = try Setup()
            try setup.add(here: Self.text(lines: 3, ending: Self.plain), there: Self.text(lines: 3, ending: Self.windows))
            let url = setup.path("a")
            setup.server.holdsReads = { _ in
                if changes {
                    try? Data(Self.text(lines: 3, ending: Self.plain)).write(to: url)
                }
                return false
            }
            let session = try SFTPSession(transport: setup.server.transport())
            defer { session.close() }
            var left = setup.files[...]
            var verdicts: [ContentCheck.Verdict] = []
            var seen: [Int: LocalVersion] = [:]
            let version = try LocalFolder(opening: Array(setup.url.path.utf8)).version(named: Fixtures.name("a"))
            try ContentCheck(session: session, limits: .standard, giveUp: { false }).run(
                next: { left.popFirst() }, seen: { seen[$0] = $1 }, tell: { verdicts.append($1) }, progress: { _ in }
            )
            #expect(verdicts == [changes ? .changed : .sameText])
            #expect(seen == (changes ? [:] : [0: version]))
        }
    }

    @Test("Stops reading a file once a byte differs")
    func stopsReading() throws {
        let setup = try Setup()
        let data = Fixtures.randomBytes(20 << 20)
        try setup.add(here: data, there: [0] + data.dropFirst())
        #expect(try setup.check() == [.different])
        #expect(Self.reads(setup.server).reduce(0) { $0 + $1.count } <= 2 * CopyRunner.maxSpan)
    }

    @Test("Completes the answers that come short")
    func completesShortAnswers() throws {
        let setup = try Setup()
        setup.server.shortReads = true
        let data = Fixtures.randomBytes(200_000)
        var other = data
        other[199_999] ^= 1
        try setup.add("same", here: data, there: data)
        try setup.add("other", here: data, there: other)
        #expect(try setup.check() == [.identical, .different])
    }

    @Test("Never says identical of a file that ends before its size, or goes on past it")
    func looksAtTheEnd() throws {
        let data = Fixtures.randomBytes(100_000)
        let short = try Setup()
        short.server.claimedSize = 100_000
        try short.add(here: data, there: Array(data.dropLast()), size: 100_000)
        #expect(try short.check() == [.different])

        let cut = try Setup()
        cut.server.endOfFileAt = 65_536
        try cut.add(here: data, there: data)
        #expect(try cut.check() == [.different])

        for size in [0, 100_000] {
            let long = try Setup()
            long.server.claimedSize = UInt64(size)
            try long.add(here: Array(data.prefix(size)), there: data + [1], size: size)
            #expect(try long.check() == [.different])
        }
    }

    @Test("Fails with a server that answers with no bytes, or with a few again and again")
    func failsWhenItStalls() throws {
        for size in [0, 100_000] {
            let empty = try Setup()
            empty.server.emptyReads = true
            let data = Fixtures.randomBytes(size)
            try empty.add(here: data, there: data)
            #expect(try empty.check() == [.failed(.serverStalls)])
            #expect(empty.server.requests.count < 12)
        }
        let slow = try Setup()
        slow.server.readSize = { _, _ in 1 }
        let data = Fixtures.randomBytes(100_000)
        try slow.add(here: data, there: data)
        #expect(try slow.check() == [.failed(.serverStalls)])
        #expect(slow.server.requests.count < 200)
    }

    @Test("Ends with an error when the server gives more bytes than were asked for")
    func refusesTooManyBytes() throws {
        let setup = try Setup()
        try setup.add(here: [1, 2, 3], there: [1, 2, 3])
        let server = setup.server
        let transport = ScriptedTransport { packet in
            server.answer(packet).map { reply in
                guard reply.first == 103 else {
                    return reply
                }
                var writer = ByteWriter()
                writer.writeString([1, 2, 3, 4])
                return Array(reply.prefix(5)) + writer.bytes
            }
        }
        #expect(throws: SFTPError.unexpectedResponse) {
            _ = try setup.check(transport: transport)
        }
    }

    @Test("Reads nothing of a file of this Mac that is not what the listing said", arguments: ["size", "date", "link", "pipe", "folder", "gone"])
    func looksAtThisMac(what: String) throws {
        let setup = try Setup()
        try setup.add(here: [1, 2], there: [1, 2])
        let url = setup.path("a")
        switch what {
        case "size": try setup.write([1, 2, 3], here: "a")
        case "date": try Fixtures.setModified(url, Int(Self.date) + 1)
        case "link":
            try setup.write([1, 2], here: "b")
            try FileManager.default.removeItem(at: url)
            symlink("b", url.path)
        default:
            try FileManager.default.removeItem(at: url)
            if what == "pipe" {
                mkfifo(url.path, 0o600)
            } else if what == "folder" {
                // With the size and the date expected, so that only its kind tells it.
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
                try Fixtures.setModified(url, Int(Self.date))
                var info = stat()
                lstat(url.path, &info)
                setup.files = []
                try setup.expect("a", size: Int(info.st_size))
            }
        }
        #expect(try setup.check() == [.changed])
        #expect(setup.server.requests.isEmpty)
    }

    @Test("Fails with a file of this Mac that cannot be opened")
    func failsHere() throws {
        let setup = try Setup()
        try setup.add(here: [1], there: [1])
        chmod(setup.path("a").path, 0)
        #expect(try setup.check() == [.failed(.local(EACCES))])
    }

    @Test("Opens nothing on the server that is not what the listing said", arguments: ["size", "date", "link", "pipe", "folder", "gone", "no size", "no date"])
    func looksAtTheServer(what: String) throws {
        let setup = try Setup()
        try setup.add(here: [1, 2], there: [1, 2])
        let date = Self.date + 5
        switch what {
        case "size": setup.server.put(.file(.init(data: [1, 2, 3], modified: date)), at: "/r/a")
        case "date": setup.server.put(.file(.init(data: [1, 2], modified: date + 1)), at: "/r/a")
        case "link": setup.server.answers = Self.says(FileAttributes(size: 2, permissions: 0o120777, times: .init(accessed: date, modified: date)))
        case "pipe": setup.server.answers = Self.says(FileAttributes(size: 2, permissions: 0o010644, times: .init(accessed: date, modified: date)))
        case "folder": setup.server.answers = Self.says(FileAttributes(size: 2, permissions: 0o040755, times: .init(accessed: date, modified: date)))
        case "gone": setup.server.remove(at: "/r/a")
        case "no size": setup.server.reportsSize = false
        default: setup.server.reportsTimes = false
        }
        #expect(try setup.check() == [.changed])
        #expect(!setup.server.requests.contains { if case .open = $0 { true } else { false } })
    }

    // Says this of every LSTAT.
    private static func says(_ attributes: FileAttributes) -> @Sendable (Request, [UInt8]) -> MemorySFTPServer.Answer? {
        { request, _ in if case .linkStat = request { .attributes(attributes) } else { nil } }
    }

    @Test("Reads nothing of what turns out to be something else once open")
    func looksOnceOpen() throws {
        for hidesSize in [false, true] {
            let setup = try Setup()
            setup.server.fileStatSaysPipe = !hidesSize
            setup.server.fileStatHidesSize = hidesSize
            try setup.add(here: [1, 2], there: [1, 2])
            #expect(try setup.check() == [.changed])
            #expect(Self.reads(setup.server).isEmpty)
        }
    }

    @Test("Says that a file of the server changed when it is not the same once read, open or by its name", arguments: [0, 1, 2, 3])
    func looksAgainAtTheServer(which: Int) throws {
        let setup = try Setup()
        try setup.add(here: [1, 2], there: [1, 2])
        let date = Self.date + 5
        let asked = OSAllocatedUnfairLock(initialState: 0)
        if which < 2 {
            let later = FileAttributes(
                size: which == 0 ? 3 : 2, permissions: 0o100644, times: .init(accessed: date, modified: which == 0 ? date : date + 1)
            )
            setup.server.answers = { request, _ in
                guard case .fileStat = request, asked.withLock({ $0 += 1; return $0 }) == 2 else {
                    return nil
                }
                return .attributes(later)
            }
        } else {
            let node: MemorySFTPServer.Node = which == 2 ? .link(Array("/r/b".utf8)) : .file(.init(data: [1, 2], modified: date + 1))
            setup.server.put(.file(.init(data: [1, 2], modified: date)), at: "/r/b")
            setup.server.beforeLinkStat = { _, count in count == 2 ? node : nil }
        }
        #expect(try setup.check() == [.changed])
    }

    @Test("Says that a file of this Mac changed when it is written, replaced or removed while it is read", arguments: ["same second", "written", "replaced", "grown", "gone"])
    func looksAgainHere(what: String) throws {
        let setup = try Setup()
        try setup.add(here: [1, 2], there: [1, 2])
        let url = setup.path("a")
        // Just before the last look at the server, once everything has been read.
        setup.server.beforeLinkStat = { _, count in
            guard count == 2 else {
                return nil
            }
            var times = [timespec(tv_sec: Int(Self.date), tv_nsec: 0), timespec(tv_sec: Int(Self.date), tv_nsec: 0)]
            switch what {
            case "same second":
                times[1].tv_nsec = 5_000_000
            case "written":
                times[1].tv_sec += 1
            case "replaced":
                let other = url.appendingPathExtension("new")
                try? Data([1, 3]).write(to: other)
                rename(other.path, url.path)
            case "grown":
                try? Fixtures.appendBytes(1, to: url)
            default:
                unlink(url.path)
            }
            utimensat(AT_FDCWD, url.path, times, 0)
            return nil
        }
        #expect(try setup.check() == [.changed])
    }

    @Test("Fails, and goes on with the others, when the server refuses any of the steps but closing", arguments: ["look", "open", "examine", "read", "again"])
    func toldOfRefusals(step: String) throws {
        let setup = try Setup()
        try setup.add("a", here: [1, 2], there: [1, 2])
        try setup.add("b", here: [1, 2], there: [1, 2])
        let asked = OSAllocatedUnfairLock(initialState: (examined: 0, looked: 0))
        setup.server.refusesClosing = true
        setup.server.answers = { request, path in
            let refuses = switch request {
            case .linkStat: step == "look" && path == Array("/r/a".utf8)
            case .open(_, let path, _, _): step == "open" && path == Array("/r/a".utf8)
            case .fileStat(_, let handle):
                // The first handle is that of the first file.
                handle == [0, 0, 0, 1] && (asked.withLock { $0.examined += 1; return $0.examined }) == (step == "examine" ? 1 : step == "again" ? 2 : 0)
            case .read(_, let handle, _, _): step == "read" && handle == [0, 0, 0, 1]
            default: false
            }
            return refuses ? .status(3) : nil
        }
        #expect(try setup.check() == [.failed(.remote(.status(code: .permissionDenied, message: []))), .identical])
    }

    @Test("Has no more files open at once than transfers and editing leave", arguments: [(nil, 8), (128, 32), (74, 6), (20, 1)])
    func boundsOpenFiles(announced: Int?, most: Int) throws {
        let setup = try Setup()
        for index in 0..<200 {
            try setup.add("f\(index)", here: [UInt8(index)], there: [UInt8(index)])
        }
        let limits = SFTPLimits(readLength: 32_768, writeLength: 32_768, openFiles: 64, openHandles: announced)
        #expect(try setup.check(limits: limits) == Array(repeating: .identical, count: 200))
        #expect(setup.server.mostOpenHandles <= most)
        #expect(setup.server.mostOpenHandles > most / 2)
    }

    @Test("Keeps no more bytes asked for than the budget, and asks for them behind what the panes ask")
    func boundsWhatIsAskedFor() throws {
        let setup = try Setup()
        // As holes: they take no room, and nothing of them is read.
        for index in 0..<4 {
            try setup.write([], here: "f\(index)")
            truncate(setup.path("f\(index)").path, 1 << 30)
            try Fixtures.setModified(setup.path("f\(index)"), Int(Self.date))
            setup.server.put(.file(.init(data: [], modified: Self.date + 5)), at: "/r/f\(index)")
            try setup.expect("f\(index)", size: 1 << 30)
        }
        setup.server.claimedSize = 1 << 30
        setup.server.holdsReads = { _ in true }
        let session = try SFTPSession(transport: setup.server.transport())
        defer { session.close() }
        let stop = OSAllocatedUnfairLock(initialState: false)
        let ended = Latch<Bool>()
        nonisolated(unsafe) var left = setup.files[...]
        Thread {
            do {
                try ContentCheck(session: session, limits: .standard, giveUp: { stop.withLock { $0 } }).run(
                    next: { left.popFirst() }, tell: { _, _ in }, progress: { _ in }
                )
                ended.set(false)
            } catch {
                ended.set(error as? SFTPError == .gaveUp)
            }
        }.start()
        let server = setup.server
        #expect(comingBack { while server.heldCount == 0 { usleep(1_000) }; return true } == true)
        usleep(100_000)
        // The server holds its answers, so only what the session lets out has gone; a pane is answered all the same.
        #expect(Self.reads(setup.server).reduce(0) { $0 + $1.count } <= InFlightBudget.minimum)
        #expect(try session.linkAttributes(of: Array("/r".utf8)).permissions == 0o040755)
        stop.withLock { $0 = true }
        #expect(ended.wait(until: .now() + patience) == true)
        #expect(setup.server.closesEverything())
    }

    @Test("Waits for answers before it asks for more than the runner of copies would")
    func boundsWhatItQueues() throws {
        let setup = try Setup()
        let data = Fixtures.randomBytes(5 << 20)
        for index in 0..<4 {
            try setup.add("f\(index)", here: data, there: data)
        }
        let session = try SFTPSession(transport: setup.server.transport())
        defer { session.close() }
        var left = setup.files[...]
        var most = 0
        let check = ContentCheck(session: session, limits: .standard, giveUp: { false })
        try check.run(next: { left.popFirst() }, tell: { #expect($1 == .identical) }, progress: { _ in most = max(most, check.queued) })
        #expect(most <= CopyRunner.queuedData && most > CopyRunner.queuedData / 2)
    }

    @Test("Stops with the server silent at any step, and leaves nothing open", arguments: 0..<6)
    func givesUp(step: Int) throws {
        let setup = try Setup()
        try setup.add(here: [1, 2], there: [1, 2])
        let examined = OSAllocatedUnfairLock(initialState: 0)
        setup.server.holdsReplies = { request in
            switch request {
            case .linkStat: step == 0
            case .open: step == 1
            case .fileStat: (examined.withLock { $0 += 1; return $0 }) == [2: 1, 4: 2][step]
            case .read: step == 3
            case .close: step == 5
            default: false
            }
        }
        let transport = setup.server.transport()
        let session = try SFTPSession(transport: transport)
        defer { session.close() }
        var left = setup.files[...]
        let server = setup.server
        #expect(throws: SFTPError.gaveUp) {
            try ContentCheck(session: session, limits: .standard, giveUp: { server.heldCount > 0 }).run(
                next: { left.popFirst() }, tell: { _, verdict in Issue.record("It says \(verdict)") }, progress: { _ in }
            )
        }
        setup.server.holdsReplies = nil
        transport.release(setup.server.takeHeld())
        #expect(setup.server.closesEverything())
    }

    @Test("Closes a file whose opening was answered just before it was told to stop, and one whose closing had not gone out", arguments: [true, false])
    func closesWhenItGivesUp(justOpened: Bool) throws {
        let setup = try Setup()
        try setup.add(here: [1, 2], there: [1, 2])
        let server = setup.server
        let examined = OSAllocatedUnfairLock(initialState: 0)
        let ended = Latch<Void>()
        if !justOpened {
            // The second FSTAT keeps the server busy: the CLOSE behind it waits in the session.
            server.answers = { request, _ in
                if case .fileStat = request, examined.withLock({ $0 += 1; return $0 }) == 2 {
                    _ = ended.wait(until: Date() + patience)
                }
                return nil
            }
        }
        let session = try SFTPSession(transport: server.transport())
        defer { session.close() }
        var left = setup.files[...]
        #expect(throws: SFTPError.gaveUp) {
            try ContentCheck(session: session, limits: .standard, giveUp: {
                guard justOpened else {
                    return examined.withLock { $0 } == 2
                }
                for _ in 0..<200 where server.openHandles == 0 {
                    usleep(1_000)
                }
                // Long enough for the answer to be in the inbox.
                usleep(50_000)
                return server.openHandles > 0
            }).run(next: { left.popFirst() }, tell: { _, _ in }, progress: { _ in })
        }
        ended.set(())
        #expect(server.closesEverything())
        #expect(server.requests.contains { if case .close = $0 { true } else { false } })
    }

    @Test("Ends with an error when the connection is cut, and says nothing of the files that were not read")
    func losesTheConnection() throws {
        let setup = try Setup()
        try setup.add(here: [1, 2], there: [1, 2])
        let server = setup.server
        let session = OSAllocatedUnfairLock<SFTPSession?>(initialState: nil)
        server.holdsReads = { _ in
            session.withLock { $0 }?.close()
            return true
        }
        let made = try SFTPSession(transport: server.transport())
        session.withLock { $0 = made }
        var left = setup.files[...]
        #expect(throws: SFTPError.connectionClosed) {
            try ContentCheck(session: made, limits: .standard, giveUp: { false }).run(
                next: { left.popFirst() }, tell: { _, verdict in Issue.record("It says \(verdict)") }, progress: { _ in }
            )
        }
    }

    @Test("Compares with the sftp-server of this Mac")
    func comparesWithTheRealServer() throws {
        let here = try Setup()
        let there = try Setup()
        let data = Fixtures.randomBytes(500_000)
        let pairs = [(data, data), (data, Array(data.dropLast()) + [0]), (Self.text(lines: 9_000, ending: Self.plain), Self.text(lines: 9_000, ending: Self.windows))]
        for (index, pair) in pairs.enumerated() {
            try here.write(pair.0, here: "f\(index)")
            try there.write(pair.1, here: "f\(index)")
        }
        let folder = try LocalFolder(opening: Array(here.url.path.utf8))
        var files = pairs.enumerated().map { index, pair in
            ContentCheck.File(
                tag: index, remote: Array(there.path("f\(index)").path.utf8), folder: folder, name: Fixtures.name("f\(index)"),
                size: (UInt64(pair.0.count), UInt64(pair.1.count)), modified: (Self.date, Self.date)
            )
        }[...]
        let bench = try SFTPServerBench()
        defer { bench.session.close() }
        var verdicts: [Int: ContentCheck.Verdict] = [:]
        try ContentCheck(session: bench.session, limits: try bench.session.limits(), giveUp: { false }).run(
            next: { files.popFirst() }, tell: { verdicts[$0] = $1 }, progress: { _ in }
        )
        #expect(verdicts == [0: .identical, 1: .different, 2: .sameText])
    }
}
