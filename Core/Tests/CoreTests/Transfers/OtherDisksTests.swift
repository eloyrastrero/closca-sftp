// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Suite("Downloads into disks that are not APFS", .timeLimit(.minutes(10)), .onOwnThreads)
struct OtherDisksTests {
    private static let data = Fixtures.randomBytes(3 << 20)

    private func server(_ data: [UInt8] = data) -> MemorySFTPServer {
        let server = MemorySFTPServer()
        server.put(.folder, at: "/srv")
        server.put(.file(.init(data: data)), at: "/srv/data.bin")
        server.put(.file(.init(data: [])), at: "/srv/empty")
        return server
    }

    // The names in a folder, without those macOS makes for the extended attributes on these disks.
    private func names(_ folder: URL) -> [String] {
        Fixtures.names(in: folder).filter { !$0.hasPrefix(".") }
    }

    @Test("Downloads a file and an empty one, and replaces the file", arguments: DiskImage.allCases)
    func downloads(to disk: DiskImage) throws {
        try disk.mounted { local in
            let session = try SFTPSession(transport: server().transport())

            var told: LocalIdentity?
            var seen = 0
            let file = copyOne(try .download("data.bin", from: "/srv", to: local), session: session) { event in
                switch event {
                case .partial(_, let identity):
                    told = identity
                case .progress:
                    // Whoever walks the folder meanwhile has to know this file as one this copy makes.
                    if let current = Fixtures.identity(local.appendingPathComponent("data.bin.part")) {
                        seen += 1
                        #expect(told == current)
                    }
                default:
                    break
                }
            }
            #expect(seen > 0)
            let empty = copyOne(try .download("empty", from: "/srv", to: local), session: session)

            let identity = try #require(Fixtures.identity(local.appendingPathComponent("data.bin")))
            #expect(try file.get().placed == identity)
            #expect(try empty.get().placed == Fixtures.identity(local.appendingPathComponent("empty")))
            #expect(try Data(contentsOf: local.appendingPathComponent("data.bin")) == Data(Self.data))
            #expect(names(local) == ["data.bin", "empty"])

            let newer = Fixtures.randomBytes(1 << 20)
            let again = copyOne(
                try .download("data.bin", from: "/srv", to: local, replacing: .local(identity)),
                session: try SFTPSession(transport: server(newer).transport())
            )

            #expect(throws: Never.self) { try again.get() }
            #expect(try Data(contentsOf: local.appendingPathComponent("data.bin")) == Data(newer))
            #expect(names(local) == ["data.bin", "empty"])
        }
    }

    @Test("Two copies of the same file at once, in one run or in two, never write the same partial file", arguments: DiskImage.allCases, [false, true])
    func keepsTwoCopiesApart(on disk: DiskImage, inOneRun: Bool) throws {
        try disk.mounted { local in
            let server = server()
            let transport = server.transport()
            let session = try SFTPSession(transport: transport)
            let request = try CopyRequest.download("data.bin", from: "/srv", to: local, resume: true)
            let isPartialOfTwo = { names(local) == ["data.bin.1.part", "data.bin.part"] }
            var results: [Result<CopyOutcome, CopyError>] = []
            var seenTwo = false
            if inOneRun {
                var left = 2
                CopyRunner(session: session, limits: .standard).run(next: {
                    left -= 1
                    return left >= 0 ? (request, UInt64(left)) : nil
                }, control: CopyControl()) { event in
                    seenTwo = seenTwo || isPartialOfTwo()
                    if case .finished(_, let result) = event { results.append(result) }
                }
            } else {
                let first = copyOne(request, session: session) { event in
                    if case .progress = event, results.isEmpty {
                        results.append(copyOne(request, session: try! SFTPSession(transport: self.server().transport())) { _ in
                            seenTwo = seenTwo || isPartialOfTwo()
                        })
                    }
                }
                results.append(first)
            }

            #expect(seenTwo)
            #expect(results.count == 2)
            #expect(results.count { $0 == .failure(.destinationExists) } == 1)
            #expect(try Data(contentsOf: local.appendingPathComponent("data.bin")) == Data(Self.data))
            #expect(names(local) == ["data.bin"])
        }
    }

    @Test("Stopped, removes its partial file; paused, keeps it and goes on from it", arguments: DiskImage.allCases)
    func stopsAndResumes(on disk: DiskImage) throws {
        try disk.mounted { local in
            let data = Fixtures.randomBytes(12 << 20)
            let session = try SFTPSession(transport: server(data).transport())
            let request = try CopyRequest.download("data.bin", from: "/srv", to: local, resume: true)
            let stopping = CopyControl()

            let stopped = copyOne(request, session: session, control: stopping) { if case .progress = $0 { stopping.stop() } }

            #expect(stopped == .failure(.stopped))
            #expect(names(local).isEmpty)

            let pausing = CopyControl()
            let paused = copyOne(request, session: session, control: pausing) { event in
                if case .progress(_, let confirmed) = event, confirmed >= 6 << 20 { pausing.pause() }
            }
            #expect(paused == .failure(.stopped))
            #expect(names(local) == ["data.bin.part"])
            var first: UInt64?
            let resumed = copyOne(request, session: session) { event in
                if case .progress(_, let confirmed) = event { first = first ?? confirmed }
            }

            #expect(throws: Never.self) { try resumed.get() }
            #expect(try #require(first) >= 1 << 20)
            #expect(try Data(contentsOf: local.appendingPathComponent("data.bin")) == Data(data))
            #expect(names(local) == ["data.bin"])
        }
    }
}
