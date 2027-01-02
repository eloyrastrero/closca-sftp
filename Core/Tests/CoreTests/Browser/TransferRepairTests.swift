// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os
import Testing
@testable import Browser
@testable import Core

@Suite("Files a copy left missing or halfway on the server", .timeLimit(.minutes(10)))
@MainActor
struct TransferRepairTests {
    @MainActor
    private final class Log {
        var lines: [String] = []
    }

    // An upload of `web.html` over the one of a `SwapServer`, and the queue it is in.
    @MainActor
    private struct Bench {
        let server: SwapServer
        let queue: TransferQueue
        let log = Log()
        let local: URL
        let id: TransferQueue.ID

        // Uploads until the connection is lost, or the item ends, having answered to replace every file, or this one alone.
        init(_ server: SwapServer, _ data: [UInt8] = SwapServer.new, others: Int = 0, forAll: Bool = true) async throws {
            self.server = server
            local = try Fixtures.folder("repair-local")
            try Data(data).write(to: local.appendingPathComponent("web.html"))
            if others > 0 {
                // Links, which are never uploaded: failures the walk finds first.
                let links = local.appendingPathComponent("a")
                try FileManager.default.createDirectory(at: links, withIntermediateDirectories: false)
                for index in 0..<others {
                    try FileManager.default.createSymbolicLink(atPath: links.appendingPathComponent("l\(index)").path, withDestinationPath: "/nowhere")
                }
            }
            let log = log
            queue = TransferQueue(
                local: PaneModel(worker: Worker(name: "repair local pane")), remote: PaneModel(worker: Worker(name: "repair remote pane")),
                log: { log.lines.append($0) }
            )
            queue.connected(try SFTPSession(transport: server.transport), server: .named("memory"))
            var rows: [FileItem] = []
            try LocalDirectory().list(FilePath(absolute: Array(local.path.utf8))!) { rows += $0 }
            rows.sort { $0.displayName < $1.displayName }
            id = try #require(queue.upload(rows, from: FilePath(absolute: Array(local.path.utf8))!, to: FilePath(absolute: Array("/srv".utf8))!))
            #expect(await eventually { isDeciding })
            queue.decide(.replace, forAll: forAll, item: id)
            #expect(await eventually { state == .interrupted || report != nil })
        }

        var state: TransferQueue.State? {
            queue.items.first?.state
        }

        var isDeciding: Bool {
            if case .deciding = state { true } else { false }
        }

        var report: TransferQueue.Report? {
            switch state {
            case .finished(let report), .stopped(let report): report
            default: nil
            }
        }

        // The failure told of the file, as the first run left it.
        var cut: TransferQueue.Failure {
            let temporary = CopyRequest(
                direction: .upload, remoteFolder: Array("/srv".utf8), remoteName: Fixtures.name("web.html"),
                localFolder: try! LocalFolder(opening: Array(local.path.utf8)), localName: Fixtures.name("web.html")
            ).temporaryName
            return .init(name: "web.html", reason: .replaceCut(old: shown(server.aside), new: shown(temporary)))
        }

        // The old file as the server has it, whatever its name.
        var old: MemorySFTPServer.File? {
            for path in server.memory.paths {
                if case .file(let file)? = server.memory.node(at: path), file.data == SwapServer.old { return file }
            }
            return nil
        }

        // Connects again, through what a test puts before the server, and goes on.
        @discardableResult
        func goOn(_ answer: (@Sendable ([UInt8]) -> [[UInt8]])? = nil) throws -> ScriptedTransport {
            queue.connectionLost()
            let transport = answer.map { ScriptedTransport(answering: $0) } ?? server.memory.transport()
            queue.connected(try SFTPSession(transport: transport), server: .named("memory"))
            queue.resume(id)
            return transport
        }

        func renames(to path: String) -> Int {
            let path = Array(path.utf8)
            return server.memory.requests.count { if case .rename(_, _, path) = $0 { true } else { false } }
        }

        func close() async {
            await queue.close()
            try? FileManager.default.removeItem(at: local)
        }
    }

    private nonisolated static let theirs = MemorySFTPServer.Node.file(.init(data: Array("someone else's".utf8), modified: 1_650_000_000))

    // MARK: Told until it is whole again

