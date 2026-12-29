// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Suite("A partial file is written by one copy at a time", .timeLimit(.minutes(10)), .onOwnThreads)
struct PartialLockTests {
    private static let size = 1 << 20
    private static let modified: UInt32 = 1_700_000_000

    private func folder() throws -> URL {
        try Fixtures.folder("lock-local")
    }

    private func server(_ data: [UInt8]) -> MemorySFTPServer {
        let server = MemorySFTPServer()
        server.put(.folder, at: "/srv")
        server.put(.file(.init(data: data, modified: Self.modified)), at: "/srv/data.bin")
        return server
    }

    // Leaves a partial file with our mark, as a copy that was paused, that holds the first bytes of the original.
    private func leavePartial(_ data: [UInt8], in local: URL, named name: String = "data.bin.part") throws -> URL {
        let url = local.appendingPathComponent(name)
        try Data(data.prefix(Self.size / 2)).write(to: url)
        let mark = ResumeRecord(size: UInt64(Self.size), modified: Self.modified, safe: UInt64(Self.size / 2)).bytes
        try #require(setxattr(url.path, ResumeRecord.attributeName, mark, mark.count, 0, 0) == 0)
        return url
    }

    private func open(_ name: String, in local: URL) throws -> PartialFile? {
        PartialFile(opening: Fixtures.name(name), in: try LocalFolder(opening: Array(local.path.utf8)))
    }

    @Test("Two copies of the same file into the same folder never write the same partial file, and stopping one leaves the other's", arguments: [false, true])
    func keepsTwoCopiesApart(stopping: Bool) throws {
        let local = try folder()
        defer { try? FileManager.default.removeItem(at: local) }
        let data = Fixtures.randomBytes(Self.size)
        let first = server(data)
        first.holdsFirstRead = true
        let transport = first.transport()
        let session = try SFTPSession(transport: transport)
        let request = try CopyRequest.download("data.bin", from: "/srv", to: local, resume: true)
        let ended = Latch<Result<CopyOutcome, CopyError>>()
        Thread.detachNewThread { ended.set(copyOne(request, session: session)) }
        let deadline = Date().addingTimeInterval(patience)
        while first.heldCount == 0, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }

        let control = CopyControl()
        let second = copyOne(request, session: try SFTPSession(transport: server(data).transport()), control: control) { event in
            if stopping, case .progress = event { control.stop() }
        }
        #expect(Fixtures.names(in: local) == (stopping ? ["data.bin.part"] : ["data.bin", "data.bin.part"]))
        transport.release(first.takeHeld())
        let result = try #require(ended.wait(until: Date().addingTimeInterval(patience)))

        if stopping {
            #expect(second == .failure(.stopped))
            #expect(throws: Never.self) { try result.get() }
        } else {
            #expect(throws: Never.self) { try second.get() }
            #expect(result == .failure(.destinationExists))
        }
        #expect(try Data(contentsOf: local.appendingPathComponent("data.bin")) == Data(data))
        #expect(Fixtures.names(in: local) == ["data.bin"])
    }

    @Test("Never offers to go on from a partial file another copy is writing, nor removes it")
    func leavesATakenPartialAlone() throws {
        let local = try folder()
        defer { try? FileManager.default.removeItem(at: local) }
        let data = Fixtures.randomBytes(Self.size)
        let url = try leavePartial(data, in: local)
        let session = try SFTPSession(transport: server(data).transport())
        let request = try CopyRequest.download("data.bin", from: "/srv", to: local)
        let taken = try #require(try open("data.bin.part", in: local))

        #expect(!request.hasPartial(size: UInt64(Self.size), modified: Self.modified, on: session))
        request.removePartial(on: session)
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(try open("data.bin.part", in: local) == nil)

        PartialFile.close(taken.descriptor)
        #expect(request.hasPartial(size: UInt64(Self.size), modified: Self.modified, on: session))
        request.removePartial(on: session)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test("Takes the next name when another copy is writing the partial file, which it neither goes on from nor cuts")
    func takesTheNextName() throws {
        let local = try folder()
        defer { try? FileManager.default.removeItem(at: local) }
        let data = Fixtures.randomBytes(Self.size)
        let url = try leavePartial(data, in: local)
        let taken = try #require(try open("data.bin.part", in: local))
        defer { PartialFile.close(taken.descriptor) }
        let server = server(data)

        let result = copyOne(try .download("data.bin", from: "/srv", to: local, resume: true), session: try SFTPSession(transport: server.transport()))

        #expect(throws: Never.self) { try result.get() }
        #expect(try Data(contentsOf: url) == Data(data.prefix(Self.size / 2)))
        #expect(try Data(contentsOf: local.appendingPathComponent("data.bin")) == Data(data))
        #expect(server.requests.contains { if case .read(_, _, 0, _) = $0 { return true }; return false })
    }

    @Test("Lets go of a partial file at once, even while a process being launched has a copy of it open")
    func letsGoOfACopiedDescriptor() throws {
        let local = try folder()
        defer { try? FileManager.default.removeItem(at: local) }
        _ = try leavePartial(Fixtures.randomBytes(Self.size), in: local)
        let taken = try #require(try open("data.bin.part", in: local))
        let copied = dup(taken.descriptor)
        defer { close(copied) }

        PartialFile.close(taken.descriptor)

        let again = try #require(try open("data.bin.part", in: local))
        PartialFile.close(again.descriptor)
    }

    @Test("Resuming without room on the disk keeps the partial file, and goes on from it once there is")
    func keepsThePartialWithoutRoom() throws {
        let local = try folder()
        defer { try? FileManager.default.removeItem(at: local) }
        let data = Fixtures.randomBytes(Self.size)
        let url = try leavePartial(data, in: local)
        let server = server(data)
        let session = try SFTPSession(transport: server.transport())
        let request = try CopyRequest.download("data.bin", from: "/srv", to: local, resume: true)

        let full = copyOne(request, session: session, freeSpace: { _ in CopyRunner.DiskSpace(free: 1_000, total: 1 << 30) })
        #expect(full == .failure(.noSpace))
        #expect(try Data(contentsOf: url) == Data(data.prefix(Self.size / 2)))
        let resumed = copyOne(request, session: session)

        #expect(throws: Never.self) { try resumed.get() }
        #expect(try Data(contentsOf: local.appendingPathComponent("data.bin")) == Data(data))
        #expect(!server.requests.contains { if case .read(_, _, 0, _) = $0 { return true }; return false })
    }

    @Test("Takes a mark that says more is safe than the file has, or than an offset can tell, as not ours", arguments: [UInt64.max, 0x8000_0000_00A0_0000, 0x10_0001] as [UInt64])
    func ignoresAnImpossibleMark(safe: UInt64) throws {
        let local = try folder()
        defer { try? FileManager.default.removeItem(at: local) }
        let data = Fixtures.randomBytes(Self.size)
        let url = local.appendingPathComponent("data.bin.part")
        try Data([1]).write(to: url)
        let mark = ResumeRecord(size: UInt64(Self.size), modified: Self.modified, safe: safe).bytes
        try #require(setxattr(url.path, ResumeRecord.attributeName, mark, mark.count, 0, 0) == 0)
        let server = server(data)
        server.endless = true

        let result = copyOne(try .download("data.bin", from: "/srv", to: local, resume: true), session: try SFTPSession(transport: server.transport()))

        #expect(throws: Never.self) { try result.get() }
        #expect(try Data(contentsOf: local.appendingPathComponent("data.bin")) == Data(data))
        #expect(try Data(contentsOf: url) == Data([1]))
    }
}
