// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

@Suite("Downloads larger than the server listed", .timeLimit(.minutes(10)))
@MainActor
struct TransferOversizedTests {
    @MainActor
    private final class Log {
        var lines: [String] = []
    }

    // A server with a folder to download, and the queue connected to it.
    @MainActor
    private struct Bench {
        static let limit = 100_000

        let server = MemorySFTPServer()
        let transport: ScriptedTransport
        let session: SFTPSession
        let queue: TransferQueue
        let log = Log()
        let local: URL

        // The server lists no sizes, so that every file is downloaded up to `limit` bytes.
        init(small: [String] = [], large: [String] = []) throws {
            local = try Fixtures.folder("oversized-local")
            server.reportsSize = false
            server.put(.folder, at: "/srv")
            for name in small {
                server.put(.file(.init(data: Fixtures.randomBytes(1_000))), at: "/srv/" + name)
            }
            for name in large {
                server.put(.file(.init(data: Fixtures.randomBytes(2 * Self.limit))), at: "/srv/" + name)
            }
            transport = server.transport()
            session = try SFTPSession(transport: transport)
            let log = log
            queue = TransferQueue(
                local: PaneModel(worker: Worker(name: "oversized local pane")),
                remote: PaneModel(worker: Worker(name: "oversized remote pane")),
                log: { log.lines.append($0) }, silenceNotice: CopyRunner.silenceNotice, unknownSizeLimit: UInt64(Self.limit)
            )
            queue.connected(session, server: .named("memory"))
        }

        func download() throws -> TransferQueue.ID {
            let row = FileItem(name: Fixtures.name("srv"), attributes: FileAttributes(permissions: 0o040755))
            return try #require(queue.download([row], from: .root, to: FilePath(absolute: Array(local.path.utf8))!))
        }

        var state: TransferQueue.State? {
            queue.items.first?.state
        }

        var question: TransferQueue.Oversized? {
            if case .askingOversized(let files) = state { files } else { nil }
        }

        var report: TransferQueue.Report? {
            switch state {
            case .finished(let report), .stopped(let report): report
            default: nil
            }
        }

        // The names in the folder downloaded, partial files included.
        var names: [String] {
            Fixtures.names(in: local.appendingPathComponent("srv")).sorted()
        }

        func holds(_ name: String) throws -> Bool {
            guard case .file(let file)? = server.node(at: "/srv/" + name) else {
                return false
            }
            return try Data(contentsOf: local.appendingPathComponent("srv/" + name)) == Data(file.data)
        }

        func close() {
            session.close()
            try? FileManager.default.removeItem(at: local)
        }
    }