    @Test("Still tells a file left missing after a later run that is lost before it gets to it")
    func remembersThroughARunThatDoesNotReachIt() async throws {
        let bench = try await Bench(SwapServer([.place: .cut(carriedOut: false)]))
        #expect(bench.state == .interrupted)
        let memory = bench.server.memory
        let asked = OSAllocatedUnfairLock(initialState: false)
        let transport = try bench.goOn { packet in
            guard packet.first != 1 else {
                return memory.answer(packet)
            }
            asked.withLock { $0 = true }
            return []
        }
        #expect(await eventually { asked.withLock { $0 } })
        transport.close()
        #expect(await eventually { bench.state == .interrupted })

        bench.queue.stop(bench.id)

        #expect(bench.report?.failures == [bench.cut])
        #expect(bench.report?.failureCount == 1)
        await bench.close()
    }

    @Test("Still tells a file written over and left halfway after a later run that does not get to it, and forgets it once copied")
    func remembersWhatWasLeftHalfway() async throws {
        let server = SwapServer()
        server.memory.refusesTemporaryFiles = true
        server.memory.holdsWrites = { _ in server.transport.close(); return true }
        let bench = try await Bench(server)
        #expect(bench.state == .interrupted)
        server.memory.holdsWrites = nil
        let memory = server.memory
        let transport = try bench.goOn { packet in
            if case .openDirectory? = MemorySFTPServer.decode(packet) { return [] }
            return memory.answer(packet)
        }
        transport.close()
        #expect(await eventually { bench.state == .interrupted })
        #expect(bench.log.lines.count { $0.contains("halfway") } == 2)

        try bench.goOn()

        #expect(await eventually { bench.report != nil })
        #expect(bench.report?.failureCount == 0)
        #expect(bench.report?.done == 1)
        #expect(server.files == ["web.html": SwapServer.new])
        await bench.close()
    }

