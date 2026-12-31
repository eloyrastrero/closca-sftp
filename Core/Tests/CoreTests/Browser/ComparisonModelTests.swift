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

@Suite("Comparison of a window", .timeLimit(.minutes(10)))
@MainActor
struct ComparisonModelTests {
    // A server with `/r` and a folder of this Mac in memory, `/l`, with a model that compares them.
    @MainActor
    private final class Setup {
        let server = MemorySFTPServer()
        let source = MemorySource()
        let transport: ScriptedTransport
        let session: SFTPSession
        let queue: TransferQueue
        let model: ComparisonModel

        init(remote: String = "/r") throws {
            server.put(.folder, at: "/r")
            source.addDirectory("/l")
            transport = server.transport()
            session = try SFTPSession(transport: transport)
            queue = TransferQueue(local: PaneModel(worker: Worker(name: "local")), remote: PaneModel(worker: Worker(name: "remote")), log: { _ in })
            model = ComparisonModel(
                local: path("/l"), remote: path(remote), direction: .upload, excluding: .standard, session: session, server: .named("h"),
                source: source, transfers: queue
            )
        }

        func remove() {
            model.close()
            session.close()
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

    private static func ended(_ model: ComparisonModel) async -> Bool {
        await eventually { if case .running = model.state { false } else { true } }
    }

    private static func isDone(_ model: ComparisonModel) -> Bool {
        if case .done = model.state { true } else { false }
    }

    private static func failure(_ model: ComparisonModel) -> ComparisonModel.Failure? {
        if case .failed(let failure) = model.state { failure } else { nil }
    }

    @Test("Compares when asked, and changes the rows with the direction without comparing again")
    func compares() async throws {
        let setup = try Setup()
        defer { setup.remove() }
        setup.source.addFile("/l/new")
        setup.source.addFile("/l/skip")
        setup.server.put(.file(.init(data: [1])), at: "/r/old")
        setup.server.put(.file(.init(data: [1])), at: "/r/older")
        guard case .idle = setup.model.state else {
            Issue.record("It compares before it is asked to")
            return
        }
        #expect(setup.model.rows(.all).isEmpty && setup.model.count(.all) == 0)
        setup.model.exclusions = ExclusionList(typed: "skip")

        setup.model.compare()
        guard case .running = setup.model.state else {
            Issue.record("It does not say that it is comparing")
            return
        }
        #expect(await Self.ended(setup.model))

        guard case .done(let comparison) = setup.model.state else {
            Issue.record("It ended \(setup.model.state)")
            return
        }
        #expect(comparison.differences.map(\.finding) == [.onlyLocal, .onlyRemote, .onlyRemote])
        #expect(comparison.excluded == 1)
        #expect(ComparisonFilter.allCases.map(setup.model.count) == [3, 1, 0, 2, 0])
        #expect(setup.model.rows(.new).map(\.id) == [0])
        let asked = setup.server.requests.count
        setup.model.direction = .download
        #expect(ComparisonFilter.allCases.map(setup.model.count) == [3, 2, 0, 1, 0])
        #expect(setup.model.rows(.new).map(\.id) == [1, 2])
        #expect(setup.server.requests.count == asked)
    }

    // A model of a real folder of this Mac, with a file `date` and another `same` with other bytes on the server.
    @MainActor
    private final class ContentSetup {
        let folder: URL
        let server = MemorySFTPServer()
        let transport: ScriptedTransport
        let session: SFTPSession
        let model: ComparisonModel

        init() throws {
            folder = try Fixtures.folder("model-contents")
            server.put(.folder, at: "/r")
            for (name, there, date) in [("date", [1, 2, 3], 2), ("same", [1, 2, 4], 1), ("size", [1], 1)] as [(String, [UInt8], UInt32)] {
                try Data([1, 2, 3]).write(to: folder.appendingPathComponent(name))
                try Fixtures.setModified(folder.appendingPathComponent(name), 1)
                server.put(.file(.init(data: there, modified: date)), at: "/r/" + name)
            }
            transport = server.transport()
            session = try SFTPSession(transport: transport)
            let queue = TransferQueue(local: PaneModel(worker: Worker(name: "local")), remote: PaneModel(worker: Worker(name: "remote")), log: { _ in })
            model = ComparisonModel(
                local: path(folder.path), remote: path("/r"), direction: .upload, excluding: .standard, session: session, server: .named("h"),
                source: LocalDirectory(), transfers: queue
            )
        }

        var findings: [FolderDifference.Finding]? {
            if case .done(let comparison) = model.state { comparison.differences.map(\.finding) } else { nil }
        }

        var isChecking: Bool {
            if case .checking = model.state { true } else { false }
        }

        func compare() async -> Bool {
            model.compare()
            return await ComparisonModelTests.eventually { findings != nil }
        }

        func check() async -> Bool {
            model.checkContents()
            return await ComparisonModelTests.eventually { !isChecking }
        }

        func remove() {
            model.close()
            session.close()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    @Test("Reads the files with another date and takes the identical ones out, keeping them apart")
    func checksContents() async throws {
        let setup = try ContentSetup()
        defer { setup.remove() }
        setup.model.checkContents()
        #expect(setup.model.filesToCheck(includingSame: true) == 0 && setup.model.bytesToCheck(includingSame: false) == 0 && !setup.isChecking)
        #expect(await setup.compare())
        #expect(setup.findings == [.date, .size])
        #expect(setup.model.filesToCheck(includingSame: false) == 1 && setup.model.bytesToCheck(includingSame: false) == 3)

        setup.model.checkContents()
        guard case .checking(let reading) = setup.model.state else {
            Issue.record("It does not say that it is reading: \(setup.model.state)")
            return
        }
        #expect(reading == .init(totalFiles: 1, totalBytes: 3))
        // What was compared can still be seen meanwhile.
        #expect(setup.model.rows(.all).count == 2)
        #expect(await Self.eventually { !setup.isChecking })

        #expect(setup.findings == [.size])
        #expect(setup.model.rows(.all).map(\.id) == [0] && setup.model.count(.changed) == 1)
        #expect(setup.model.contentEnd == .read(.init(identical: 1)))
        guard case .done(let comparison) = setup.model.state else {
            return
        }
        #expect(comparison.identical.map { comparison.path(of: $0, on: .local) } == [RelativePath([Fixtures.name("date")])])
        #expect(comparison.sameFiles == 1)
        // With nothing else to read, it does nothing.
        #expect(setup.model.filesToCheck(includingSame: false) == 0)
        let asked = setup.server.requests.count
        setup.model.checkContents()
        #expect(!setup.isChecking && setup.server.requests.count == asked)
        #expect(await setup.compare())
        #expect(setup.model.contentEnd == nil)
    }

    @Test("Reads the files with the same size and date too when asked, and shows those that are not the same")
    func checksTheSame() async throws {
        let setup = try ContentSetup()
        defer { setup.remove() }
        #expect(await setup.compare())
        #expect(setup.findings == [.date, .size])
        // The bytes of the second one are not known until the folders are compared again.
        #expect(setup.model.filesToCheck(includingSame: true) == 2 && setup.model.bytesToCheck(includingSame: true) == nil)
        #expect(setup.model.filesToCheck(includingSame: false) == 1 && setup.model.bytesToCheck(includingSame: false) == 3)
        setup.model.checkContents(includingSame: true)
        guard case .running = setup.model.state else {
            Issue.record("It does not compare again: \(setup.model.state)")
            return
        }
        #expect(await Self.eventually { setup.model.contentEnd != nil })
        #expect(setup.findings == [.content, .size])
        #expect(setup.model.contentEnd == .read(.init(identical: 1, different: 1)))
        #expect(setup.model.count(.changed) == 2)
        // Nobody knows yet which of them is right: neither is marked to take the place of the other.
        for direction in SyncDirection.allCases {
            setup.model.direction = direction
            #expect(setup.model.marks?.canMark(0) == true && setup.model.marks?[0] == .off)
        }
    }

    @Test("Goes back to the result there was when reading is cancelled or the connection ends, whatever comes later", arguments: [true, false])
    func leavesTheResult(cancels: Bool) async throws {
        let setup = try ContentSetup()
        defer { setup.remove() }
        #expect(await setup.compare())
        setup.server.holdsReads = { _ in true }
        setup.model.checkContents()
        #expect(await Self.eventually { setup.server.heldCount == 2 })
        if cancels {
            setup.model.cancel()
        } else {
            setup.model.connectionEnded()
        }
        #expect(setup.findings == [.date, .size])
        #expect(setup.model.rows(.all).count == 2)
        #expect(setup.model.contentEnd == (cancels ? nil : .connectionLost))
        // The file is closed on the server though it still owes the answers.
        #expect(await Self.eventually { setup.server.openHandles == 0 })
        setup.server.holdsReads = nil
        setup.transport.release(setup.server.takeHeld())

        setup.model.connected(setup.session, server: .named("h"))
        #expect(await setup.check())
        #expect(setup.findings == [.size])
        #expect(setup.model.contentEnd == .read(.init(identical: 1)))
    }

    @Test("Says that the connection was lost, and keeps the result, when it breaks while reading or was not there")
    func losesTheConnectionReading() async throws {
        let setup = try ContentSetup()
        defer { setup.remove() }
        #expect(await setup.compare())
        let session = setup.session
        setup.server.holdsReads = { _ in
            session.close()
            return true
        }
        #expect(await setup.check())
        #expect(setup.model.contentEnd == .connectionLost)
        #expect(setup.findings == [.date, .size])

        setup.model.connectionEnded()
        setup.model.checkContents()
        #expect(!setup.isChecking && setup.model.contentEnd == .connectionLost && setup.findings == [.date, .size])
    }

    @Test("Leaves the reading when asked to compare again, whose end changes nothing")
    func comparesWhileReading() async throws {
        let setup = try ContentSetup()
        defer { setup.remove() }
        #expect(await setup.compare())
        setup.server.holdsReads = { _ in true }
        setup.model.checkContents()
        #expect(await Self.eventually { setup.server.heldCount == 2 })
        setup.server.holdsReplies = { if case .readDirectory = $0 { true } else { false } }
        setup.model.compare()
        #expect(await Self.eventually { setup.server.heldCount == 4 })
        try await Task.sleep(for: .milliseconds(200))
        #expect(setup.model.contentEnd == nil)
        // Cancelled now, there is no result to go back to.
        setup.model.cancel()
        guard case .idle = setup.model.state else {
            Issue.record("Cancelled, it is \(setup.model.state)")
            return
        }
    }

    @Test("Reads no contents after a comparison asked for while they were being read")
    func comparesOnlyWhileReading() async throws {
        let setup = try ContentSetup()
        defer { setup.remove() }
        #expect(await setup.compare())
        setup.server.holdsReads = { _ in true }
        setup.model.checkContents()
        #expect(await Self.eventually { setup.server.heldCount == 2 })
        setup.server.holdsReads = nil
        #expect(await setup.compare())
        #expect(!setup.isChecking && setup.model.contentEnd == nil && setup.findings == [.date, .size])
    }

    @Test("Tells that the queue is copying meanwhile")
    func tellsOfCopies() async throws {
        let setup = try Setup()
        defer { setup.remove() }
        let folder = try Fixtures.folder("compare-copies")
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(!setup.model.hasCopiesUnderway)
        setup.queue.connected(setup.session, server: .named("h"))
        let row = FileItem(name: Fixtures.name("a"), attributes: FileAttributes(permissions: 0o100644))
        #expect(setup.queue.download([row], from: path("/r"), to: path(folder.path)) != nil)
        #expect(setup.model.hasCopiesUnderway)
        #expect(await Self.eventually { !setup.model.hasCopiesUnderway })
        await setup.queue.close()
    }

    @Test("Cancels at once with a server that does not answer, and compares again afterwards")
    func cancels() async throws {
        let setup = try Setup()
        defer { setup.remove() }
        setup.server.holdsReplies = { if case .readDirectory = $0 { true } else { false } }
        setup.model.compare()
        #expect(await Self.eventually { setup.server.heldCount == 2 })

        setup.model.cancel()
        guard case .idle = setup.model.state else {
            Issue.record("Cancelled, it is \(setup.model.state)")
            return
        }
        // The walk ends too: it closes the folder while the server still owes the answers.
        #expect(await Self.eventually { setup.server.openHandles == 0 })
        setup.server.holdsReplies = nil
        setup.transport.release(setup.server.takeHeld())
        setup.model.compare()
        #expect(await Self.ended(setup.model))
        #expect(Self.isDone(setup.model))
    }

    @Test("Leaves the comparison under way when asked again, whose end changes nothing")
    func comparesAgain() async throws {
        let setup = try Setup()
        defer { setup.remove() }
        setup.server.holdsReplies = { if case .readDirectory = $0 { true } else { false } }
        setup.model.compare()
        #expect(await Self.eventually { setup.server.heldCount == 2 })
        setup.server.put(.file(.init(data: [])), at: "/r/late")
        setup.model.compare()
        // The second starts once the first has ended, and waits too: what the end of the first did would stay.
        #expect(await Self.eventually { setup.server.heldCount == 4 })
        try await Task.sleep(for: .milliseconds(200))
        guard case .running = setup.model.state else {
            Issue.record("The end of the first left it \(setup.model.state)")
            return
        }
        setup.server.holdsReplies = nil
        setup.transport.release(setup.server.takeHeld())
        #expect(await Self.ended(setup.model))
        #expect(setup.model.count(.all) == 1)
    }

    @Test("Says why there is no result", arguments: [0, 1, 2])
    func tellsFailures(which: Int) async throws {
        let setup = try Setup(remote: which == 0 ? "/none" : "/r")
        defer { setup.remove() }
        switch which {
        case 1: setup.source.unreadable = [path("/l")]
        case 2: setup.server.listsItself = { _ in false }
            setup.server.answers = { request, _ in if case .linkStat = request { .status(3) } else { nil } }
        default: break
        }
        setup.model.compare()
        #expect(await Self.ended(setup.model))
        #expect(Self.failure(setup.model) == [
            .unreadable(.remote, .failed(.browse(.notFound))), .unreadable(.local, .failed(.browse(.accessDenied))), .unreadable(.remote, .hidden),
        ][which])
        #expect(setup.model.rows(.all).isEmpty)
    }

    @Test("Fails a comparison under way when the connection ends, keeps a result, and compares again only on the same server")
    func losesTheConnection() async throws {
        let setup = try Setup()
        defer { setup.remove() }
        setup.model.compare()
        #expect(await Self.ended(setup.model))
        setup.model.connectionEnded()
        #expect(Self.isDone(setup.model))
        setup.model.compare()
        #expect(Self.failure(setup.model) == .connectionLost)

        setup.model.connected(setup.session, server: .named("other"))
        setup.model.compare()
        #expect(Self.failure(setup.model) == .connectionLost)
        setup.server.holdsReplies = { if case .readDirectory = $0 { true } else { false } }
        setup.model.connected(setup.session, server: .named("h"))
        setup.model.compare()
        #expect(await Self.eventually { setup.server.heldCount == 2 })
        setup.model.connectionEnded()
        #expect(Self.failure(setup.model) == .connectionLost)
    }

    @Test("Ends its thread when it is closed, with a comparison under way")
    func closes() async throws {
        let setup = try Setup()
        setup.server.holdsReplies = { if case .readDirectory = $0 { true } else { false } }
        setup.model.compare()
        #expect(await Self.eventually { setup.server.heldCount == 2 })
        setup.model.close()
        #expect(await Self.eventually { setup.model.worker.thread.isFinished })
        setup.model.compare()
        #expect(Self.failure(setup.model) == .connectionLost)
        setup.session.close()
    }

    @Test("Lets through one notice in each tenth of a second at most")
    func pacesProgress() {
        #expect(ComparisonModel.progressInterval == 0.1)
        var pace = ProgressPace(interval: 0.1)
        let start = DispatchTime(uptimeNanoseconds: 1_000_000_000)
        #expect([0, 50, 99, 100, 150, 199, 200, 1_000].map { pace.lets(at: start + .milliseconds($0)) } == [true, false, false, true, false, false, true, true])
    }

    @Test("Takes a disk for one that does not tell capitals apart when it says so, or says nothing")
    func looksAtTheDisk() {
        let says = pathconf("/", _PC_CASE_SENSITIVE)
        #expect(ComparisonModel.foldsCase(path("/")) == (says != 1))
        #expect(ComparisonModel.foldsCase(path("/nonexistent-\(UUID().uuidString)")))
    }

    @Test("Makes the comparison of a window from the folders of its panes, only with a connection, and ends it with the window")
    func makesItFromAWindow() async throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let folder = try Fixtures.folder("window-compare")
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data([1]).write(to: folder.appendingPathComponent("a"))
        let window = WindowModel(askpassURL: try builtProduct("sftp-askpass"), sshURL: fake.url, knownHosts: fake.knownHosts, catalog: temporary.catalog)
        await window.start(at: path(folder.path))
        #expect(!window.canCompare)
        #expect(window.makeComparison() == nil)

        await window.connection.connect(typed: "root@127.0.0.1:1")
        #expect(await Self.eventually { window.remote.path != nil })
        await window.remote.go(toTyped: folder.path)
        #expect(window.canCompare)
        let model = try #require(window.makeComparison(direction: .download, excluding: ExclusionList(typed: "x")))
        #expect(model.local == window.local.path && model.remote == window.remote.path)
        #expect(model.direction == .download && model.exclusions.text == "x")
        model.compare()
        #expect(await Self.ended(model))
        guard case .done(let comparison) = model.state else {
            Issue.record("It ended \(model.state)")
            return
        }
        #expect(comparison.differences.isEmpty && comparison.sameFiles == 1)

        let next = try #require(window.makeComparison())
        #expect(await Self.eventually { model.worker.thread.isFinished })
        await window.connection.disconnect()
        #expect(!window.canCompare)
        #expect(window.makeComparison() == nil)
        next.compare()
        #expect(Self.failure(next) == .connectionLost)
        await window.close()
        #expect(await Self.eventually { next.worker.thread.isFinished })
    }

    @Test("Makes no comparison once the connection is lost, though the pane keeps its folder")
    func makesNoneAfterLosingTheConnection() async throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let window = WindowModel(askpassURL: try builtProduct("sftp-askpass"), sshURL: fake.url, knownHosts: fake.knownHosts, catalog: temporary.catalog)
        await window.start(at: path("/"))
        await window.connection.connect(typed: "root@127.0.0.1:1")
        #expect(await Self.eventually { window.remote.path != nil && window.canCompare })
        let pid = try #require(fake.waitForStart())
        kill(pid, SIGKILL)
        #expect(await Self.eventually { !window.canCompare })
        #expect(window.remote.path != nil)
        #expect(window.makeComparison() == nil)
        await window.close()
    }
}
