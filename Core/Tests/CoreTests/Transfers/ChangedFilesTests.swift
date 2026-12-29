// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os
import Testing
@testable import Core

@Suite("Files that change while they are copied, or are cut halfway", .timeLimit(.minutes(10)), .onOwnThreads)
struct ChangedFilesTests {
    private static let old = Fixtures.randomBytes(2 << 20)
    private static let new = Fixtures.randomBytes(5 << 20)

    enum Change: CaseIterable, Sendable {
        case sameSize, shorter, longer, onlyTheDate, sameSecond, withoutDates, withoutAnswer
    }

    @Test("Never places a download of a file written meanwhile, unless it grew or the server does not tell", arguments: Change.allCases)
    func refusesAMixture(change: Change) throws {
        let local = try Fixtures.folder("changed-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let server = MemorySFTPServer()
        server.put(.folder, at: "/srv")
        server.put(.file(.init(data: Self.old, modified: 1_700_000_000)), at: "/srv/db")
        server.reportsTimes = change != .withoutDates
        let after: (data: [UInt8], modified: UInt32) = switch change {
        case .sameSize, .withoutDates, .withoutAnswer: (Array(Self.new.prefix(Self.old.count)), 1_700_009_999)
        case .shorter: (Array(Self.new.prefix(1_000)), 1_700_009_999)
        case .longer: (Self.old + [1, 2, 3], 1_700_009_999)
        case .onlyTheDate: (Self.old, 1_600_000_000)
        case .sameSecond: (Array(Self.new.prefix(Self.old.count)), 1_700_000_000)
        }
        let transport = ScriptedTransport { packet in
            guard case .fileStat(let id, _)? = MemorySFTPServer.decode(packet),
                  server.requests.contains(where: { if case .fileStat = $0 { return true }; return false }) else {
                return server.answer(packet)
            }
            server.put(.file(.init(data: after.data, modified: after.modified)), at: "/srv/db")
            return change == .withoutAnswer ? [[101] + withUnsafeBytes(of: id.bigEndian, Array.init) + [0, 0, 0, 4, 0, 0, 0, 0, 0, 0, 0, 0]] : server.answer(packet)
        }

        let result = copyOne(try .download("db", from: "/srv", to: local), session: try SFTPSession(transport: transport))

        switch change {
        case .sameSize, .shorter, .onlyTheDate:
            #expect(result == .failure(.sourceChanged))
            #expect(Fixtures.names(in: local).isEmpty)
        case .longer, .sameSecond, .withoutDates, .withoutAnswer:
            #expect(throws: Never.self) { try result.get() }
            #expect(Fixtures.names(in: local) == ["db"])
        }
        #expect(server.openHandles == 0)
    }

    @Test("Reads to its end a file that says it has no bytes and has them, as those of /proc")
    func readsAFileThatClaimsToBeEmpty() throws {
        let local = try Fixtures.folder("changed-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let server = MemorySFTPServer()
        server.claimedSize = 0
        server.put(.folder, at: "/proc")
        server.put(.file(.init(data: Self.old)), at: "/proc/cpuinfo")

        let result = copyOne(try .download("cpuinfo", from: "/proc", to: local), session: try SFTPSession(transport: server.transport()))

        #expect(try result.get().bytes == UInt64(Self.old.count))
        #expect(try Data(contentsOf: local.appendingPathComponent("cpuinfo")) == Data(Self.old))
    }

    @Test("Asks for one read only of a file that is empty, even with little room on the disk")
    func readsAnEmptyFileOnce() throws {
        let local = try Fixtures.folder("changed-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let server = MemorySFTPServer()
        server.put(.folder, at: "/srv")
        server.put(.file(.init(data: [])), at: "/srv/empty")

        let result = copyOne(try .download("empty", from: "/srv", to: local), session: try SFTPSession(transport: server.transport()), freeSpace: { _ in
            CopyRunner.DiskSpace(free: 21 << 20, total: 1 << 30)
        })

        #expect(try result.get().bytes == 0)
        #expect(server.requests.filter { if case .read = $0 { return true }; return false }.count == 1)
        #expect(Fixtures.names(in: local) == ["empty"])
    }

    @Test("Never replaces a file of this Mac that was written after it was seen, before or while its new version comes", arguments: [false, true])
    func keepsAFileWrittenHere(meanwhile: Bool) throws {
        let local = try Fixtures.folder("changed-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let url = local.appendingPathComponent("notes.txt")
        try Data("mine".utf8).write(to: url)
        let server = MemorySFTPServer()
        server.put(.folder, at: "/srv")
        server.put(.file(.init(data: Self.old)), at: "/srv/notes.txt")
        let folder = try LocalFolder(opening: Array(local.path.utf8))
        let seen = try #require(try folder.entry(named: Fixtures.name("notes.txt")))
        var request = try CopyRequest.download("notes.txt", from: "/srv", to: local, replacing: .local(seen.identity))
        let modified = try #require(seen.modified)
        request.expectedDestination = FileAttributes(size: seen.size, times: .init(accessed: 0, modified: modified))
        if !meanwhile {
            try Fixtures.setModified(url, 1_600_000_000)
        }
        var written = false

        let result = copyOne(request, session: try SFTPSession(transport: server.transport())) { event in
            if meanwhile, !written, case .progress = event {
                written = true
                try? Fixtures.appendBytes(5, to: url)
            }
        }

        #expect(result == .failure(.destinationChanged))
        #expect(try Data(contentsOf: url) == Data(("mine" + (meanwhile ? "AAAAA" : "")).utf8))
        #expect(Fixtures.names(in: local) == ["notes.txt"])
        #expect(server.requests.isEmpty == !meanwhile)
    }

    // MARK: Writing over a file

    private struct Overwrite {
        let local: URL
        let server = MemorySFTPServer()
        let request: CopyRequest

        init() throws {
            local = try Fixtures.folder("overwrite-local")
            try Data(ChangedFilesTests.new).write(to: local.appendingPathComponent("site.db"))
            server.refusesTemporaryFiles = true
            server.put(.folder, at: "/srv")
            server.put(.file(.init(data: ChangedFilesTests.old)), at: "/srv/site.db")
            request = try .upload("site.db", from: local, to: "/srv", replacing: .remote)
        }

        var data: [UInt8]? {
            if case .file(let file)? = server.node(at: "/srv/site.db") { return file.data }
            return nil
        }
    }

    @Test("Pausing an upload that writes over the file ends it first", arguments: [false, true])
    func endsWritingOverBeforePausing(asItOpens: Bool) throws {
        let bench = try Overwrite()
        defer { try? FileManager.default.removeItem(at: bench.local) }
        let control = CopyControl()
        let transport = ScriptedTransport { packet in
            if asItOpens, case .open(_, _, let flags, _)? = MemorySFTPServer.decode(packet), flags.contains(.truncate) {
                control.pause()
                Thread.sleep(forTimeInterval: 0.2)
            }
            return bench.server.answer(packet)
        }

        let result = copyOne(bench.request, session: try SFTPSession(transport: transport), control: control) { event in
            if case .progress = event { control.pause() }
        }

        #expect(try result.get().wroteInPlace)
        #expect(bench.data == Self.new)
    }

    @Test("Paused before it empties the file it would write over, leaves it as it was")
    func pausesBeforeWritingOver() throws {
        let bench = try Overwrite()
        defer { try? FileManager.default.removeItem(at: bench.local) }
        let control = CopyControl()
        let server = bench.server
        let destination = Array("/srv/site.db".utf8)
        let looks = OSAllocatedUnfairLock(initialState: 0)
        server.holdsReplies = { request in
            guard case .linkStat(_, destination) = request else {
                return false
            }
            return looks.withLock { $0 += 1; return $0 } == 2
        }
        let transport = server.transport()
        let runner = CopyRunner(session: try SFTPSession(transport: transport), limits: .standard, silenceNotice: 0.1)
        var pending: CopyRequest? = bench.request
        var silences = 0
        var result: Result<CopyOutcome, CopyError>?

        // While the last look before the OPEN is not answered, the copy says the server is silent, now and then: it is
        // paused the first time, and by the second it has seen it.
        runner.run(next: {
            defer { pending = nil }
            return pending.map { (request: $0, tag: UInt64(7)) }
        }, control: control) { event in
            switch event {
            case .silent where server.heldCount == 1:
                silences += 1
                silences == 1 ? control.pause() : transport.release(server.takeHeld())
            case .finished(7, let finished):
                result = finished
            default:
                break
            }
        }

        #expect(silences == 2)
        #expect(result == .failure(.stopped))
        #expect(bench.data == Self.old)
    }

    @Test("Stopping an upload that writes over the file, or losing the connection, says it was left halfway", arguments: [false, true])
    func saysWhatWasLeftHalfway(stopping: Bool) throws {
        let bench = try Overwrite()
        defer { try? FileManager.default.removeItem(at: bench.local) }
        let control = CopyControl()
        let transport = bench.server.transport()

        let result = copyOne(bench.request, session: try SFTPSession(transport: transport), control: control) { event in
            if case .progress = event { stopping ? control.stop() : transport.close() }
        }

        #expect(result == .failure(.leftHalfway))
        #expect(bench.data != Self.old && bench.data != Self.new)
    }

    // MARK: An OPEN nobody waits for

    @Test("Closes on the server what an OPEN abandoned by a stop opened", arguments: [CopyRequest.Direction.download, .upload])
    func closesWhatAnAbandonedOpenOpened(direction: CopyRequest.Direction) throws {
        let local = try Fixtures.folder("changed-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Data([1]).write(to: local.appendingPathComponent("up"))
        let server = MemorySFTPServer()
        server.put(.folder, at: "/srv")
        server.put(.file(.init(data: Self.old)), at: "/srv/down")
        let control = CopyControl()
        server.holdsReplies = { if case .open = $0 { control.stop(); return true }; return false }
        let transport = server.transport()
        let session = try SFTPSession(transport: transport)

        let result = copyOne(
            try direction == .download ? .download("down", from: "/srv", to: local) : .upload("up", from: local, to: "/srv"),
            session: session, control: control
        )
        #expect(result == .failure(.stopped))
        #expect(server.openHandles == 1)
        transport.release(server.takeHeld())

        let deadline = Date().addingTimeInterval(patience)
        while server.openHandles > 0, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        #expect(server.openHandles == 0)
        #expect(server.paths == ["/srv", "/srv/down"])
        session.close()
    }
}