    private static func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(patience)
        while !condition() {
            guard Date() < deadline else {
                return false
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    @Test("Lets a file grow to twice its size or 64 MiB more, and one of size unknown or 0 up to 1 GiB", arguments: [
        (nil, 1 << 30),
        (0, 1 << 30),
        (1, 64 << 20 | 1),
        (10 << 20, 74 << 20),
        (64 << 20, 128 << 20),
        (1 << 30, 2 << 30),
        (.max, .max),
    ] as [(UInt64?, UInt64)])
    func limits(listed: UInt64?, limit: UInt64) {
        #expect(TransferRun.byteLimit(listed: listed) == limit)
    }

    @Test("Stops a download that outgrows what the server listed, and keeps nothing of it")
    func stopsAnEndlessFile() async throws {
        let bench = try Bench(small: ["log"])
        defer { bench.close() }
        bench.server.reportsSize = true
        bench.server.listedSize = 1 << 20
        bench.server.fileStatHidesSize = true
        bench.server.endless = true

        _ = try bench.download()

        #expect(await Self.eventually { bench.question != nil })
        #expect(bench.question == .init(names: ["srv/log"], count: 1))
        let furthest = bench.server.requests.reduce(UInt64(0)) { furthest, request in
            if case .read(_, _, let offset, let length) = request { max(furthest, offset + UInt64(length)) } else { furthest }
        }
        #expect(furthest == 65 << 20 | 1)
        #expect(bench.names.isEmpty)
    }

    @Test("Copies a file that grew within its allowance without asking")
    func copiesAFileThatGrew() async throws {
        let bench = try Bench(large: ["log"])
        defer { bench.close() }
        bench.server.reportsSize = true
        bench.server.listedSize = 10

        _ = try bench.download()

        #expect(await Self.eventually { bench.report != nil })
        #expect(bench.report?.done == 1)
        #expect(try bench.holds("log"))
    }

    @Test("Asks once for the files that outgrew their listing, after the rest is done, naming five at most")
    func asksOnceAtTheEnd() async throws {
        let large = (1...7).map { "large\($0)" }
        let bench = try Bench(small: ["a", "z"], large: large)
        defer { bench.close() }

        let id = try bench.download()

        #expect(await Self.eventually { bench.question != nil })
        #expect(bench.question?.count == 7)
        #expect(bench.question?.names.count == 5)
        #expect(bench.question?.names.allSatisfy { $0.hasPrefix("srv/large") } == true)
        #expect(bench.names == ["a", "z"])
        #expect(bench.queue.items.first?.progress.filesDone == 2)
        #expect(bench.queue.isBusy)
        #expect(bench.queue.hasCopyUnderway)
        #expect(bench.queue.current?.id == id)
    }

    @Test("Downloads them without a limit once told to")
    func downloadsThem() async throws {
        let bench = try Bench(small: ["a"], large: ["large1", "large2"])
        defer { bench.close() }
        let id = try bench.download()
        #expect(await Self.eventually { bench.question != nil })

        bench.queue.decideOversized(true, item: id + 1)
        // Taken for this item, the copy would go on by itself in much less.
        try await Task.sleep(for: .milliseconds(300))
        #expect(bench.question != nil)
        bench.queue.decideOversized(true, item: id)

        #expect(await Self.eventually { bench.report != nil })
        #expect(bench.report == .init(done: 3, skipped: 0, omitted: 0, failures: [], failureCount: 0, stopped: false, lostConnection: false))
        #expect(bench.names == ["a", "large1", "large2"])
        #expect(try bench.holds("large1") && bench.holds("large2"))
        #expect(bench.queue.items.first?.progress.filesDone == 3)
        #expect(bench.queue.items.first?.progress.confirmedBytes == UInt64(1_000 + 4 * Bench.limit))
    }

    @Test("Leaves them and says so in the report once told not to")
    func leavesThem() async throws {
        let bench = try Bench(small: ["a"], large: ["large"])
        defer { bench.close() }
        let id = try bench.download()
        #expect(await Self.eventually { bench.question != nil })

        bench.queue.decideOversized(false, item: id)

        #expect(await Self.eventually { bench.report != nil })
        #expect(bench.report?.done == 1)
        #expect(bench.report?.failures == [.init(name: "srv/large", reason: .largerThanListed)])
        #expect(bench.names == ["a"])
        #expect(bench.queue.items.first?.progress.filesDone == 2)
        #expect(bench.log.lines.contains(#"Could not download "srv/large": much larger than the server listed it"#))
    }

    // The bytes of the files downloaded past what the server listed, whatever is in each.
    private static func excess(_ bench: Bench) -> Int {
        bench.names.reduce(0) { $0 + ((try? Data(contentsOf: bench.local.appendingPathComponent("srv/" + $1)).count) ?? 0) }
    }

    @Test("Once all the files have gone past their sizes by the limit, keeps the next ones to theirs and asks about them")
    func boundsTheExcessOfAll() async throws {
        let bench = try Bench()
        defer { bench.close() }
        bench.server.reportsSize = true
        bench.server.claimedSize = 0
        let files = 200
        for index in 0..<files {
            bench.server.put(.file(.init(data: Fixtures.randomBytes(20_000))), at: String(format: "/srv/f%03d", index))
        }
        bench.server.put(.file(.init(data: [])), at: "/srv/zero")

        let id = try bench.download()

        #expect(await Self.eventually { bench.question != nil || bench.report != nil })
        let question = try #require(bench.question)
        // Those that were being copied as the limit was passed end; the empty one needs nothing.
        let most = Bench.limit + (SFTPLimits.standard.leavingRoomForEditing.openFiles + 1) * 20_000
        #expect(Self.excess(bench) > Bench.limit)
        #expect(Self.excess(bench) <= most)
        #expect(question.count == files + 1 - bench.names.count)
        #expect(bench.names.contains("zero"))

        bench.queue.decideOversized(true, item: id)

        #expect(await Self.eventually { bench.report != nil })
        #expect(bench.report?.done == files + 1)
        #expect(bench.report?.failureCount == 0)
    }

    @Test("Counts what went past the sizes before a pause, and not what the person chose to download whatever it measures")
    func keepsTheExcessThroughAPause() async throws {
        let bench = try Bench()
        defer { bench.close() }
        bench.server.reportsSize = true
        bench.server.claimedSize = 0
        for name in ["a", "b", "c"] {
            bench.server.put(.file(.init(data: Fixtures.randomBytes(40_000))), at: "/srv/" + name)
        }
        bench.server.put(.file(.init(data: Fixtures.randomBytes(2 * Bench.limit))), at: "/srv/large")
        let id = try bench.download()
        #expect(await Self.eventually { bench.question != nil })
        #expect(bench.names == ["a", "b", "c"])
        bench.queue.pause(id)
        #expect(await Self.eventually { bench.state == .paused })
        for name in ["a", "b", "c"] {
            try FileManager.default.removeItem(at: bench.local.appendingPathComponent("srv/" + name))
            bench.server.remove(at: "/srv/" + name)
        }
        bench.server.put(.file(.init(data: Fixtures.randomBytes(40_000))), at: "/srv/d")

        bench.queue.resume(id)

        #expect(await Self.eventually { bench.question != nil })
        #expect(bench.question?.names.sorted() == ["srv/d", "srv/large"])
        #expect(bench.names.isEmpty)
    }

    @Test("Keeps so many files to ask about and no more: the rest fail")
    func boundsWhatItKeeps() async throws {
        let count = TransferRun.oversizedKept + 3
        let bench = try Bench(small: (0..<count).map { "f\($0)" })
        defer { bench.close() }
        bench.server.reportsSize = true
        bench.server.listedSize = 10
        bench.server.claimedSize = 1 << 40

        let id = try bench.download()

        #expect(await Self.eventually { bench.question != nil })
        #expect(bench.question?.count == TransferRun.oversizedKept)
        #expect(bench.queue.items.first?.progress.filesDone == 3)
        bench.queue.decideOversized(false, item: id)
        #expect(await Self.eventually { bench.report != nil })
        #expect(bench.report?.failureCount == count)
    }

    @Test("Ends the question when the connection is lost")
    func endsWhenLost() async throws {
        let bench = try Bench(large: ["large"])
        defer { bench.close() }
        _ = try bench.download()
        #expect(await Self.eventually { bench.question != nil })

        bench.queue.connectionLost()

        #expect(await Self.eventually { bench.state == .interrupted })
        #expect(!bench.queue.hasCopyUnderway)
    }

    @Test("Ends the question when stopped")
    func endsWhenStopped() async throws {
        let bench = try Bench(large: ["large"])
        defer { bench.close() }
        let id = try bench.download()
        #expect(await Self.eventually { bench.question != nil })

        bench.queue.stop(id)

        #expect(await Self.eventually { bench.report != nil })
        #expect(bench.report?.stopped == true)
        #expect(bench.names.isEmpty)
    }

    @Test("Keeps the question through a pause: it is asked again once the copy goes on")
    func keepsThroughAPause() async throws {
        let bench = try Bench(large: ["large"])
        defer { bench.close() }
        let id = try bench.download()
        #expect(await Self.eventually { bench.question != nil })
        let asked = bench.question

        bench.queue.pause(id)
        #expect(await Self.eventually { bench.state == .paused })
        #expect(bench.queue.isBusy)
        bench.queue.resume(id)

        #expect(await Self.eventually { bench.question != nil })
        #expect(bench.question == asked)
        bench.queue.decideOversized(true, item: id)
        #expect(await Self.eventually { bench.report != nil })
        #expect(try bench.holds("large"))
    }

    @Test("Does not ask again about a file it was told to download when the copy is paused and goes on")
    func remembersThroughAPause() async throws {
        let bench = try Bench(large: ["large"])
        defer { bench.close() }
        let id = try bench.download()
        #expect(await Self.eventually { bench.question != nil })
        bench.server.holdsReads = { _ in true }
        bench.queue.decideOversized(true, item: id)
        #expect(await Self.eventually { bench.server.heldCount > 0 })
        bench.queue.pause(id)
        bench.server.holdsReads = nil
        bench.transport.release(bench.server.takeHeld())
        #expect(await Self.eventually { bench.state == .paused })

        bench.queue.resume(id)

        #expect(await Self.eventually { bench.report != nil || bench.question != nil })
        #expect(bench.report?.done == 1)
        #expect(try bench.holds("large"))
    }
}
