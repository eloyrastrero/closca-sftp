// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os
import Testing
@testable import Core

@Suite("Two uploads of the same file, whose temporary files have the same name", .timeLimit(.minutes(10)), .onOwnThreads)
struct SharedTemporaryTests {
    private static let old = Array("old".utf8)
    private static let data = Fixtures.randomBytes(100_000)

    enum Way: CaseIterable, Sendable {
        case new, replacing, replacingInSteps
    }

    enum Other: CaseIterable, Sendable {
        case shorter, anotherDate, gone, link
    }

    private struct Run {
        let result: Result<CopyOutcome, CopyError>
        let server: MemorySFTPServer
        let temporary: String
    }

    // Uploads a file while, just before the server is asked about its temporary file, something else is put there.
    private func upload(_ way: Way, finding put: @escaping @Sendable (MemorySFTPServer, String) -> Void) throws -> Run {
        let local = try Fixtures.folder("shared-local")
        defer { try? FileManager.default.removeItem(at: local) }
        try Data(Self.data).write(to: local.appendingPathComponent("web.bin"))
        let server = MemorySFTPServer()
        if way == .replacingInSteps {
            server.extensions = []
        }
        server.put(.folder, at: "/srv")
        if way != .new {
            server.put(.file(.init(data: Self.old)), at: "/srv/web.bin")
        }
        let request = try CopyRequest.upload("web.bin", from: local, to: "/srv", replacing: way == .new ? nil : .remote)
        let temporary = "/srv/" + String(decoding: try #require(request.temporaryName).bytes, as: UTF8.self)
        let bytes = Array(temporary.utf8)
        let transport = ScriptedTransport { packet in
            if case .linkStat(_, bytes)? = MemorySFTPServer.decode(packet) {
                put(server, temporary)
            }
            return server.answer(packet)
        }
        return Run(result: copyOne(request, session: try SFTPSession(transport: transport)), server: server, temporary: temporary)
    }

    @Test("Never puts in place what has the name of the temporary file and is not what was written, and leaves it there", arguments: Way.allCases, Other.allCases)
    func placesOnlyWhatItWrote(way: Way, other: Other) throws {
        let theirs: MemorySFTPServer.Node? = switch other {
        case .shorter: .file(.init(data: Array(Self.data.prefix(50_000)), modified: 1_650_000_000))
        case .anotherDate: .file(.init(data: Self.data, modified: 1_650_000_000))
        case .link: .link(Array("/etc/passwd".utf8))
        case .gone: nil
        }

        let run = try upload(way) { server, temporary in
            if let theirs {
                server.put(theirs, at: temporary)
            } else {
                server.remove(at: temporary)
            }
        }

        #expect(run.result == .failure(.partialReplaced))
        #expect(run.server.node(at: run.temporary) == theirs)
        #expect(run.server.node(at: "/srv/web.bin") == (way == .new ? nil : .file(.init(data: Self.old))))
        #expect(!run.server.requests.contains {
            switch $0 {
            case .rename, .remove, .extended(_, Array("posix-rename@openssh.com".utf8), _): true
            default: false
            }
        })
    }

    @Test("Places its own temporary file, looking at it without a round trip of its own", arguments: Way.allCases)
    func placesItsOwn(way: Way) throws {
        let run = try upload(way) { _, _ in }

        #expect(throws: Never.self) { try run.result.get() }
        guard case .file(let placed)? = run.server.node(at: "/srv/web.bin") else {
            Issue.record("no file")
            return
        }
        #expect(placed.data == Self.data)
        #expect(run.server.paths == ["/srv", "/srv/web.bin"])
        let looks = run.server.requests.enumerated().filter { if case .linkStat(_, Array(run.temporary.utf8)) = $0.element { true } else { false } }
        let look = try #require(looks.first)
        #expect(looks.count == 1)
        // Sent along with the CLOSE, or with the look at the file to replace.
        let before = run.server.requests[look.offset - 1]
        if way == .new {
            guard case .close = before else {
                Issue.record("after \(before)")
                return
            }
        } else {
            #expect(before == .linkStat(id: MemorySFTPServer.id(of: before), path: Array("/srv/web.bin".utf8)))
        }
    }

    @Test("Places its file on a server that does not say its size or its date")
    func placesWithoutFacts() throws {
        let run = try upload(.new) { server, _ in
            server.reportsSize = false
            server.reportsTimes = false
        }

        #expect(throws: Never.self) { try run.result.get() }
    }

    @Test("With another upload of the same file going on as one ends, never says it is done with anything but the whole file there")
    func twoUploadsAtOnce() throws {
        let folder = try Fixtures.folder("shared")
        defer { try? FileManager.default.removeItem(at: folder) }
        let local = folder.appendingPathComponent("local")
        let remote = folder.appendingPathComponent("remote")
        for url in [local, remote] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        }
        let data = Fixtures.randomBytes(12 << 20)
        try Data(data).write(to: local.appendingPathComponent("web.bin"))
        try Data(Self.old).write(to: remote.appendingPathComponent("web.bin"))
        let benches = [try SFTPServerBench(), try SFTPServerBench()]
        let request = try CopyRequest.upload("web.bin", from: local, to: remote, replacing: .remote)
        let firstEnded = Latch<Void>()
        let secondWrites = Latch<Void>()
        let secondEnded = Latch<Void>()
        let begun = OSAllocatedUnfairLock(initialState: false)
        let second = benches[1].session

        let result = copyOne(request, session: benches[0].session) { event in
            guard case .progress = event, begun.withLock({ done in defer { done = true }; return !done }) else {
                return
            }
            Thread.detachNewThread {
                let control = CopyControl()
                _ = copyOne(request, session: second, control: control) { event in
                    if case .progress = event {
                        secondWrites.set(())
                        _ = firstEnded.wait(until: Date().addingTimeInterval(patience))
                        control.stop()
                    }
                }
                secondEnded.set(())
            }
            _ = secondWrites.wait(until: Date().addingTimeInterval(patience))
        }
        firstEnded.set(())

        #expect(secondEnded.wait(until: Date().addingTimeInterval(patience)) != nil)
        #expect(result == .failure(.partialReplaced))
        #expect(try Data(contentsOf: remote.appendingPathComponent("web.bin")) == Data(Self.old))
        benches.forEach { $0.session.close() }
    }
}