    @Test("Says first in the report, and in the log, why a file written over was left halfway, also behind more failures than are kept",
          arguments: [0, TransferQueue.failuresKept + 3])
    func tellsWhyItWasLeftHalfway(others: Int) async throws {
        let server = SwapServer()
        server.memory.refusesTemporaryFiles = true
        server.memory.losesWrites = true

        let bench = try await Bench(server, others: others)

        #expect(bench.report?.failures.first == .init(name: "web.html", reason: .failedHalfway(.sizeMismatch)))
        #expect(bench.report?.failures.count == 1 + min(others, TransferQueue.failuresKept))
        #expect(bench.report?.failureCount == 1 + others)
        #expect(bench.log.lines.contains("Could not upload \"web.html\": it failed while it was written over, so it is halfway on the server: "
            + "the copy does not measure what the original did"))
        await bench.close()
    }

    @Test("Tells first, in the report and in the log, a file left missing behind more failures than are kept")
    func tellsItBeforeTheRest() async throws {
        let bench = try await Bench(SwapServer([.place: .refuse, .putBack: .refuse]), others: TransferQueue.failuresKept + 3)

        let report = try #require(bench.report)
        #expect(report.failures.first == bench.cut)
        #expect(report.failures.count == TransferQueue.failuresKept + 1)
        #expect(report.failureCount == TransferQueue.failuresKept + 4)
        #expect(bench.log.lines.contains { $0.hasPrefix("Could not upload \"web.html\": cut while it was replaced") })
        #expect(bench.log.lines.contains("…and 3 more failures"))
        await bench.close()
    }

    @Test("Names in the log, and in the report once stopped, every file that one lost connection left missing")
    func namesEveryFile() async throws {
        let server = MemorySFTPServer()
        server.extensions = []
        // So that every file is open at once.
        server.announcedHandles = 100
        server.put(.folder, at: "/srv")
        let local = try Fixtures.folder("repair-local")
        defer { try? FileManager.default.removeItem(at: local) }
        let names = (0..<60).map { "f\($0).html" }
        for name in names {
            try Data("new".utf8).write(to: local.appendingPathComponent(name))
            server.put(.file(.init(data: Array("old".utf8))), at: "/srv/" + name)
        }
        // The old files are set aside, and nothing answers the RENAMEs that put the new ones in their place.
        let set = OSAllocatedUnfairLock(initialState: 0)
        let transport = ScriptedTransport { packet in
            if case .rename(_, let from, _)? = MemorySFTPServer.decode(packet), String(decoding: from, as: UTF8.self).hasSuffix(".part") {
                set.withLock { $0 += 1 }
                return []
            }
            return server.answer(packet)
        }
        let log = Log()
        let queue = TransferQueue(
            local: PaneModel(worker: Worker(name: "repair local pane")), remote: PaneModel(worker: Worker(name: "repair remote pane")),
            log: { log.lines.append($0) }
        )
        queue.connected(try SFTPSession(transport: transport), server: .named("memory"))
        var rows: [FileItem] = []
        try LocalDirectory().list(FilePath(absolute: Array(local.path.utf8))!) { rows += $0 }
        let id = try #require(queue.upload(rows, from: FilePath(absolute: Array(local.path.utf8))!, to: FilePath(absolute: Array("/srv".utf8))!))
        #expect(await eventually { if case .deciding = queue.items[0].state { true } else { false } })
        queue.decide(.replace, forAll: true, item: id)
        // More than the failures kept.
        #expect(await eventually { set.withLock { $0 } > TransferQueue.failuresKept })

        transport.close()

        #expect(await eventually { queue.items[0].state == .interrupted })
        queue.stop(id)
        guard case .stopped(let report) = queue.items[0].state else {
            Issue.record("not stopped")
            return
        }
        let missing = Set(names.filter { server.node(at: "/srv/" + $0) == nil })
        #expect(missing.count > TransferQueue.failuresKept)
        #expect(missing.isSubset(of: Set(report.failures.map(\.name))))
        #expect(report.failureCount == report.failures.count)
        #expect(missing.allSatisfy { name in log.lines.contains { $0.hasPrefix("Could not upload \"\(name)\"") } })
    }

    // MARK: Put back

    @Test("Going on, puts the old file back before it is replaced, with its permissions and its owner, wherever it was cut", arguments: [
        (SwapServer.Step.setAside, false), (.setAside, true), (.place, false),
    ])
    func putsItBack(step: SwapServer.Step, carriedOut: Bool) async throws {
        let server = SwapServer([step: .cut(carriedOut: carriedOut)])
        let owner = FileAttributes.Owner(userID: 7, groupID: 8)
        server.memory.put(.file(.init(data: SwapServer.old, permissions: 0o600, owner: owner)), at: SwapServer.path)
        let bench = try await Bench(server)
        #expect(bench.state == .interrupted)

        try bench.goOn()

        #expect(await eventually { bench.report != nil })
        #expect(bench.report?.done == 1)
        #expect(bench.report?.failureCount == 0)
        #expect(server.files == ["web.html": SwapServer.new])
        guard case .file(let file)? = server.memory.node(at: SwapServer.path) else {
            Issue.record("no file")
            return
        }
        #expect(file.permissions == 0o600)
        #expect(file.owner == owner)
        await bench.close()
    }

    @Test("Going on once the new file was in its place, takes it as done and says in the log where the old one stayed")
    func takesTheNewFileAsDone() async throws {
        let bench = try await Bench(SwapServer([.place: .cut(carriedOut: true)]))
        #expect(bench.state == .interrupted)
        let aside = shown(bench.server.aside)

        try bench.goOn()

        #expect(await eventually { bench.report != nil })
        #expect(bench.report?.done == 1)
        #expect(bench.report?.failureCount == 0)
        #expect(bench.server.files == ["web.html": SwapServer.new, aside: SwapServer.old])
        #expect(bench.log.lines.contains("The old version of \"web.html\" may still be on the server as \"\(aside)\""))
        await bench.close()
    }

    @Test("Asks again, whatever was decided for every file, about a file someone put where the old one was, and never puts the old one over it",
          arguments: [false, true])
    func asksAboutWhatSomeoneElsePut(asItIsPutBack: Bool) async throws {
        let server = SwapServer([.place: .cut(carriedOut: false)])
        let bench = try await Bench(server)
        let aside = try #require(server.aside)
        let memory = server.memory
        if !asItIsPutBack {
            memory.put(Self.theirs, at: SwapServer.path)
        }
        let back = Array(("/srv/" + shown(aside)).utf8)

        try bench.goOn { packet in
            if asItIsPutBack, case .rename(_, back, _)? = MemorySFTPServer.decode(packet) {
                memory.put(Self.theirs, at: SwapServer.path)
            }
            return memory.answer(packet)
        }

        #expect(await eventually { bench.isDeciding || bench.report != nil })
        #expect(bench.isDeciding)
        #expect(memory.node(at: SwapServer.path) == Self.theirs)
        bench.queue.decide(.skip, forAll: false, item: bench.id)
        #expect(await eventually { bench.report != nil })
        #expect(memory.node(at: SwapServer.path) == Self.theirs)
        #expect(server.files[shown(aside)] == SwapServer.old)
        #expect(bench.report?.failures == [bench.cut])
        await bench.close()
    }

    @Test("Told to replace what someone else put there, does, and says in the log where the old version stayed")
    func replacesWhatSomeoneElsePutWhenTold() async throws {
        let server = SwapServer([.place: .cut(carriedOut: false)])
        let bench = try await Bench(server)
        let aside = shown(server.aside)
        server.memory.put(Self.theirs, at: SwapServer.path)
        try bench.goOn()
        #expect(await eventually { bench.isDeciding })

        bench.queue.decide(.replace, forAll: false, item: bench.id)

        #expect(await eventually { bench.report != nil })
        #expect(bench.report?.failureCount == 0)
        #expect(server.files == ["web.html": SwapServer.new, aside: SwapServer.old])
        #expect(bench.log.lines.contains("The old version of \"web.html\" may still be on the server as \"\(aside)\""))
        await bench.close()
    }

    @Test("Uploads it as a new file when neither the file nor the old version set aside are there any more")
    func uploadsItWhenNothingIsLeft() async throws {
        let bench = try await Bench(SwapServer([.place: .cut(carriedOut: false)]))
        bench.server.memory.remove(at: "/srv/" + shown(bench.server.aside))

        try bench.goOn()

        #expect(await eventually { bench.report != nil })
        #expect(bench.report?.failureCount == 0)
        #expect(bench.server.files == ["web.html": SwapServer.new])
        await bench.close()
    }

    enum Obstacle: CaseIterable, Sendable {
        case refused, changed, link, linkWithoutDates
    }

    @Test("Removes nothing and still tells it when the old version cannot be put back, or what has its name is not it", arguments: Obstacle.allCases)
    func keepsEverythingWhenItCannot(obstacle: Obstacle) async throws {
        let server = SwapServer([.place: .cut(carriedOut: false)])
        // Without dates nothing is known of the old version, and only its kind tells a link from it.
        server.memory.reportsTimes = obstacle != .linkWithoutDates
        let bench = try await Bench(server)
        let aside = "/srv/" + shown(server.aside)
        let memory = server.memory
        switch obstacle {
        case .refused: break
        case .changed: memory.put(Self.theirs, at: aside)
        case .link, .linkWithoutDates: memory.put(.link(Array("/etc/passwd".utf8)), at: aside)
        }
        let before = memory.paths.map { memory.node(at: $0) }
        let asked = memory.requests.count
        let back = Array(aside.utf8)

        try bench.goOn { packet in
            if obstacle == .refused, case .rename(let id, back, _)? = MemorySFTPServer.decode(packet) {
                return [[101] + withUnsafeBytes(of: id.bigEndian, Array.init) + [0, 0, 0, 3, 0, 0, 0, 0, 0, 0, 0, 0]]
            }
            return memory.answer(packet)
        }

        #expect(await eventually { bench.report != nil })
        #expect(bench.report?.failures == [bench.cut])
        #expect(bench.report?.failureCount == 1)
        #expect(bench.report?.done == 0)
        #expect(memory.paths.map { memory.node(at: $0) } == before)
        #expect(!memory.requests.dropFirst(asked).contains {
            switch $0 {
            case .remove, .rename, .open: true
            default: false
            }
        })
        await bench.close()
    }

    @Test("Lost again as it puts the old version back, looks again the next time", arguments: [false, true])
    func survivesACutAsItPutsItBack(carriedOut: Bool) async throws {
        let bench = try await Bench(SwapServer([.place: .cut(carriedOut: false)]))
        let memory = bench.server.memory
        let back = Array(("/srv/" + shown(bench.server.aside)).utf8)
        let reached = OSAllocatedUnfairLock(initialState: false)
        let transport = try bench.goOn { packet in
            guard case .rename(_, back, _)? = MemorySFTPServer.decode(packet) else {
                return memory.answer(packet)
            }
            if carriedOut {
                _ = memory.answer(packet)
            }
            reached.withLock { $0 = true }
            return []
        }
        #expect(await eventually { reached.withLock { $0 } })
        transport.close()
        #expect(await eventually { bench.state == .interrupted })
        #expect(bench.log.lines.count { $0.hasPrefix("Could not upload \"web.html\"") } == 2)

        try bench.goOn()

        #expect(await eventually { bench.report != nil })
        #expect(bench.report?.failureCount == 0)
        #expect(bench.server.files == ["web.html": SwapServer.new])
        await bench.close()
    }

    @Test("Stopped once the old version is back, or was never moved, and before the new one is whole, leaves the old one alone, whole, and tells nothing",
          arguments: [SwapServer.Step.place, .setAside])
    func stopsOncePutBack(cutAt step: SwapServer.Step) async throws {
        let data = Fixtures.randomBytes(5 << 20)
        let bench = try await Bench(SwapServer([step: .cut(carriedOut: false)]), data)
        let memory = bench.server.memory
        memory.holdsWrites = { _ in true }
        try bench.goOn()
        #expect(await eventually { memory.heldCount > 0 })
        #expect(bench.server.files["web.html"] == SwapServer.old)

        bench.queue.stop(bench.id)

        #expect(await eventually { bench.report != nil && bench.server.files.count == 1 })
        #expect(bench.server.files == ["web.html": SwapServer.old])
        #expect(bench.report?.failureCount == 0)
        await bench.close()
    }

    @Test("Stopped while it asks again about the file, once the old version is back, leaves only the old one and tells nothing")
    func stopsWhileAskingOncePutBack() async throws {
        let bench = try await Bench(SwapServer([.place: .cut(carriedOut: false)]), forAll: false)
        try bench.goOn()
        #expect(await eventually { bench.isDeciding })

        bench.queue.stop(bench.id)

        #expect(await eventually { bench.report != nil && bench.server.files == ["web.html": SwapServer.old] })
        #expect(bench.report?.failureCount == 0)
        await bench.close()
    }

    @Test("Lost once the old version is back and before the new one is whole, stopping leaves the old one alone and tells nothing")
    func stopsWhenLostOncePutBack() async throws {
        let bench = try await Bench(SwapServer([.place: .cut(carriedOut: false)]), Fixtures.randomBytes(5 << 20))
        let memory = bench.server.memory
        memory.holdsWrites = { _ in true }
        let transport = try bench.goOn()
        #expect(await eventually { memory.heldCount > 0 })
        transport.close()
        #expect(await eventually { bench.state == .interrupted })
        memory.holdsWrites = nil
        bench.queue.connectionLost()
        bench.queue.connected(try SFTPSession(transport: memory.transport()), server: .named("memory"))

        bench.queue.stop(bench.id)

        #expect(bench.report?.failureCount == 0)
        #expect(await eventually { bench.server.files == ["web.html": SwapServer.old] })
        await bench.close()
    }

    @Test("Puts the old file back also on a server that says no dates, and asks about whatever has its name there", arguments: [false, true])
    func putsItBackWithoutDates(isThere: Bool) async throws {
        let server = SwapServer([.place: .cut(carriedOut: false)])
        server.memory.reportsTimes = false
        let bench = try await Bench(server)
        if isThere {
            server.memory.put(Self.theirs, at: SwapServer.path)
        }

        try bench.goOn()

        #expect(await eventually { bench.isDeciding || bench.report != nil })
        #expect(bench.isDeciding == isThere)
        if !isThere {
            #expect(bench.report?.failureCount == 0)
            #expect(server.files == ["web.html": SwapServer.new])
        }
        await bench.close()
    }

    @Test("Asked about the file alone, asks again once the old version is back")
    func asksAgainAboutOneFile() async throws {
        let bench = try await Bench(SwapServer([.place: .cut(carriedOut: false)]), forAll: false)

        try bench.goOn()

        #expect(await eventually { bench.isDeciding })
        #expect(bench.server.files["web.html"] == SwapServer.old)
        bench.queue.decide(.skip, forAll: false, item: bench.id)
        #expect(await eventually { bench.report != nil })
        #expect(bench.report?.failureCount == 0)
        #expect(bench.report?.skipped == 1)
        await bench.close()
    }

    @Test("When another window uploads the same file as the old version is put back, takes it as done and says in the log where the old one stayed")
    func takesWhatAnotherWindowUploaded() async throws {
        let server = SwapServer([.place: .cut(carriedOut: false)])
        let first = try await Bench(server)
        let memory = server.memory
        let aside = shown(server.aside)
        let back = Array(("/srv/" + aside).utf8)
        let newer = MemorySFTPServer.Node.file(.init(data: SwapServer.new, modified: UInt32(Fixtures.modified(first.local.appendingPathComponent("web.html"))!)))

        try first.goOn { packet in
            if case .rename(_, back, _)? = MemorySFTPServer.decode(packet) {
                memory.put(newer, at: SwapServer.path)
            }
            return memory.answer(packet)
        }

        #expect(await eventually { first.report != nil })
        #expect(first.report?.done == 1)
        #expect(first.report?.failureCount == 0)
        #expect(server.files["web.html"] == SwapServer.new)
        #expect(server.files[aside] == SwapServer.old)
        #expect(first.log.lines.contains("The old version of \"web.html\" may still be on the server as \"\(aside)\""))
        await first.close()
    }
}

@MainActor
private func eventually(_ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(patience)
    while !condition() {
        guard Date() < deadline else {
            return false
        }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}

private func shown(_ name: FileName?) -> String {
    String(decoding: name?.bytes ?? [], as: UTF8.self)
}
