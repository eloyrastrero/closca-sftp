// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Foundation
import os
import Testing
@testable import Browser
@testable import Core

@Suite("Transfer hazards", .timeLimit(.minutes(10)))
@MainActor
struct TransferHazardTests {
    @MainActor
    private final class Log {
        var lines: [String] = []
    }

    private func queue() -> (TransferQueue, Log) {
        let log = Log()
        let local = PaneModel(worker: Worker(name: "hazard local pane"))
        let remote = PaneModel(worker: Worker(name: "hazard remote pane"))
        return (TransferQueue(local: local, remote: remote, log: { log.lines.append($0) }), log)
    }

    private static func eventually(seconds: TimeInterval = patience, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else {
                return false
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    private static func name(_ text: String) -> FileName {
        FileName(Array(text.utf8))!
    }

    private static func path(_ url: URL) -> FilePath {
        FilePath(absolute: Array(url.path.utf8))!
    }

    private static func serverPath(_ text: String) -> FilePath {
        FilePath(absolute: Array(text.utf8))!
    }

    private static func state(_ queue: TransferQueue, _ id: TransferQueue.ID) -> TransferQueue.State? {
        queue.items.first { $0.id == id }?.state
    }

    private static func report(_ queue: TransferQueue, _ id: TransferQueue.ID) -> TransferQueue.Report? {
        switch state(queue, id) {
        case .finished(let report), .stopped(let report):
            report
        default:
            nil
        }
    }

    private static func folderRow(_ text: String) -> FileItem {
        FileItem(name: name(text), attributes: FileAttributes(permissions: 0o040755))
    }

    // The paths of the OPEN requests a server got.
    private static func opened(_ server: MemorySFTPServer) -> [String] {
        server.requests.compactMap {
            if case .open(_, let path, _, _) = $0 { return String(decoding: path, as: UTF8.self) }
            return nil
        }
    }

    // MARK: A link at the destination where a folder goes

    private func uploadIntoALinkedFolder(listsLinkTargets: Bool) async throws -> (report: TransferQueue.Report?, opened: [String]) {
        let local = try Fixtures.folder("hazard-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try FileManager.default.createDirectory(at: local.appendingPathComponent("sub"), withIntermediateDirectories: false)
        try Data("new".utf8).write(to: local.appendingPathComponent("sub/a.txt"))
        let server = MemorySFTPServer()
        server.put(.folder, at: "/r")
        server.put(.folder, at: "/r/dest")
        server.put(.folder, at: "/r/outside")
        // Someone else with write permission in the destination put a link there with the name of the folder being uploaded.
        server.put(.link(Array("/r/outside".utf8)), at: "/r/dest/sub")
        server.listsLinkTargets = listsLinkTargets
        let session = try SFTPSession(transport: server.transport())
        let (queue, _) = queue()
        queue.connected(session, server: .named("memory"))
        var rows: [FileItem] = []
        try LocalDirectory().list(Self.path(local)) { rows += $0 }

        let id = try #require(queue.upload(rows.filter { $0.name == Self.name("sub") }, from: Self.path(local), to: Self.serverPath("/r/dest")))

        #expect(await Self.eventually { Self.report(queue, id) != nil })
        return (Self.report(queue, id), Self.opened(server))
    }

    @Test("Refuses a link at the destination where a folder goes, when the listing tells it is a link")
    func refusesALinkTheListingTells() async throws {
        let (report, opened) = try await uploadIntoALinkedFolder(listsLinkTargets: false)

        #expect(report?.failures.first?.reason == .destinationIsLink)
        #expect(!opened.contains { $0.hasPrefix("/r/dest/sub/") })
    }

    @Test("Refuses a link at the destination where a folder goes, even when the listing gives it the attributes of its target")
    func refusesALinkTheListingHides() async throws {
        let (report, opened) = try await uploadIntoALinkedFolder(listsLinkTargets: true)

        #expect(report?.failures.first?.reason == .destinationIsLink, "the folder was taken as a folder: \(String(describing: report))")
        #expect(!opened.contains { $0.hasPrefix("/r/dest/sub/") }, "the upload wrote through the link: \(opened)")
    }

    // MARK: A dragged file whose name has an accent

    @Test("Asks before replacing the file of the server a dragged file has the name of, with its accent as one character")
    func asksAboutADraggedNameWithAnAccent() async throws {
        let local = try Fixtures.folder("hazard-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let name = "caf\u{E9}.txt"
        let descriptor = open(local.path + "/" + name, O_CREAT | O_EXCL | O_WRONLY, 0o644)
        try #require(descriptor >= 0)
        close(descriptor)
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("hazard-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        let bytes = Array((local.path + "/" + name).utf8).map { CChar(bitPattern: $0) } + [0]
        pasteboard.writeObjects([NSURL(fileURLWithFileSystemRepresentation: bytes, isDirectory: false, relativeTo: nil)])
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        let url = try #require(urls?.first)
        let dragged = try #require(FilePath(fileURL: url))
        let server = MemorySFTPServer()
        server.put(.folder, at: "/r")
        server.put(.file(.init(data: Array("old".utf8))), at: "/r/" + name)
        let session = try SFTPSession(transport: server.transport())
        let (queue, _) = queue()
        queue.connected(session, server: .named("memory"))
        let row = FileItem(name: try #require(dragged.lastComponent), attributes: try LocalDirectory().linkAttributes(of: dragged))

        let id = try #require(queue.upload([row], from: dragged.parent, to: Self.serverPath("/r")))

        #expect(await Self.eventually {
            if case .deciding = Self.state(queue, id) { return true }
            return Self.report(queue, id) != nil
        })
        guard case .deciding = Self.state(queue, id) else {
            Issue.record("the copy did not ask: \(String(describing: Self.report(queue, id))), \(server.paths)")
            return
        }
        queue.decide(.skip, forAll: true, item: id)
        #expect(await Self.eventually { Self.report(queue, id) != nil })
        #expect(server.paths == ["/r", "/r/" + name])
    }

    // MARK: A download of `x` and `x.part`

    @Test("Downloading a folder with x and x.part gives each file its own bytes, and never asks about the partial file of x")
    func downloadsAFileAndOneNamedAsItsPartial() async throws {
        let local = try Fixtures.folder("hazard-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let foo = Fixtures.randomBytes(6 << 20)
        let fooPart = Fixtures.randomBytes(1_000)
        let server = MemorySFTPServer()
        server.put(.folder, at: "/r")
        server.put(.folder, at: "/r/d")
        server.put(.file(.init(data: foo)), at: "/r/d/foo")
        // Names between `foo` and `foo.part`, in the order the server lists them, so that the walk reaches
        // `foo.part` once `foo` is being copied.
        for index in 0..<150 {
            server.put(.file(.init(data: Fixtures.randomBytes(100))), at: String(format: "/r/d/foo.a%03d", index))
        }
        server.put(.file(.init(data: fooPart)), at: "/r/d/foo.part")
        // The first piece of `foo` is held back, so that `foo` is still being copied while the walk reaches `foo.part`.
        let held = HeldReply()
        let transport = ScriptedTransport { packet in
            let replies = server.answer(packet)
            // Only `foo` asks for 32 KiB at offset 0 (the standard read length); the other files are 100 bytes.
            if let request = MemorySFTPServer.decode(packet), case .read(_, _, 0, 32_768) = request, held.take(replies) {
                return []
            }
            return replies
        }
        let session = try SFTPSession(transport: transport)
        let (queue, _) = queue()
        queue.connected(session, server: .named("memory"))

        let id = try #require(queue.download([Self.folderRow("d")], from: Self.serverPath("/r"), to: Self.path(local)))

        // The walk passes `foo.part` while `foo` waits for its first piece: at the destination it finds the partial
        // file of `foo`, which this same copy made, so it tells a clash instead of asking whether to replace it.
        #expect(await Self.eventually { (Self.progress(queue, id)?.filesDone ?? 0) >= 151 })
        if case .deciding = Self.state(queue, id) {
            Issue.record("the copy asked about the partial file of foo")
        }
        transport.release(held.replies)

        #expect(await Self.eventually { Self.report(queue, id) != nil })
        let report = Self.report(queue, id)
        let placedFoo = try? Data(contentsOf: local.appendingPathComponent("d/foo"))
        let placedPart = try? Data(contentsOf: local.appendingPathComponent("d/foo.part"))
        #expect(placedFoo == Data(foo), "foo holds \(placedFoo?.count ?? -1) bytes that are not those of foo")
        // Had the walk reached `foo.part` before `foo` made its partial file, both would be copied.
        let clashed = report?.failures.contains { $0.name == "d/foo.part" && $0.reason == .nameClash } ?? false
        #expect(placedPart == Data(fooPart) || clashed, "foo.part neither copied nor told as a clash: \(String(describing: report))")
    }

    @Test("Going on from the partial file of x, a download never asks about it as if it were x.part of the server")
    func resumesAFileAndOneNamedAsItsPartial() async throws {
        let local = try Fixtures.folder("hazard-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let foo = Fixtures.randomBytes(6 << 20)
        let server = MemorySFTPServer()
        server.put(.folder, at: "/r")
        server.put(.folder, at: "/r/d")
        server.put(.file(.init(data: foo)), at: "/r/d/foo")
        for index in 0..<150 {
            server.put(.file(.init(data: Fixtures.randomBytes(100))), at: String(format: "/r/d/foo.a%03d", index))
        }
        server.put(.file(.init(data: Fixtures.randomBytes(1_000))), at: "/r/d/foo.part")
        // Only `foo` asks for whole pieces of 32 KiB; while the gate is closed a few of them are not answered, as few as
        // keep `foo` from ending without filling what the session sends at once.
        let gate = CountedGate()
        let transport = ScriptedTransport { packet in
            let replies = server.answer(packet)
            if let request = MemorySFTPServer.decode(packet), case .read(_, _, _, 32_768) = request, gate.keep(replies) {
                return []
            }
            return replies
        }
        gate.close(keeping: 1)
        let session = try SFTPSession(transport: transport)
        let (queue, _) = queue()
        queue.connected(session, server: .named("memory"))
        let id = try #require(queue.download([Self.folderRow("d")], from: Self.serverPath("/r"), to: Self.path(local)))
        // The first run passes everything but `foo`, which waits for its pieces, and is paused: `foo` keeps its partial file.
        #expect(await Self.eventually { (Self.progress(queue, id)?.filesDone ?? 0) >= 151 })
        queue.pause(id)
        transport.release(gate.open())
        #expect(await Self.eventually { Self.state(queue, id) == .paused })
        #expect(FileManager.default.fileExists(atPath: local.appendingPathComponent("d/foo.part").path))
        // The comparison of the next run asks for 64 KiB, two pieces: both wait.
        gate.close(keeping: 2)

        // The next run goes on from that partial file, and its walk passes `foo.part` while `foo` compares what it has.
        queue.resume(id)
        #expect(await Self.eventually {
            if case .deciding = Self.state(queue, id) { return true }
            return (Self.progress(queue, id)?.filesDone ?? 0) >= 151
        })
        if case .deciding = Self.state(queue, id) {
            Issue.record("the copy asked about the partial file of foo")
            queue.decide(.skip, forAll: true, item: id)
        }
        transport.release(gate.open())

        #expect(await Self.eventually { Self.report(queue, id) != nil })
        #expect((try? Data(contentsOf: local.appendingPathComponent("d/foo"))) == Data(foo))
        transport.close()
    }

    @Test("Knows the partial file of x as its own before the first byte comes, whether new or left by another time", arguments: [false, true])
    func knowsItsPartialBeforeTheFirstByte(wasLeft: Bool) async throws {
        let local = try Fixtures.folder("hazard-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let foo = Fixtures.randomBytes(100_000)
        let server = MemorySFTPServer()
        server.put(.folder, at: "/r")
        server.put(.folder, at: "/r/d")
        server.put(.file(.init(data: foo, modified: 1_700_000_000)), at: "/r/d/foo")
        for index in 0..<150 {
            server.put(.file(.init(data: Fixtures.randomBytes(100))), at: String(format: "/r/d/foo.a%03d", index))
        }
        server.put(.file(.init(data: Fixtures.randomBytes(1_000))), at: "/r/d/foo.part")
        let path = Array("/r/d/foo".utf8)
        server.holdsReads = { $0 == path }
        if wasLeft {
            let folder = local.appendingPathComponent("d")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let partial = folder.appendingPathComponent("foo.part")
            try Data(foo.prefix(50_000)).write(to: partial)
            #expect(chmod(partial.path, 0o600) == 0)
            let mark = ResumeRecord(size: UInt64(foo.count), modified: 1_700_000_000, safe: 50_000).bytes
            #expect(setxattr(partial.path, ResumeRecord.attributeName, mark, mark.count, 0, 0) == 0)
        }
        let transport = server.transport()
        let (queue, _) = queue()
        queue.connected(try SFTPSession(transport: transport), server: .named("memory"))
        let id = try #require(queue.download([Self.folderRow("d")], from: Self.serverPath("/r"), to: Self.path(local)))

        #expect(await Self.eventually { Self.isDeciding(queue, id) || (Self.progress(queue, id)?.filesDone ?? 0) >= 151 })
        #expect(!Self.isDeciding(queue, id), "it asked about the partial file of foo")
        #expect(server.heldCount > 0)
        queue.decide(.skip, forAll: true, item: id)
        server.holdsReads = nil
        transport.release(server.takeHeld())

        #expect(await Self.eventually { Self.report(queue, id) != nil })
        #expect(Self.report(queue, id)?.failures == [TransferQueue.Failure(name: "d/foo.part", reason: .nameClash)])
        #expect(try Data(contentsOf: local.appendingPathComponent("d/foo")) == Data(foo))
    }

    // MARK: Pausing again and again

    // Uploads files of these sizes to a memory server whose WRITE answers wait while the gate holds them.
    private func pausedUpload(_ sizes: [String: Int]) async throws -> (TransferQueue, TransferQueue.ID, ScriptedTransport, MemorySFTPServer, OffsetGate, URL) {
        let local = try Fixtures.folder("hazard-local")
        for (file, size) in sizes {
            try Data(Fixtures.randomBytes(size)).write(to: local.appendingPathComponent(file))
        }
        let server = MemorySFTPServer()
        server.put(.folder, at: "/r")
        let gate = OffsetGate()
        let transport = ScriptedTransport { packet in
            let replies = server.answer(packet)
            if let request = MemorySFTPServer.decode(packet), case .write(_, _, let offset, _) = request, gate.keep(replies, at: offset) {
                return []
            }
            return replies
        }
        let session = try SFTPSession(transport: transport)
        let (queue, _) = queue()
        queue.connected(session, server: .named("memory"))
        var rows: [FileItem] = []
        try LocalDirectory().list(Self.path(local)) { rows += $0 }
        let id = try #require(queue.upload(rows, from: Self.path(local), to: Self.serverPath("/r")))
        return (queue, id, transport, server, gate, local)
    }

    // Pauses once some writes wait, and lets them end.
    private func pauseOnceHeld(_ queue: TransferQueue, _ id: TransferQueue.ID, _ transport: ScriptedTransport, _ gate: OffsetGate) async {
        #expect(await Self.eventually { gate.count >= 4 })
        queue.pause(id)
        transport.release(gate.open())
        #expect(await Self.eventually { Self.state(queue, id) == .paused })
    }

    @Test("Keeps a file it left halfway once, however many pauses in a row leave it")
    func keepsEachLeftoverOnce() async throws {
        let (queue, id, transport, _, gate, local) = try await pausedUpload(["a": 8 << 20, "b": 8 << 20])
        defer { try? FileManager.default.removeItem(at: local) }
        gate.hold { _ in true }
        await pauseOnceHeld(queue, id, transport, gate)
        #expect(queue.leftoverCount(of: id) == 2)

        gate.hold { _ in true }
        queue.resume(id)
        await pauseOnceHeld(queue, id, transport, gate)

        #expect(queue.leftoverCount(of: id) == 2)
        queue.stop(id)
        transport.close()
    }

    @Test("Forgets a file it left halfway once a later run of the item copied it")
    func forgetsWhatALaterRunCopied() async throws {
        // Larger than the 4 MiB a copy keeps in flight, so that a pause cannot end either of them.
        let (queue, id, transport, server, gate, local) = try await pausedUpload(["a": 6 << 20, "b": 16 << 20])
        defer { try? FileManager.default.removeItem(at: local) }
        gate.hold { _ in true }
        await pauseOnceHeld(queue, id, transport, gate)
        #expect(queue.leftoverCount(of: id) == 2)

        // The next run copies all of `a`, and only the first 6 MiB of `b`.
        gate.hold { $0 >= 6 << 20 }
        queue.resume(id)
        #expect(await Self.eventually { server.node(at: "/r/a") != nil })
        await pauseOnceHeld(queue, id, transport, gate)

        #expect(queue.leftoverCount(of: id) == 1)
        queue.stop(id)
        transport.close()
    }

    // MARK: Closing

    @Test("Closing keeps the partial file of a paused item, to go on from when the same file is copied again")
    func closingKeepsWhatWasPaused() async throws {
        let local = try Fixtures.folder("hazard-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let server = MemorySFTPServer()
        server.put(.folder, at: "/r")
        server.put(.file(.init(data: Fixtures.randomBytes(8 << 20))), at: "/r/big")
        server.holdsFirstRead = true
        let transport = server.transport()
        let session = try SFTPSession(transport: transport)
        let (queue, _) = queue()
        queue.connected(session, server: .named("memory"))
        let row = FileItem(name: Self.name("big"), attributes: FileAttributes(size: 8 << 20, permissions: 0o100644))
        let id = try #require(queue.download([row], from: Self.serverPath("/r"), to: Self.path(local)))
        #expect(await Self.eventually { server.heldCount == 1 })
        queue.pause(id)
        transport.release(server.takeHeld())
        #expect(await Self.eventually { Self.state(queue, id) == .paused })

        await queue.close()

        #expect(FileManager.default.fileExists(atPath: local.appendingPathComponent("big.part").path))
        transport.close()
    }

    @Test("Stopping an item paused again before it copied anything removes the partial file an earlier pause left")
    func stoppingRemovesWhatAnEarlierPauseLeft() async throws {
        let local = try Fixtures.folder("hazard-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let server = MemorySFTPServer()
        server.put(.folder, at: "/r")
        server.put(.file(.init(data: Fixtures.randomBytes(8 << 20))), at: "/r/big")
        server.holdsFirstRead = true
        let transport = server.transport()
        let session = try SFTPSession(transport: transport)
        let (queue, _) = queue()
        queue.connected(session, server: .named("memory"))
        let row = FileItem(name: Self.name("big"), attributes: FileAttributes(size: 8 << 20, permissions: 0o100644))
        let id = try #require(queue.download([row], from: Self.serverPath("/r"), to: Self.path(local)))
        #expect(await Self.eventually { server.heldCount == 1 })
        queue.pause(id)
        transport.release(server.takeHeld())
        #expect(await Self.eventually { Self.state(queue, id) == .paused })
        let partial = local.appendingPathComponent("big.part")
        #expect(FileManager.default.fileExists(atPath: partial.path))

        // Resumed and paused again at once: the second run ends before it takes the file again.
        queue.resume(id)
        queue.pause(id)
        #expect(await Self.eventually { Self.state(queue, id) == .paused })
        queue.stop(id)

        #expect(await Self.eventually { !FileManager.default.fileExists(atPath: partial.path) })
        transport.close()
    }

    @Test("Closing starts nothing that waits its turn")
    func closingStartsNothingThatWaits() async throws {
        let local = try Fixtures.folder("hazard-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let server = MemorySFTPServer()
        server.put(.folder, at: "/r")
        server.put(.file(.init(data: Fixtures.randomBytes(8 << 20))), at: "/r/first")
        server.put(.file(.init(data: Fixtures.randomBytes(1_000))), at: "/r/second")
        server.holdsFirstRead = true
        let transport = server.transport()
        let session = try SFTPSession(transport: transport)
        let (queue, _) = queue()
        queue.connected(session, server: .named("memory"))
        let first = try #require(queue.download(
            [FileItem(name: Self.name("first"), attributes: FileAttributes(size: 8 << 20, permissions: 0o100644))],
            from: Self.serverPath("/r"), to: Self.path(local)
        ))
        let second = try #require(queue.download(
            [FileItem(name: Self.name("second"), attributes: FileAttributes(size: 1_000, permissions: 0o100644))],
            from: Self.serverPath("/r"), to: Self.path(local)
        ))
        #expect(await Self.eventually { server.heldCount == 1 })

        // Closing starts while the first piece is still held back; a moment later it is answered and the copy can end.
        let held = server.takeHeld()
        Thread.detachNewThread {
            usleep(300_000)
            transport.release(held)
        }
        await queue.close()

        #expect(await Self.eventually { Self.state(queue, first) == .interrupted })
        #expect(Self.state(queue, second) == .waiting)
        #expect(!Self.opened(server).contains("/r/second"))
        transport.close()
    }

    private static func progress(_ queue: TransferQueue, _ id: TransferQueue.ID) -> TransferQueue.Progress? {
        queue.items.first { $0.id == id }?.progress
    }

    // MARK: Replacing without posix-rename

    // A link counted in round trips and not in time: every reply waits for the next tick, when all that wait go out.
    private final class Ticks: @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [[UInt8]] = []
        private var ticked = 0
        private var last: Int?
        private var ended = false

        func hold(_ replies: [[UInt8]]) {
            lock.withLock { kept += replies }
        }

        // Gives only this many ticks more, or all of them with nil.
        func give(_ more: Int?) {
            lock.withLock { last = more.map { ticked + $0 } }
        }

        // Whether no tick is left to give and something waits for one.
        var isStuck: Bool {
            lock.withLock { last.map { ticked >= $0 } == true && !kept.isEmpty }
        }

        func end() {
            lock.withLock { ended = true }
        }

        func start(_ transport: ScriptedTransport) {
            Thread.detachNewThread { [self] in
                while !lock.withLock({ ended }) {
                    Thread.sleep(forTimeInterval: 0.01)
                    let out: [[UInt8]] = lock.withLock {
                        guard last.map({ ticked < $0 }) ?? true else {
                            return []
                        }
                        defer { kept = [] }
                        ticked += kept.isEmpty ? 0 : 1
                        return kept
                    }
                    if !out.isEmpty {
                        transport.release(out)
                    }
                }
            }
        }
    }

    private static func rows(in folder: URL) throws -> [FileItem] {
        var rows: [FileItem] = []
        try LocalDirectory().list(path(folder)) { rows += $0 }
        return rows
    }

    private static func isDeciding(_ queue: TransferQueue, _ id: TransferQueue.ID) -> Bool {
        if case .deciding = state(queue, id) {
            return true
        }
        return false
    }

    @Test("Stopped at any round trip, an upload that replaces files without posix-rename leaves each one whole, old or new, and counts the new ones")
    func losesNothingWhenStopped() async throws {
        let local = try Fixtures.folder("hazard-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let names = (0..<8).map { "f\($0)" }
        let old = Array("old".utf8)
        let new = Fixtures.randomBytes(4_000)
        for name in names {
            try Data(new).write(to: local.appendingPathComponent(name))
        }
        let rows = try Self.rows(in: local)
        var finished = false
        var stopAt = 1
        while !finished, stopAt < 60 {
            let server = MemorySFTPServer()
            server.extensions = []
            server.put(.folder, at: "/r")
            for name in names {
                server.put(.file(.init(data: old)), at: "/r/" + name)
            }
            let ticks = Ticks()
            let transport = ScriptedTransport { packet in
                let replies = server.answer(packet)
                guard packet.first != 1 else {
                    return replies
                }
                ticks.hold(replies)
                return []
            }
            ticks.start(transport)
            let (queue, _) = queue()
            queue.connected(try SFTPSession(transport: transport), server: .named("memory"))
            let id = try #require(queue.upload(rows, from: Self.path(local), to: Self.serverPath("/r")))
            #expect(await Self.eventually { Self.isDeciding(queue, id) })
            ticks.give(stopAt)
            queue.decide(.replace, forAll: true, item: id)
            #expect(await Self.eventually { ticks.isStuck || Self.report(queue, id) != nil })
            finished = Self.report(queue, id) != nil
            queue.stop(id)
            try await Task.sleep(for: .milliseconds(100))
            ticks.give(nil)
            #expect(await Self.eventually { Self.report(queue, id) != nil })
            #expect(await Self.eventually { server.paths.count == names.count + 1 })

            let held = names.map { name -> [UInt8]? in
                if case .file(let file)? = server.node(at: "/r/" + name) { return file.data }
                return nil
            }
            #expect(held.allSatisfy { $0 == old || $0 == new }, "stopped at round trip \(stopAt)")
            #expect(held.filter { $0 == new }.count == Self.report(queue, id)?.done, "stopped at round trip \(stopAt)")
            #expect(server.paths.count == names.count + 1, "stopped at round trip \(stopAt): \(server.paths)")
            ticks.end()
            transport.close()
            stopAt += 1
        }
        #expect(finished)
        #expect(stopAt > 8)
    }

    private func replacing(_ server: SwapServer, _ data: [UInt8] = SwapServer.new) async throws -> (queue: TransferQueue, id: TransferQueue.ID, log: Log, local: URL) {
        let local = try Fixtures.folder("hazard-local")
        try Data(data).write(to: local.appendingPathComponent("web.html"))
        let (queue, log) = queue()
        queue.connected(try SFTPSession(transport: server.transport), server: .named("memory"))
        let id = try #require(queue.upload(try Self.rows(in: local), from: Self.path(local), to: Self.serverPath("/srv")))
        #expect(await Self.eventually { Self.isDeciding(queue, id) })
        queue.decide(.replace, forAll: true, item: id)
        return (queue, id, log, local)
    }

    private static func shown(_ name: FileName?) -> String {
        String(decoding: name?.bytes ?? [], as: UTF8.self)
    }

    @Test("Says in the log, and in the report once stopped, that the connection was lost while a file was replaced, with the names of both versions")
    func tellsAReplacementCut() async throws {
        let server = SwapServer([.place: .cut(carriedOut: false)])
        let (queue, id, log, local) = try await replacing(server)
        defer { try? FileManager.default.removeItem(at: local) }

        #expect(await Self.eventually { Self.state(queue, id) == .interrupted })
        let temporary = try #require(server.files.first { $0.value == SwapServer.new }?.key)
        let reason = TransferQueue.FailureReason.replaceCut(old: Self.shown(server.aside), new: temporary)
        #expect(log.lines.contains("Could not upload \"web.html\": cut while it was replaced, so it may be missing on the server: "
            + "the old version may be there as \"\(Self.shown(server.aside))\" and the new one as \"\(temporary)\""))
        queue.stop(id)

        #expect(Self.report(queue, id)?.failures == [TransferQueue.Failure(name: "web.html", reason: reason)])
        #expect(Self.report(queue, id)?.failureCount == 1)
    }

    @Test("Never removes the temporary file of a replacement that was cut, even one a paused run had left before")
    func keepsWhatACutReplacementLeft() async throws {
        let server = SwapServer([.setAside: .hold(carriedOut: true)])
        server.memory.holdsFirstWrite = true
        let data = Fixtures.randomBytes(5 << 20)
        let (queue, id, _, local) = try await replacing(server, data)
        defer { try? FileManager.default.removeItem(at: local) }
        #expect(await Self.eventually { server.memory.heldCount == 1 })
        queue.pause(id)
        try await Task.sleep(for: .milliseconds(200))
        server.transport.release(server.memory.takeHeld())
        #expect(await Self.eventually { Self.state(queue, id) == .paused })
        #expect(queue.leftoverCount(of: id) == 1)

        queue.resume(id)
        #expect(await Self.eventually { server.asked == [.setAside] })
        queue.pause(id)
        #expect(Self.state(queue, id) == .pausing)
        queue.stop(id)
        #expect(await Self.eventually { Self.report(queue, id) != nil })
        #expect(queue.leftoverCount(of: id) == 0)
        await queue.close()

        #expect(Set(server.files.values) == [SwapServer.old, data])
        #expect(Self.report(queue, id)?.failureCount == 1)
    }

    @Test("Says in the log the name the old version stayed with when the server will not remove it")
    func tellsWhatStayed() async throws {
        let server = SwapServer([.clear: .refuse])
        let (queue, id, log, local) = try await replacing(server)
        defer { try? FileManager.default.removeItem(at: local) }

        #expect(await Self.eventually { Self.report(queue, id) != nil })
        #expect(Self.report(queue, id)?.done == 1)
        #expect(log.lines.contains("The old version of \"web.html\" may still be on the server as \"\(Self.shown(server.aside))\""))
    }

    // MARK: What a copy did before it was paused

    enum Clash: CaseIterable, Sendable {
        case files, filesReplacingAll, folders
    }

    @Test("Paused and resumed, still tells apart two names this Mac takes as one, and never puts one in the place of the other", arguments: Clash.allCases)
    func remembersWhatItMade(clash: Clash) async throws {
        let local = try Fixtures.folder("hazard-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let first = Fixtures.randomBytes(100)
        let second = Fixtures.randomBytes(clash == .files ? 100 : 50)
        let server = MemorySFTPServer()
        server.put(.folder, at: "/r")
        server.put(.folder, at: "/r/d")
        server.put(.file(.init(data: Fixtures.randomBytes(5 << 20))), at: "/r/d/big.bin")
        if clash == .folders {
            server.put(.folder, at: "/r/d/DOCS")
            server.put(.folder, at: "/r/d/docs")
            server.put(.file(.init(data: first)), at: "/r/d/DOCS/a")
            server.put(.file(.init(data: second)), at: "/r/d/docs/b")
        } else {
            server.put(.file(.init(data: first)), at: "/r/d/README")
            server.put(.file(.init(data: second)), at: "/r/d/readme")
        }
        if clash == .filesReplacingAll {
            try FileManager.default.createDirectory(at: local.appendingPathComponent("d"), withIntermediateDirectories: false)
            try Data("mine".utf8).write(to: local.appendingPathComponent("d/AAA"))
            server.put(.file(.init(data: [1, 2, 3])), at: "/r/d/AAA")
        }
        let big = Array("/r/d/big.bin".utf8)
        // Only its first piece, which keeps it from ending: all of them would fill what may be in flight, and leave no room for the others.
        let isFirst = OSAllocatedUnfairLock(initialState: true)
        server.holdsReads = { path in path == big && isFirst.withLock { first in defer { first = false }; return first } }
        let transport = server.transport()
        let (queue, _) = queue()
        queue.connected(try SFTPSession(transport: transport), server: .named("memory"))
        let id = try #require(queue.download([Self.folderRow("d")], from: Self.serverPath("/r"), to: Self.path(local)))
        if clash == .filesReplacingAll {
            #expect(await Self.eventually { Self.isDeciding(queue, id) })
            queue.decide(.replace, forAll: true, item: id)
        }
        let others = clash == .filesReplacingAll ? 3 : clash == .files ? 2 : 1
        #expect(await Self.eventually { server.heldCount > 0 && queue.items[0].progress.filesDone >= others && queue.items[0].progress.walkFinished })
        queue.pause(id)
        try await Task.sleep(for: .milliseconds(200))
        server.holdsReads = nil
        transport.release(server.takeHeld())
        #expect(await Self.eventually { Self.state(queue, id) == .paused })
        queue.resume(id)

        #expect(await Self.eventually { Self.report(queue, id) != nil || Self.isDeciding(queue, id) })
        let report = Self.report(queue, id)
        #expect(report?.failures.map(\.reason) == [.nameClash])
        #expect(report?.done == (clash == .filesReplacingAll ? 3 : 2))
        let kept = local.appendingPathComponent(clash == .folders ? "d/DOCS/a" : "d/README")
        // Both files are copied at once, and either may come first.
        #expect(try Data(contentsOf: kept) == Data(report?.failures.first?.name == "d/README" ? second : first))
        queue.stop(id)
    }

    private struct Clashing {
        let queue: TransferQueue
        let id: TransferQueue.ID
        let server: MemorySFTPServer
        let transport: ScriptedTransport
        let kept: URL
        let first: Data
    }

    private static func holdBigFile(_ server: MemorySFTPServer) {
        let isFirst = OSAllocatedUnfairLock(initialState: true)
        server.holdsReads = { path in
            path == Array("/r/d/big.bin".utf8) && isFirst.withLock { first in defer { first = false }; return first }
        }
    }

    private static func hasOnlyBigFileLeft(_ queue: TransferQueue, _ server: MemorySFTPServer) async -> Bool {
        await eventually { server.heldCount > 0 && queue.items[0].progress.filesDone >= 3 && queue.items[0].progress.walkFinished }
    }

    private func clashing(in local: URL) async throws -> Clashing {
        let server = MemorySFTPServer()
        server.put(.folder, at: "/r")
        server.put(.folder, at: "/r/d")
        server.put(.file(.init(data: Fixtures.randomBytes(9 << 20))), at: "/r/d/big.bin")
        server.put(.file(.init(data: Fixtures.randomBytes(100))), at: "/r/d/README")
        server.put(.file(.init(data: Fixtures.randomBytes(50))), at: "/r/d/readme")
        server.put(.file(.init(data: [1, 2, 3])), at: "/r/d/AAA")
        try FileManager.default.createDirectory(at: local.appendingPathComponent("d"), withIntermediateDirectories: false)
        try Data("mine".utf8).write(to: local.appendingPathComponent("d/AAA"))
        Self.holdBigFile(server)
        let transport = server.transport()
        let (queue, _) = queue()
        queue.connected(try SFTPSession(transport: transport), server: .named("memory"))
        let id = try #require(queue.download([Self.folderRow("d")], from: Self.serverPath("/r"), to: Self.path(local)))
        #expect(await Self.eventually { Self.isDeciding(queue, id) })
        queue.decide(.replace, forAll: true, item: id)
        #expect(await Self.hasOnlyBigFileLeft(queue, server))
        let kept = local.appendingPathComponent("d/README")
        return Clashing(queue: queue, id: id, server: server, transport: transport, kept: kept, first: try Data(contentsOf: kept))
    }

    private func expectClashTold(_ run: Clashing) async throws {
        #expect(await Self.eventually { Self.report(run.queue, run.id) != nil })
        let report = Self.report(run.queue, run.id)
        #expect(report?.failures.map(\.reason) == [.nameClash])
        #expect(report?.done == 3)
        #expect(try Data(contentsOf: run.kept) == run.first)
    }

    @Test("Paused and resumed twice, still tells apart two names this Mac takes as one, and never puts one in the place of the other")
    func remembersWhatItMadeAfterTwoPauses() async throws {
        let local = try Fixtures.folder("hazard-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let run = try await clashing(in: local)

        for isLast in [false, true] {
            run.queue.pause(run.id)
            run.server.holdsReads = nil
            run.transport.release(run.server.takeHeld())
            #expect(await Self.eventually { Self.state(run.queue, run.id) == .paused })
            if !isLast {
                Self.holdBigFile(run.server)
            }
            run.queue.resume(run.id)
            if !isLast {
                #expect(await Self.hasOnlyBigFileLeft(run.queue, run.server))
            }
        }

        try await expectClashTold(run)
    }

    @Test("Resumed on the same server after a lost connection, still tells apart two names this Mac takes as one, and never puts one in the place of the other")
    func remembersWhatItMadeAfterALostConnection() async throws {
        let local = try Fixtures.folder("hazard-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let run = try await clashing(in: local)

        run.transport.close()
        #expect(await Self.eventually { Self.state(run.queue, run.id) == .interrupted })
        run.queue.connectionLost()
        run.server.holdsReads = nil
        run.queue.connected(try SFTPSession(transport: run.server.transport()), server: .named("memory"))
        run.queue.resumeInterrupted()

        try await expectClashTold(run)
    }

    @Test("On a disk where a file changes identity as it is written, still knows its own files, also after a pause", arguments: DiskImage.allCases)
    func knowsItsFilesOnOtherDisks(disk: DiskImage) async throws {
        try await disk.mounted { local in
            let first = Fixtures.randomBytes(100)
            let server = MemorySFTPServer()
            server.put(.folder, at: "/r")
            server.put(.folder, at: "/r/d")
            server.put(.file(.init(data: Fixtures.randomBytes(5 << 20))), at: "/r/d/big.bin")
            server.put(.file(.init(data: first)), at: "/r/d/README")
            let big = Array("/r/d/big.bin".utf8)
            let isFirst = OSAllocatedUnfairLock(initialState: true)
            server.holdsReads = { path in path == big && isFirst.withLock { first in defer { first = false }; return first } }
            let transport = server.transport()
            let (queue, _) = queue()
            queue.connected(try SFTPSession(transport: transport), server: .named("memory"))
            let id = try #require(queue.download([Self.folderRow("d")], from: Self.serverPath("/r"), to: Self.path(local)))
            #expect(await Self.eventually { server.heldCount > 0 && Self.progress(queue, id)?.filesDone == 1 })
            queue.pause(id)
            server.holdsReads = nil
            transport.release(server.takeHeld())
            #expect(await Self.eventually { Self.state(queue, id) == .paused })
            // Listed only by the next run, once `README` is on this Mac.
            server.put(.file(.init(data: Fixtures.randomBytes(50))), at: "/r/d/readme")
            queue.resume(id)

            #expect(await Self.eventually { Self.report(queue, id) != nil || Self.isDeciding(queue, id) })
            #expect(Self.report(queue, id)?.failures == [TransferQueue.Failure(name: "d/readme", reason: .nameClash)])
            #expect(try Data(contentsOf: local.appendingPathComponent("d/README")) == Data(first))
            queue.stop(id)
        }
    }

    @Test("Says in the report of a stopped item, and in the log, that a file written over was left halfway")
    func tellsWhatWasLeftHalfway() async throws {
        let server = SwapServer()
        server.memory.refusesTemporaryFiles = true
        server.memory.holdsWrites = { _ in true }
        let (queue, id, log, local) = try await replacing(server)
        defer { try? FileManager.default.removeItem(at: local) }
        #expect(await Self.eventually { server.memory.heldCount == 1 })

        queue.stop(id)

        #expect(await Self.eventually { Self.report(queue, id) != nil })
        #expect(Self.report(queue, id)?.failures == [TransferQueue.Failure(name: "web.html", reason: .leftHalfway)])
        #expect(log.lines.contains("Could not upload \"web.html\": cut while it was written over: it is halfway on the server"))
    }

    @Test("Never uploads over a file of the server that changed or left after the person was asked", arguments: [false, true])
    func keepsAFileChangedOnTheServer(gone: Bool) async throws {
        let local = try Fixtures.folder("hazard-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Data(SwapServer.new).write(to: local.appendingPathComponent("web.html"))
        let server = SwapServer()
        let (queue, _) = queue()
        queue.connected(try SFTPSession(transport: server.transport), server: .named("memory"))
        let id = try #require(queue.upload(try Self.rows(in: local), from: Self.path(local), to: Self.serverPath("/srv")))
        #expect(await Self.eventually { Self.isDeciding(queue, id) })
        let theirs = Array("someone else's".utf8)
        gone ? server.memory.remove(at: SwapServer.path) : server.memory.put(.file(.init(data: theirs)), at: SwapServer.path)

        queue.decide(.replace, forAll: false, item: id)

        #expect(await Self.eventually { Self.report(queue, id) != nil })
        #expect(Self.report(queue, id)?.failures.map(\.reason) == [.destinationChanged])
        #expect(server.files == (gone ? [:] : ["web.html": theirs]))
    }

    @Test("Never replaces a file of this Mac that was written after the person was asked")
    func keepsAFileChangedHere() async throws {
        let local = try Fixtures.folder("hazard-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let url = local.appendingPathComponent("web.html")
        try Data("mine".utf8).write(to: url)
        let server = SwapServer()
        let (queue, _) = queue()
        queue.connected(try SFTPSession(transport: server.transport), server: .named("memory"))
        let row = FileItem(name: Self.name("web.html"), attributes: FileAttributes(size: UInt64(SwapServer.old.count), permissions: 0o100644))
        let id = try #require(queue.download([row], from: Self.serverPath("/srv"), to: Self.path(local)))
        #expect(await Self.eventually { Self.isDeciding(queue, id) })
        try Fixtures.appendBytes(5, to: url)

        queue.decide(.replace, forAll: false, item: id)

        #expect(await Self.eventually { Self.report(queue, id) != nil })
        #expect(Self.report(queue, id)?.failures.map(\.reason) == [.destinationChanged])
        #expect(try Data(contentsOf: url) == Data("mineAAAAA".utf8))
    }

    // MARK: The count of the totals

    @Test("Stops counting ahead once the item ended, though the server never ends its listing")
    func stopsCounting() async throws {
        let local = try Fixtures.folder("hazard-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let server = MemorySFTPServer()
        server.put(.folder, at: "/r")
        server.put(.folder, at: "/r/d")
        let endless = EndlessListing(of: "/r/d", on: server)
        let transport = ScriptedTransport { packet in endless.answer(packet) }
        let (queue, _) = queue()
        queue.connected(try SFTPSession(transport: transport), server: .named("memory"))

        // Whether the count or the walk gets the listing without an end is up to their threads: it goes on until it is the count.
        // When it is the walk, the count is the one that ends, and tells its totals.
        var ended = false
        for _ in 0..<40 where !ended {
            let id = try #require(queue.download([Self.folderRow("d")], from: Self.serverPath("/r"), to: Self.path(local)))
            #expect(await Self.eventually { Self.report(queue, id) != nil || Self.progress(queue, id)?.countedFiles != nil })
            ended = Self.report(queue, id) != nil
            queue.stop(id)
            #expect(await Self.eventually { Self.report(queue, id) != nil })
        }
        #expect(ended)

        var quiet = false
        for _ in 0..<20 where !quiet {
            let before = endless.count
            try await Task.sleep(for: .milliseconds(300))
            quiet = endless.count == before
        }
        #expect(quiet)
        transport.close()
    }
}

// Keeps the replies of the first few requests given to it while closed.
private final class CountedGate: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [[UInt8]] = []
    private var left = 0

    func keep(_ replies: [[UInt8]]) -> Bool {
        lock.withLock {
            guard left > 0 else {
                return false
            }
            left -= 1
            held += replies
            return true
        }
    }

    func open() -> [[UInt8]] {
        lock.withLock {
            left = 0
            defer { held = [] }
            return held
        }
    }

    func close(keeping count: Int) {
        lock.withLock { left = count }
    }
}

// Keeps the replies of the writes at the offsets it is told to hold, until opened.
private final class OffsetGate: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [[UInt8]] = []
    private var holds: ((UInt64) -> Bool)?

    var count: Int {
        lock.withLock { held.count }
    }

    func keep(_ replies: [[UInt8]], at offset: UInt64) -> Bool {
        lock.withLock {
            guard let holds, holds(offset) else {
                return false
            }
            held += replies
            return true
        }
    }

    func hold(_ offsets: @escaping (UInt64) -> Bool) {
        lock.withLock { holds = offsets }
    }

    func open() -> [[UInt8]] {
        lock.withLock {
            holds = nil
            defer { held = [] }
            return held
        }
    }
}

// Keeps the replies of the first request it is given, once.
private final class HeldReply: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [[UInt8]]?

    func take(_ replies: [[UInt8]]) -> Bool {
        lock.withLock {
            guard held == nil else {
                return false
            }
            held = replies
            return true
        }
    }

    var replies: [[UInt8]] {
        lock.withLock { held ?? [] }
    }
}

// Gives every second listing of a folder without an end, and counts what is asked of those.
private final class EndlessListing: @unchecked Sendable {
    private let lock = NSLock()
    private let server: MemorySFTPServer
    private let path: [UInt8]
    private var opened = 0
    private var handles: Set<[UInt8]> = []
    private var asked = 0

    init(of path: String, on server: MemorySFTPServer) {
        self.path = Array(path.utf8)
        self.server = server
    }

    var count: Int {
        lock.withLock { asked }
    }

    func answer(_ packet: [UInt8]) -> [[UInt8]] {
        let replies = server.answer(packet)
        return lock.withLock {
            switch MemorySFTPServer.decode(packet) {
            case .openDirectory(_, path)?:
                opened += 1
                if opened % 2 == 1 {
                    handles.insert(Array(replies[0].suffix(4)))
                }
                return replies
            case .readDirectory(let id, let handle)? where handles.contains(handle):
                asked += 1
                var writer = ByteWriter()
                writer.writeUInt8(104)
                writer.writeUInt32(id)
                writer.writeUInt32(1)
                writer.writeString(Array("x\(asked)".utf8))
                writer.writeString([])
                FileAttributes(permissions: 0o010644).write(to: &writer)
                return [writer.bytes]
            default:
                return replies
            }
        }
    }
}
