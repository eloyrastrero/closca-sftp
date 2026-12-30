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

    @Test("Compares the start, two pieces inside and the end of what was downloaded, or all of it if it is small", arguments: [
        (1, [0..<1]),
        (32_769, [0..<32_768, 32_768..<32_769]),
        (131_072, [0..<32_768, 32_768..<65_536, 65_536..<98_304, 98_304..<131_072]),
        (3_032_768, [0..<32_768, 1_000_000..<1_032_768, 2_000_000..<2_032_768, 3_000_000..<3_032_768]),
    ] as [(UInt64, [Range<UInt64>])])
    func samples(size: UInt64, pieces: [Range<UInt64>]) {
        #expect(FileDownload.samples(of: size, atMost: FileDownload.sampleSize) == pieces)
    }

    enum Growth: CaseIterable, Sendable {
        case atItsEnd, start, inside, furtherInside, lastByte, everything
    }

    // Downloads a file that grows once it is all asked for, the way given.
    private func downloadGrowing(
        _ growth: Growth, into local: URL, answer: @escaping @Sendable (MemorySFTPServer, [UInt8]) -> [[UInt8]] = { $0.answer($1) }
    ) throws -> (result: Result<CopyOutcome, CopyError>, server: MemorySFTPServer) {
        let size = Self.old.count
        var after = growth == .everything ? Self.new : Self.old + Fixtures.randomBytes(1_000)
        let third = (size - FileDownload.sampleSize) / 3
        switch growth {
        case .atItsEnd, .everything: break
        case .start: after[0] ^= 0xFF
        case .inside: after[third + 5] ^= 0xFF
        case .furtherInside: after[2 * third + 5] ^= 0xFF
        case .lastByte: after[size - 1] ^= 0xFF
        }
        let server = MemorySFTPServer()
        server.put(.folder, at: "/srv")
        server.put(.file(.init(data: Self.old, modified: 1_700_000_000)), at: "/srv/log")
        let grown = MemorySFTPServer.Node.file(.init(data: after, modified: 1_700_009_999))
        let transport = ScriptedTransport { packet in
            // The one byte past the end is asked for once the rest is.
            if case .read(_, _, UInt64(size), 1)? = MemorySFTPServer.decode(packet) {
                server.put(grown, at: "/srv/log")
            }
            return answer(server, packet)
        }
        return (copyOne(try .download("log", from: "/srv", to: local), session: try SFTPSession(transport: transport)), server)
    }

    @Test("Places a file that grew while it was downloaded only if what was downloaded is still what the server has", arguments: Growth.allCases)
    func comparesWhatGrew(growth: Growth) throws {
        let local = try Fixtures.folder("changed-local")
        defer { try? FileManager.default.removeItem(at: local) }

        let (result, server) = try downloadGrowing(growth, into: local)

        if growth == .atItsEnd {
            #expect(try result.get().grew)
            #expect(try Data(contentsOf: local.appendingPathComponent("log")) == Data(Self.old))
        } else {
            #expect(result == .failure(.sourceChanged))
            #expect(Fixtures.names(in: local).isEmpty)
        }
        #expect(server.openHandles == 0)
        let asked = server.requests.reduce(0) { if case .read(_, _, _, let length) = $1 { $0 + Int(length) } else { $0 } }
        #expect(asked == Self.old.count + 1 + 4 * FileDownload.sampleSize)
    }

    @Test("Never places a file that was written again, larger, halfway through its download")
    func refusesALargerMixture() throws {
        let local = try Fixtures.folder("changed-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let server = MemorySFTPServer()
        server.put(.folder, at: "/srv")
        server.put(.file(.init(data: Self.old, modified: 1_700_000_000)), at: "/srv/db")
        let transport = ScriptedTransport { packet in
            if case .read(_, _, 1_048_576, _)? = MemorySFTPServer.decode(packet) {
                server.put(.file(.init(data: Self.new, modified: 1_700_009_999)), at: "/srv/db")
            }
            return server.answer(packet)
        }

        let result = copyOne(try .download("db", from: "/srv", to: local), session: try SFTPSession(transport: transport))

        #expect(result == .failure(.sourceChanged))
        #expect(Fixtures.names(in: local).isEmpty)
    }

    enum Unanswered: CaseIterable, Sendable {
        case refusesToOpen, refusesToRead, readsNothing, lost
    }

    @Test("Does not place a file that grew when what was downloaded cannot be compared, and keeps it only if the connection was lost", arguments: Unanswered.allCases)
    func placesNothingItCannotCompare(why: Unanswered) throws {
        let local = try Fixtures.folder("changed-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let opens = OSAllocatedUnfairLock(initialState: 0)

        let (result, _) = try downloadGrowing(.atItsEnd, into: local) { server, packet in
            let refusal = { (id: UInt32) in [[101] + withUnsafeBytes(of: id.bigEndian, Array.init) + [0, 0, 0, 4, 0, 0, 0, 0, 0, 0, 0, 0]] as [[UInt8]] }
            switch MemorySFTPServer.decode(packet) {
            case .open(let id, _, _, _)?:
                let count = opens.withLock { $0 += 1; return $0 }
                if count == 2, why == .refusesToOpen { return refusal(id) }
                // An answer that is not one ends the conversation.
                if count == 2, why == .lost { return [[255]] }
            case .read(let id, _, _, _)? where opens.withLock({ $0 }) == 2:
                if why == .refusesToRead { return refusal(id) }
                if why == .readsNothing { return [[103] + withUnsafeBytes(of: id.bigEndian, Array.init) + [0, 0, 0, 0]] }
            default:
                break
            }
            return server.answer(packet)
        }

        if why == .lost {
            guard case .failure(.remote) = result else {
                Issue.record("it was \(result)")
                return
            }
            #expect(Fixtures.names(in: local) == ["log.part"])
        } else {
            #expect(result == .failure(.sourceChanged))
            #expect(Fixtures.names(in: local).isEmpty)
        }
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

    enum Trouble: CaseIterable, Sendable {
        case writeRefused, sourceChanged, writesLost, closeRefused
    }

    @Test("Says the file was left halfway, and why, when writing over it fails for any reason", arguments: Trouble.allCases)
    func saysWhyItWasLeftHalfway(trouble: Trouble) throws {
        let bench = try Overwrite()
        defer { try? FileManager.default.removeItem(at: bench.local) }
        let server = bench.server
        let file = bench.local.appendingPathComponent("site.db")
        bench.server.losesWrites = trouble == .writesLost
        bench.server.refusesClosing = trouble == .closeRefused
        let transport = ScriptedTransport { packet in
            // As a full disk or a quota.
            if trouble == .writeRefused, case .write(let id, _, let offset, _)? = MemorySFTPServer.decode(packet), offset >= 1 << 20 {
                return [[101] + withUnsafeBytes(of: id.bigEndian, Array.init) + [0, 0, 0, 4, 0, 0, 0, 0, 0, 0, 0, 0]]
            }
            return server.answer(packet)
        }
        var events: [CopyRunner.Event] = []

        let result = copyOne(bench.request, session: try SFTPSession(transport: transport)) { event in
            if trouble == .sourceChanged, events.count == 1 { try? Fixtures.appendBytes(5, to: file) }
            events.append(event)
        }

        let reason: CopyError = switch trouble {
        case .writeRefused, .closeRefused: .remote(.status(code: .failure, message: []))
        case .sourceChanged: .sourceChanged
        case .writesLost: .sizeMismatch
        }
        #expect(result == .failure(.failedHalfway(reason)))
        #expect(bench.data != Self.old)
        #expect(!events.contains(.serverUntouched(tag: 7)))
    }

    @Test("Does not say a file was left halfway when the server refused to open it to write over it")
    func saysNothingOfAFileNotOpened() throws {
        let bench = try Overwrite()
        defer { try? FileManager.default.removeItem(at: bench.local) }
        let server = bench.server
        let transport = ScriptedTransport { packet in
            if case .open(let id, _, let flags, _)? = MemorySFTPServer.decode(packet), flags.contains(.truncate) {
                return [[101] + withUnsafeBytes(of: id.bigEndian, Array.init) + [0, 0, 0, 3, 0, 0, 0, 0, 0, 0, 0, 0]]
            }
            return server.answer(packet)
        }
        var untouched = false

        let result = copyOne(bench.request, session: try SFTPSession(transport: transport)) { untouched = untouched || $0 == .serverUntouched(tag: 7) }

        #expect(result == .failure(.remote(.status(code: .permissionDenied, message: []))))
        #expect(untouched)
        #expect(bench.data == Self.old)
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
