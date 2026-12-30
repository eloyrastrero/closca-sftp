// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

@Suite("Pane operations", .timeLimit(.minutes(10)))
@MainActor
struct PaneOperationsTests {
    private static func path(_ text: String) -> FilePath {
        MemorySource.path(text)
    }

    private static func name(_ text: String) -> FileName {
        FileName(Array(text.utf8))!
    }

    private static func names(_ pane: PaneModel) -> [String] {
        pane.items.map(\.displayName)
    }

    private static func calls(_ source: MemorySource, _ matches: (MemorySource.Call) -> Bool) -> Int {
        source.count(where: matches)
    }

    private static func setUp(
        _ source: MemorySource,
        at text: String = "/d",
        side: NewName.Side = .remote
    ) async throws -> (pane: PaneModel, operations: PaneOperations, worker: Worker) {
        let worker = Worker(name: "operations-test")
        let confined = Confined<any DirectorySource>(on: worker)
        try await worker.run { confined.value = source }
        let pane = PaneModel(worker: worker)
        await pane.attach(confined, at: path(text))
        return (pane, PaneOperations(pane: pane, side: side), worker)
    }

    private static func eventually(seconds: TimeInterval = patience, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else {
                return false
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    @Test("Renames a row, selects it, and asks the source for the row it made")
    func renames() async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        source.addFile("/d/z")
        let parts = try await Self.setUp(source)
        var lines: [String] = []
        parts.operations.onLog = { lines.append($0) }

        let failure = await parts.operations.rename(Self.name("a"), to: "b")

        #expect(failure == nil)
        #expect(Self.names(parts.pane) == ["b", "z"])
        #expect(parts.pane.selection == [Self.name("b")])
        let changes = source.log.filter { if case .list = $0 { return false }; return true }
        #expect(changes == [.rename(Self.path("/d/a"), Self.name("b")), .linkAttributes(Self.path("/d/b"))])
        #expect(lines == [#"Renamed "/d/a" to "b""#])
        #expect(parts.operations.activity == .idle)
    }

    @Test("Asks where a renamed link leads, as for any link")
    func resolvesRenamedLink() async throws {
        let source = MemorySource()
        source.addDirectory("/d/sub")
        source.addLink("/d/l", to: "/d/sub")
        let parts = try await Self.setUp(source)

        #expect(await parts.operations.rename(Self.name("l"), to: "m") == nil)

        #expect(await Self.eventually { parts.pane.items.first { $0.displayName == "m" }?.linkTarget == .directory })
    }

    @Test("Says a row is gone when renaming it finds nothing, and changes no row")
    func renamesWhatIsGone() async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        let parts = try await Self.setUp(source)
        try source.removeFile(Self.path("/d/a"))

        var lines: [String] = []
        parts.operations.onLog = { lines.append($0) }

        let failure = await parts.operations.rename(Self.name("a"), to: "b")

        #expect(failure == .browse(.notFound))
        #expect(Self.names(parts.pane) == ["a"])
        #expect(lines == [#"Could not rename "/d/a" to "b": no such file"#])
    }

    @Test("Sends nothing for the shown text of a name whose characters are shown as symbols")
    func sendsNothingForShownTextOfOddName() async throws {
        let source = MemorySource()
        source.addFile("/d/a\u{1B}b")
        let parts = try await Self.setUp(source)
        let before = source.log.count

        #expect(await parts.operations.rename(Self.name("a\u{1B}b"), to: "a\u{241B}b") == nil)
        #expect(source.log.count == before)
    }

    @Test("Checks a typed name as the side of the pane takes it")
    func checksNameForSide() async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        let local = try await Self.setUp(source, side: .local)
        let remote = try await Self.setUp(source, side: .remote)
        let long = String(repeating: "a", count: 300)

        #expect(await local.operations.rename(Self.name("a"), to: long) == .invalidName(.tooLong))
        #expect(await remote.operations.rename(Self.name("a"), to: long) == nil)
    }

    @Test("Says the connection is lost when renaming finds it so, and nothing when the pane let go of its source meanwhile")
    func losesConnectionRenaming() async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        let parts = try await Self.setUp(source)
        var lost = 0
        parts.pane.onConnectionLost = { lost += 1 }
        source.failAfter(calls: source.log.count, with: SFTPError.connectionClosed)

        #expect(await parts.operations.rename(Self.name("a"), to: "b") == .browse(.connectionLost))
        #expect(parts.pane.isStale)
        #expect(lost == 1)

        let other = MemorySource()
        other.addFile("/d/a")
        let quiet = try await Self.setUp(other)
        var quietLost = 0
        quiet.pane.onConnectionLost = { quietLost += 1 }
        other.failAfter(calls: other.log.count, with: SFTPError.connectionClosed)
        other.callDelay = 0.3
        let renaming = Task { await quiet.operations.rename(Self.name("a"), to: "b") }
        #expect(await Self.eventually { quiet.operations.isBusy })
        quiet.pane.detach(keepingItems: false)

        #expect(await renaming.value == nil)
        #expect(quietLost == 0)
    }

    @Test("Sends nothing for a name typed as it is shown")
    func sendsNothingForSameName() async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        let parts = try await Self.setUp(source)
        let before = source.log.count

        #expect(await parts.operations.rename(Self.name("a"), to: "a") == nil)
        #expect(await parts.operations.rename(Self.name("a"), to: " a ") == nil)
        #expect(source.log.count == before)
    }

    @Test("Refuses a name that is taken or not valid without asking the source")
    func refusesBadNames() async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        source.addFile("/d/.hidden")
        let parts = try await Self.setUp(source)
        let before = source.log.count

        #expect(await parts.operations.rename(Self.name("a"), to: ".hidden") == .alreadyExists)
        #expect(await parts.operations.rename(Self.name("a"), to: "x/y") == .invalidName(.slash))
        #expect(await parts.operations.makeDirectory(named: "a") == .alreadyExists)
        #expect(await parts.operations.makeDirectory(named: "") == .invalidName(.empty))
        #expect(await parts.operations.makeFile(named: "a") == .alreadyExists)
        #expect(await parts.operations.makeFile(named: "..") == .invalidName(.dotOrDotDot))
        #expect(source.log.count == before)
    }

    @Test("Makes a directory in its place, selected, and none where it may not")
    func makesDirectory() async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        source.addDirectory("/locked")
        source.readOnly = [Self.path("/locked")]
        let parts = try await Self.setUp(source)

        var lines: [String] = []
        parts.operations.onLog = { lines.append($0) }

        #expect(await parts.operations.makeDirectory(named: "new") == nil)

        #expect(lines == [#"Made the directory "/d/new""#])
        #expect(Self.names(parts.pane) == ["new", "a"])
        #expect(parts.pane.selection == [Self.name("new")])
        #expect(source.exists("/d/new"))

        await parts.pane.go(toTyped: "/locked")
        #expect(await parts.operations.makeDirectory(named: "new") == .browse(.accessDenied))
        #expect(parts.pane.items.isEmpty)
    }

    @Test("Does nothing to rows chosen in a place the pane has left, and says so")
    func actsOnlyWhereRowsWereChosen() async throws {
        let source = MemorySource()
        source.addFile("/d/x", mode: 0o644)
        source.addFile("/d/b/x", mode: 0o644)
        let parts = try await Self.setUp(source)
        let chosenIn = try #require(parts.operations.place)
        let x: Set<FileName> = [Self.name("x")]

        await parts.pane.enter(Self.name("b"))

        #expect(await parts.operations.delete(x, at: chosenIn) == .placeChanged)
        #expect(await parts.operations.setPermissions(PermissionChange(touched: 0o777, values: 0o700), of: x, at: chosenIn) == .placeChanged)
        #expect(await parts.operations.rename(Self.name("x"), to: "y", at: chosenIn) == .placeChanged)
        #expect(await parts.operations.makeDirectory(named: "new", at: chosenIn) == .placeChanged)
        #expect(await parts.operations.makeFile(named: "new", at: chosenIn) == .placeChanged)
        #expect(await parts.operations.moveToTrash(x, at: chosenIn) == .failure(.placeChanged))
        #expect(source.exists("/d/b/x"))
        #expect(source.mode(of: "/d/b/x") == 0o644)
        #expect(!source.log.contains { if case .removeFile = $0 { true } else { false } })
        #expect(!source.log.contains { if case .setPermissions = $0 { true } else { false } })

        // The same directory shown again from another source is another place too.
        await parts.pane.goUp()
        let before = try #require(parts.operations.place)
        let confined = try #require(parts.pane.currentSource)
        parts.pane.detach(keepingItems: true)
        #expect(parts.operations.place == nil)
        await parts.pane.attach(confined, at: Self.path("/d"))
        #expect(await parts.operations.delete(x, at: before) == .placeChanged)
        #expect(source.exists("/d/x"))
        #expect(await parts.operations.delete(x, at: try #require(parts.operations.place)) == nil)
        #expect(!source.exists("/d/x"))
    }

    @Test("Makes a file in its place, selected, and none where it may not")
    func makesFile() async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        source.addFile("/d/z")
        source.addDirectory("/locked")
        source.readOnly = [Self.path("/locked")]
        let parts = try await Self.setUp(source)

        var lines: [String] = []
        parts.operations.onLog = { lines.append($0) }

        #expect(await parts.operations.makeFile(named: "new.txt") == nil)

        #expect(lines == [#"Made the file "/d/new.txt""#])
        #expect(Self.names(parts.pane) == ["a", "new.txt", "z"])
        #expect(parts.pane.selection == [Self.name("new.txt")])
        #expect(parts.pane.items.first { $0.name == Self.name("new.txt") }?.kind == .file)
        #expect(source.log.contains(.makeFile(Self.path("/d/new.txt"))))
        #expect(parts.operations.activity == .idle)

        await parts.pane.go(toTyped: "/locked")
        #expect(await parts.operations.makeFile(named: "new") == .browse(.accessDenied))
        #expect(lines.last == #"Could not make the file "/locked/new": permission denied"#)
        #expect(parts.pane.items.isEmpty)
    }

    @Test("Says what it makes, and its name, while it makes it")
    func saysWhatItMakes() async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        let parts = try await Self.setUp(source)
        source.callDelay = 0.3

        let directory = Task { await parts.operations.makeDirectory(named: "new") }
        #expect(await Self.eventually { parts.operations.activity == .running(.makeDirectory, done: 0, current: "new") })
        #expect(await directory.value == nil)
        let file = Task { await parts.operations.makeFile(named: "new.txt") }
        #expect(await Self.eventually { parts.operations.activity == .running(.makeFile, done: 0, current: "new.txt") })
        #expect(await file.value == nil)
        #expect(parts.operations.activity == .idle)
    }

    @Test("Deletes a row the listing calls a link as a link, even when LSTAT says directory")
    func deletesLinkRowAsLink() async throws {
        let source = MemorySource()
        source.addFile("/target/kept")
        source.addLink("/d/l", to: "/target")
        let parts = try await Self.setUp(source)
        source.statsLinksAsDirectories = true

        await parts.operations.delete([Self.name("l")])

        #expect(source.exists("/target/kept"))
        #expect(!source.exists("/d/l"))
        #expect(!source.log.contains(.openListing(Self.path("/d/l"))))
    }

    @Test("Deletes rows and selects the one after the first deleted")
    func deletes() async throws {
        let source = MemorySource()
        for name in ["a", "b", "c", "e"] {
            source.addFile("/d/" + name)
        }
        source.addFile("/d/sub/inner")
        let parts = try await Self.setUp(source)

        parts.pane.selection = [Self.name("b"), Self.name("sub")]
        await parts.operations.delete([Self.name("b"), Self.name("sub")])

        #expect(Self.names(parts.pane) == ["a", "c", "e"])
        #expect(parts.pane.selection == [Self.name("a")])
        #expect(!source.exists("/d/sub"))
        #expect(parts.operations.report == nil)
        #expect(parts.operations.activity == .idle)
    }

    @Test("Selects the row that came after the first deleted one")
    func selectsNextAfterDeleting() async throws {
        let source = MemorySource()
        for name in ["a", "b", "c", "e"] {
            source.addFile("/d/" + name)
        }
        let parts = try await Self.setUp(source)

        parts.pane.selection = [Self.name("b"), Self.name("c")]
        await parts.operations.delete([Self.name("b"), Self.name("c")])

        #expect(Self.names(parts.pane) == ["a", "e"])
        #expect(parts.pane.selection == [Self.name("e")])
    }

    // Runs an operation that waits at a call of the source, and chooses other rows before it goes on.
    private static func choosing(
        _ chosen: [String], during call: MemorySource.Call, of source: MemorySource, in pane: PaneModel,
        _ operation: @escaping @MainActor () async -> Void
    ) async {
        let gate = source.hold(call)
        let running = Task { await operation() }
        #expect(await eventually { source.log.contains(call) })
        pane.selection = Set(chosen.map(name))
        gate.set(true)
        await running.value
    }

    @Test("Leaves what the person chose while rows went to the Trash, or nothing chosen", arguments: [
        (["zz"], ["zz"]),
        ([], []),
        (["a", "zz"], ["zz"]),
        (["a"], ["m"]),
    ] as [([String], [String])])
    func keepsTheChoiceMadeWhileTrashing(chosen: [String], after: [String]) async throws {
        let source = MemorySource()
        for name in ["a", "m", "zz"] {
            source.addFile("/d/" + name)
        }
        source.hasTrash = true
        let parts = try await Self.setUp(source, side: .local)
        parts.pane.selection = [Self.name("a")]

        await Self.choosing(chosen, during: .moveToTrash(Self.path("/d/a")), of: source, in: parts.pane) {
            _ = await parts.operations.moveToTrash([Self.name("a")])
        }

        #expect(Self.names(parts.pane) == ["m", "zz"])
        #expect(parts.pane.selection == Set(after.map(Self.name)))
    }

    @Test("Selects a new folder unless the person chose something else while it was made", arguments: [
        (["zz"], ["zz"]),
        ([], []),
        (["a"], ["new"]),
    ] as [([String], [String])])
    func keepsTheChoiceMadeWhileMakingADirectory(chosen: [String], after: [String]) async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        source.addFile("/d/zz")
        let parts = try await Self.setUp(source)
        parts.pane.selection = [Self.name("a")]

        await Self.choosing(chosen, during: .makeDirectory(Self.path("/d/new")), of: source, in: parts.pane) {
            _ = await parts.operations.makeDirectory(named: "new")
        }

        #expect(Self.names(parts.pane) == ["new", "a", "zz"])
        #expect(parts.pane.selection == Set(after.map(Self.name)))
    }

    @Test("Selects a renamed row unless the person chose something else while it was renamed", arguments: [
        (["zz"], ["zz"]),
        ([], []),
        (["a", "zz"], ["zz"]),
        (["a"], ["b"]),
    ] as [([String], [String])])
    func keepsTheChoiceMadeWhileRenaming(chosen: [String], after: [String]) async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        source.addFile("/d/zz")
        let parts = try await Self.setUp(source)
        parts.pane.selection = [Self.name("a")]

        await Self.choosing(chosen, during: .rename(Self.path("/d/a"), Self.name("b")), of: source, in: parts.pane) {
            _ = await parts.operations.rename(Self.name("a"), to: "b")
        }

        #expect(Self.names(parts.pane) == ["b", "zz"])
        #expect(parts.pane.selection == Set(after.map(Self.name)))
    }

    @Test("Reports what could not be deleted, and keeps those rows")
    func reportsFailures() async throws {
        let source = MemorySource()
        source.addFile("/d/stuck")
        source.addFile("/d/gone")
        source.undeletable = [Self.path("/d/stuck")]
        let parts = try await Self.setUp(source)

        await parts.operations.delete([Self.name("stuck"), Self.name("gone")])

        #expect(Self.names(parts.pane) == ["stuck"])
        let report = try #require(parts.operations.report)
        #expect(report.kind == .delete)
        #expect(report.done == 1)
        #expect(report.failures == [PaneOperations.FailedItem(name: "/d/stuck", reason: .browse(.accessDenied))])
        #expect(report.failureCount == 1)
        #expect(!report.stopped)
        #expect(!report.lostConnection)

        parts.operations.dismissReport()
        #expect(parts.operations.report == nil)
    }

    @Test("Does one operation at a time, and refuses another meanwhile")
    func doesOneAtATime() async throws {
        let source = MemorySource()
        for index in 0..<200 {
            source.addFile("/d/big/f\(index)")
        }
        source.addFile("/d/a")
        let parts = try await Self.setUp(source)
        source.callDelay = 0.005
        let deleting = Task { await parts.operations.delete([Self.name("big")]) }
        #expect(await Self.eventually { parts.operations.isBusy })
        let before = Self.calls(source) { if case .rename = $0 { return true }; return false }

        #expect(await parts.operations.rename(Self.name("a"), to: "b") == nil)
        #expect(Self.calls(source) { if case .rename = $0 { return true }; return false } == before)

        parts.operations.stop()
        await deleting.value
        #expect(!parts.operations.isBusy)
    }

    @Test("Lets the pane navigate while it deletes")
    func letsPaneNavigate() async throws {
        let source = MemorySource()
        for index in 0..<5_000 {
            source.addFile("/d/big/f\(index)")
        }
        source.addFile("/d/other/x")
        let parts = try await Self.setUp(source)
        source.callDelay = 0.002
        let deleting = Task { await parts.operations.delete([Self.name("big")]) }
        #expect(await Self.eventually { source.log.contains(.openListing(Self.path("/d/big"))) })
        let before = source.log.count

        let entering = Task { await parts.pane.enter(Self.name("other")) }

        // Counted in calls of the deletion and not in time, which a busy Mac stretches: a round
        // is some fifty calls, and a deletion that kept the worker would make thousands first.
        #expect(await Self.eventually { source.log.contains(.list(Self.path("/d/other"))) })
        let listed = try #require(source.log.firstIndex(of: .list(Self.path("/d/other"))))
        #expect(listed - before < 1_000)
        await entering.value
        parts.operations.stop()
        await deleting.value
        #expect(Self.names(parts.pane) == ["x"])
    }

    @Test("Stops deleting when told, and says how much it did")
    func stops() async throws {
        let source = MemorySource()
        for index in 0..<5_000 {
            source.addFile("/d/big/f\(index)")
        }
        let parts = try await Self.setUp(source)
        // Files go a batch of 64 at a time: slow calls, so that it is still deleting when told to stop.
        source.callDelay = 0.02
        let deleting = Task { await parts.operations.delete([Self.name("big")]) }
        #expect(await Self.eventually {
            if case .running(.delete, let done, _) = parts.operations.activity { return done > 10 }
            return false
        })

        parts.operations.stop()
        await deleting.value

        let report = try #require(parts.operations.report)
        #expect(report.stopped)
        #expect(report.done > 10)
        #expect(source.exists("/d/big"))
        #expect(Self.names(parts.pane) == ["big"])
        #expect(source.openListings == 0)
    }

    @Test("Says the connection is lost once, with what it did, and leaves the rows stale")
    func losesConnection() async throws {
        let source = MemorySource()
        for index in 0..<100 {
            source.addFile("/d/big/f\(index)")
        }
        let parts = try await Self.setUp(source)
        var lost = 0
        parts.pane.onConnectionLost = { lost += 1 }
        // The disk of /d, the attributes and the disk of /d/big, its opening, its part and a first batch.
        source.failAfter(calls: source.log.count + 6, with: SFTPError.connectionClosed)

        await parts.operations.delete([Self.name("big")])

        let report = try #require(parts.operations.report)
        #expect(report.lostConnection)
        #expect(report.done > 0)
        #expect(parts.pane.isStale)
        #expect(lost == 1)
    }

    @Test("Ends without a report when the pane lets go of its source meanwhile")
    func endsQuietlyWhenDetached() async throws {
        let source = MemorySource()
        for index in 0..<5_000 {
            source.addFile("/d/big/f\(index)")
        }
        let parts = try await Self.setUp(source)
        var lost = 0
        parts.pane.onConnectionLost = { lost += 1 }
        var lines: [String] = []
        parts.operations.onLog = { lines.append($0) }
        // Files go a batch of 256 at a time: slow calls, so that it is still deleting when the pane lets go.
        source.callDelay = 0.05
        let deleting = Task { await parts.operations.delete([Self.name("big")]) }
        #expect(await Self.eventually { source.log.contains(.openListing(Self.path("/d/big"))) })

        parts.pane.detach(keepingItems: false)
        await deleting.value

        #expect(parts.operations.report == nil)
        #expect(lines == [#"Delete 1 item in "/d""#])
        #expect(parts.operations.activity == .idle)
        #expect(lost == 0)
        #expect(source.exists("/d/big"))
    }

    @Test("Leaves the rows of another directory alone when the pane moved meanwhile")
    func leavesOtherDirectoryAlone() async throws {
        let source = MemorySource()
        for index in 0..<300 {
            source.addFile("/d/big/f\(index)")
        }
        source.addFile("/d/other/big")
        let parts = try await Self.setUp(source)
        source.callDelay = 0.002
        let deleting = Task { await parts.operations.delete([Self.name("big")]) }
        #expect(await Self.eventually { source.log.contains(.openListing(Self.path("/d/big"))) })

        await parts.pane.enter(Self.name("other"))
        await deleting.value

        #expect(!source.exists("/d/big"))
        #expect(parts.pane.path == Self.path("/d/other"))
        #expect(Self.names(parts.pane) == ["big"])
    }

    @Test("Never shows a row twice when a refresh and a rename overlap")
    func neverShowsRowTwice() async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        source.addFile("/d/z")
        let parts = try await Self.setUp(source)
        source.callDelay = 0.02

        async let refreshed: Void = parts.pane.refresh()
        async let renamed = parts.operations.rename(Self.name("a"), to: "b")
        _ = await (refreshed, renamed)

        #expect(Self.names(parts.pane) == ["b", "z"])
    }

    @Test("Changes only the bits touched, from the mode the source gives now, and skips what it cannot change")
    func setsPermissions() async throws {
        let source = MemorySource()
        source.addFile("/d/a", mode: 0o644)
        source.addFile("/d/b", mode: 0o664)
        source.addFile("/d/same", mode: 0o644)
        source.addFile("/d/unknown", mode: 0o664)
        source.addLink("/d/link", to: "/d/a")
        source.hidesPermissions = [Self.path("/d/unknown")]
        let parts = try await Self.setUp(source)
        try source.setPermissions(0o666, of: Self.path("/d/a"))
        let names: Set<FileName> = [Self.name("a"), Self.name("b"), Self.name("same"), Self.name("unknown"), Self.name("link")]

        await parts.operations.setPermissions(PermissionChange(touched: 0o022, values: 0), of: names)

        #expect(source.mode(of: "/d/a") == 0o644)
        #expect(source.mode(of: "/d/b") == 0o644)
        #expect(source.mode(of: "/d/unknown") == 0o664)
        #expect(Self.calls(source) { $0 == .setPermissions(0o644, Self.path("/d/same")) } == 0)
        #expect(Self.calls(source) { if case .setPermissions(_, Self.path("/d/link")) = $0 { return true }; return false } == 0)
        let report = try #require(parts.operations.report)
        #expect(report.failures == [
            PaneOperations.FailedItem(name: "/d/link", reason: .isLink),
            PaneOperations.FailedItem(name: "/d/unknown", reason: .kindUnknown),
        ])
        #expect(parts.pane.items.first { $0.displayName == "b" }?.permissions == 0o100644)
        #expect(parts.pane.selection.isEmpty)

        // Not even every bit typed: what the server did not say the kind of could be a link.
        await parts.operations.setPermissions(PermissionChange(touched: 0o7777, values: 0o600), of: [Self.name("unknown")])
        #expect(source.mode(of: "/d/unknown") == 0o664)
        #expect(Self.calls(source) { if case .setPermissions(_, Self.path("/d/unknown")) = $0 { return true }; return false } == 0)
    }

    @Test("Never sets the permissions of a link whose mode comes without its kind")
    func skipsLinkWithoutKind() async throws {
        let source = MemorySource()
        source.addLink("/d/link", to: "/etc/x")
        source.hidesTypes = [Self.path("/d/link")]
        let parts = try await Self.setUp(source)

        await parts.operations.setPermissions(PermissionChange(touched: 0o7777, values: 0o777), of: [Self.name("link")])

        #expect(Self.calls(source) { if case .setPermissions = $0 { return true }; return false } == 0)
        #expect(parts.operations.report?.failures == [PaneOperations.FailedItem(name: "/d/link", reason: .kindUnknown)])
    }

    @Test("Shows the bits it set when the source cannot be asked about the row again")
    func showsBitsWhenNotAskedAgain() async throws {
        let source = MemorySource()
        source.addFile("/d/a", mode: 0o644)
        let parts = try await Self.setUp(source)
        source.failAfter(calls: source.log.count + 2, with: SFTPError.status(code: .failure, message: []))

        await parts.operations.setPermissions(PermissionChange(touched: 0o022, values: 0o022), of: [Self.name("a")])

        #expect(source.mode(of: "/d/a") == 0o666)
        #expect(parts.pane.items.first { $0.displayName == "a" }?.permissions == 0o100666)
    }

    @Test("Changes the permissions of a thousand rows without the cost of one row times all of them")
    func changesManyRowsAtOnce() async throws {
        let source = MemorySource()
        for index in 0..<1_000 {
            source.addFile("/d/f\(index)", mode: 0o644)
        }
        let parts = try await Self.setUp(source)
        let names = Set(parts.pane.items.map(\.name))

        let changes = ObservedChanges { _ = parts.pane.items }
        await parts.operations.setPermissions(PermissionChange(touched: 0o002, values: 0o002), of: names)

        // All the rows change at once: one at a time, sorting and comparing all of them for each, would be a thousand changes.
        #expect(changes.left.count == 1)
        #expect(source.mode(of: "/d/f999") == 0o646)
        #expect(parts.pane.items.allSatisfy { $0.permissions == 0o100646 })
    }

    @Test("Leaves a hidden row it made unselected while hidden rows are not shown")
    func leavesHiddenRowUnselected() async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        let parts = try await Self.setUp(source)
        parts.pane.showsHidden = false
        parts.pane.selection = [Self.name("a")]

        #expect(await parts.operations.makeFile(named: ".env") == nil)
        #expect(source.exists("/d/.env"))
        #expect(parts.pane.selection.isEmpty)
        #expect(await parts.operations.rename(Self.name("a"), to: ".a") == nil)
        #expect(parts.pane.selection.isEmpty)

        parts.pane.showsHidden = true
        #expect(Self.names(parts.pane) == [".a", ".env"])
    }

    @Test("Lets the pane navigate while it changes the permissions of many rows")
    func letsPaneNavigateWhileChangingPermissions() async throws {
        let source = MemorySource()
        for index in 0..<3_000 {
            source.addFile("/d/f\(index)", mode: 0o644)
        }
        source.addFile("/d/other/x")
        let parts = try await Self.setUp(source)
        source.callDelay = 0.002
        let names = Set(parts.pane.items.map(\.name).filter { $0 != Self.name("other") })
        let changing = Task { await parts.operations.setPermissions(PermissionChange(touched: 0o002, values: 0o002), of: names) }
        #expect(await Self.eventually { Self.calls(source) { if case .setPermissions = $0 { return true }; return false } > 0 })
        let before = source.log.count

        let entering = Task { await parts.pane.enter(Self.name("other")) }

        // Counted in calls and not in time: changing every row before listing would make thousands.
        #expect(await Self.eventually { source.log.contains(.list(Self.path("/d/other"))) })
        let listed = try #require(source.log.firstIndex(of: .list(Self.path("/d/other"))))
        #expect(listed - before < 1_000)
        await entering.value
        parts.operations.stop()
        await changing.value
    }

    @Test("Says the connection is lost while changing permissions, without counting it as a failure of a row")
    func losesConnectionChangingPermissions() async throws {
        let source = MemorySource()
        for index in 0..<50 {
            source.addFile("/d/f\(index)", mode: 0o644)
        }
        let parts = try await Self.setUp(source)
        var lost = 0
        parts.pane.onConnectionLost = { lost += 1 }
        source.failAfter(calls: source.log.count + 20, with: SFTPError.connectionClosed)

        await parts.operations.setPermissions(PermissionChange(touched: 0o002, values: 0o002), of: Set(parts.pane.items.map(\.name)))

        let report = try #require(parts.operations.report)
        #expect(report.lostConnection)
        #expect(report.failures.isEmpty)
        #expect(report.done > 0)
        #expect(lost == 1)
    }

    @Test("Ends without a report when the pane lets go of its source while changing permissions")
    func endsQuietlyChangingPermissions() async throws {
        let source = MemorySource()
        for index in 0..<2_000 {
            source.addFile("/d/f\(index)", mode: 0o644)
        }
        let parts = try await Self.setUp(source)
        source.callDelay = 0.002
        let names = Set(parts.pane.items.map(\.name))
        let changing = Task { await parts.operations.setPermissions(PermissionChange(touched: 0o002, values: 0o002), of: names) }
        #expect(await Self.eventually { Self.calls(source) { if case .setPermissions = $0 { return true }; return false } > 0 })

        parts.pane.detach(keepingItems: false)
        await changing.value

        #expect(parts.operations.report == nil)
        #expect(Self.calls(source) { if case .setPermissions = $0 { return true }; return false } < 2_000)
    }

    @Test("Reports what could not go to the Trash")
    func reportsTrashFailures() async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        source.addFile("/d/b")
        source.hasTrash = true
        source.undeletable = [Self.path("/d/b")]
        let parts = try await Self.setUp(source, side: .local)

        #expect(await parts.operations.moveToTrash([Self.name("a"), Self.name("b")]).isEmpty)

        #expect(Self.names(parts.pane) == ["b"])
        #expect(parts.operations.report?.failures == [PaneOperations.FailedItem(name: "/d/b", reason: .browse(.accessDenied))])
        #expect(parts.operations.report?.kind == .trash)
    }

    @Test("Counts what is no longer there as moved to the Trash, without a failure")
    func trashesWhatIsGone() async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        source.addFile("/d/b")
        source.hasTrash = true
        let parts = try await Self.setUp(source, side: .local)
        source.takeAway("/d/b")

        #expect(await parts.operations.moveToTrash([Self.name("a"), Self.name("b")]).isEmpty)

        #expect(Self.names(parts.pane).isEmpty)
        #expect(!source.exists("/d/a"))
        #expect(parts.operations.report == nil)
    }

    @Test("Moves rows to the Trash, and hands back those on a disk without one")
    func movesToTrash() async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        source.addFile("/d/b")
        source.hasTrash = true
        source.noTrash = [Self.path("/d/b")]
        let parts = try await Self.setUp(source, side: .local)

        let left = await parts.operations.moveToTrash([Self.name("a"), Self.name("b")])

        #expect(left == [Self.name("b")])
        #expect(Self.names(parts.pane) == ["b"])
        #expect(!source.exists("/d/a"))
        #expect(parts.operations.report == nil)
    }

    @Test("Writes the start, the end and at most 20 failures to the log, with the server's names in quotes")
    func logsDeletion() async throws {
        let source = MemorySource()
        for index in 0..<29 {
            source.addFile(String(format: "/d/x/f%02d", index))
            source.undeletable.insert(Self.path(String(format: "/d/x/f%02d", index)))
        }
        source.addFile("/d/x/bad\nname")
        source.undeletable.insert(Self.path("/d/x/bad\nname"))
        let parts = try await Self.setUp(source)
        var lines: [String] = []
        parts.operations.onLog = { lines.append($0) }

        await parts.operations.delete([Self.name("x")])

        #expect(lines.first == #"Delete 1 item in "/d""#)
        #expect(lines.last == "Deleted 0; 31 failed")
        #expect(lines.count == 23)
        #expect(lines[lines.count - 2] == "…and 11 more failures")
        #expect(lines.contains(#"Could not delete "/d/x/f28": permission denied"#))
        let failureLines = lines.dropFirst().dropLast(2)
        #expect(failureLines.count == 20)
        #expect(failureLines.allSatisfy { $0.hasPrefix(#"Could not delete ""#) })
        #expect(failureLines.contains { $0.contains("bad\u{240A}name") })
        #expect(lines.allSatisfy { !$0.contains("\n") })
    }

    @Test("Tells where a link points, and asks nothing of the source for a file")
    func givesInformation() async throws {
        let source = MemorySource()
        source.addFile("/d/f")
        source.addLink("/d/l", to: "../elsewhere\u{1B}")
        source.addLink("/d/broken", to: "a\nb")
        source.addLink("/d/reversed", to: "exe\u{202E}gpj.")
        let parts = try await Self.setUp(source)

        let link = try #require(await parts.operations.info(of: Self.name("l")))
        let file = try #require(await parts.operations.info(of: Self.name("f")))

        #expect(link.linkDestination == "../elsewhere\u{241B}")
        // A line break in the destination shows, so that `a\nb` does not look like `a b`.
        #expect(await parts.operations.info(of: Self.name("broken"))?.linkDestination == "a\u{240A}b")
        #expect(await parts.operations.info(of: Self.name("reversed"))?.linkDestination == "exe\u{27E8}202E\u{27E9}gpj.")
        #expect(link.pathText == "/d/l")
        #expect(link.item.kind == .link)
        #expect(file.linkDestination == nil)
        #expect(Self.calls(source) { $0 == .linkDestination(Self.path("/d/f")) } == 0)
        #expect(await parts.operations.info(of: Self.name("missing")) == nil)
    }

    @Test("Asks nothing of the source for no names, or for names the pane does not have")
    func asksNothingForNothing() async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        source.hasTrash = true
        let parts = try await Self.setUp(source)
        let before = source.log.count

        await parts.operations.delete([])
        await parts.operations.delete([Self.name("missing")])
        await parts.operations.setPermissions(PermissionChange(touched: 0o7777, values: 0), of: [Self.name("missing")])
        #expect(await parts.operations.moveToTrash([Self.name("missing")]).isEmpty)
        #expect(await parts.operations.rename(Self.name("missing"), to: "b") == nil)

        #expect(source.log.count == before)
        #expect(parts.operations.report == nil)
    }

    /// An operation whose call the server does not answer.
    enum Unanswered: String, CaseIterable, Sendable {
        case rename, makeDirectory, makeFile

        var call: MemorySource.Call {
            let path = MemorySource.path("/d/new")
            return switch self {
            case .rename: .rename(MemorySource.path("/d/a"), path.lastComponent!)
            case .makeDirectory: .makeDirectory(path)
            case .makeFile: .makeFile(path)
            }
        }

        @MainActor func run(_ operations: PaneOperations) async -> OperationFailure? {
            switch self {
            case .rename: await operations.rename(FileName(Array("a".utf8))!, to: "new")
            case .makeDirectory: await operations.makeDirectory(named: "new")
            case .makeFile: await operations.makeFile(named: "new")
            }
        }
    }

    @Test("Stops waiting for a server that does not answer, says it may have done it, and reads the folder again", arguments: Unanswered.allCases)
    func stopsWaiting(operation: Unanswered) async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        let parts = try await Self.setUp(source)
        var lines: [String] = []
        parts.operations.onLog = { lines.append($0) }
        // Never opened: the operation ends with the server still silent, and so does the listing after it start.
        let gate = source.hold(operation.call)
        defer { gate.set(true) }
        let listing = source.hold(.list(Self.path("/d")))
        defer { listing.set(true) }
        let listings = Self.calls(source) { $0 == .list(Self.path("/d")) }
        var result: OperationFailure??
        Task { result = await operation.run(parts.operations) }
        #expect(await Self.eventually { source.log.contains(operation.call) })

        parts.operations.stop()

        #expect(await Self.eventually { result != nil }, "it waits for a listing the server does not answer either")
        #expect(result == .some(.noAnswer))
        #expect(!parts.operations.isBusy)
        #expect(lines.count == 1)
        #expect(lines.first?.hasSuffix(": gave up waiting for the server; it may still have done it") == true)
        #expect(await Self.eventually { Self.calls(source) { $0 == .list(Self.path("/d")) } == listings + 1 })
        #expect(source.giveUp == nil, "what the pane asks for next would not wait for the server either")
    }

    @Test("Once stopped, waits a second for an answer on its way")
    func waitsASecondOnceStopped() async throws {
        let parts = try await Self.setUp(MemorySource())

        #expect(parts.operations.patience == 1)
    }

    @Test("Takes the answer of a server that was only slow, once stopped", arguments: Unanswered.allCases)
    func waitsForAnAnswerOnItsWay(operation: Unanswered) async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        let parts = try await Self.setUp(source)
        parts.operations.patience = 30
        let gate = source.hold(operation.call)
        defer { gate.set(true) }
        let running = Task { await operation.run(parts.operations) }
        #expect(await Self.eventually { source.log.contains(operation.call) })

        parts.operations.stop()
        gate.set(true)

        #expect(await running.value == nil)
    }

    @Test("Stops changing permissions when the server does not answer, asks for no more rows, and reads the folder again")
    func stopsWaitingForPermissions() async throws {
        let source = MemorySource()
        for name in ["a", "b", "c"] {
            source.addFile("/d/\(name)")
        }
        let parts = try await Self.setUp(source)
        let held = MemorySource.Call.setPermissions(0o600, Self.path("/d/a"))
        let gate = source.hold(held)
        defer { gate.set(true) }
        let listings = Self.calls(source) { $0 == .list(Self.path("/d")) }
        let running = Task {
            await parts.operations.setPermissions(PermissionChange(touched: 0o7777, values: 0o600), of: [Self.name("a"), Self.name("b"), Self.name("c")])
        }
        #expect(await Self.eventually { source.log.contains(held) })

        parts.operations.stop()
        await running.value

        let report = try #require(parts.operations.report)
        #expect(report.failures == [.init(name: "/d/a", reason: .noAnswer)])
        #expect(report.stopped)
        #expect(!report.lostConnection)
        #expect(!source.log.contains(.linkAttributes(Self.path("/d/b"))))
        #expect(await Self.eventually { Self.calls(source) { $0 == .list(Self.path("/d")) } == listings + 1 })
    }

    @Test("Stopped while it changes permissions, asks for no more rows, though the server answers at once")
    func asksForNoMoreRowsOnceStopped() async throws {
        let source = MemorySource()
        for name in ["a", "b"] {
            source.addFile("/d/\(name)")
        }
        let parts = try await Self.setUp(source)
        parts.operations.patience = 3_600
        let held = MemorySource.Call.setPermissions(0o600, Self.path("/d/a"))
        let gate = source.hold(held)
        defer { gate.set(true) }
        let running = Task {
            await parts.operations.setPermissions(PermissionChange(touched: 0o7777, values: 0o600), of: [Self.name("a"), Self.name("b")])
        }
        #expect(await Self.eventually { source.log.contains(held) })

        parts.operations.stop()
        gate.set(true)
        await running.value

        #expect(!source.log.contains(.linkAttributes(Self.path("/d/b"))))
    }

    @Test("Waits for where a link points as long as it takes, also after an operation was stopped")
    func waitsForInformationOnceStopped() async throws {
        let source = MemorySource()
        source.addLink("/d/l", to: "target")
        let parts = try await Self.setUp(source)
        parts.operations.patience = 0
        parts.operations.stop()
        let held = MemorySource.Call.linkDestination(Self.path("/d/l"))
        let gate = source.hold(held)
        defer { gate.set(true) }
        let running = Task { await parts.operations.info(of: Self.name("l")) }
        #expect(await Self.eventually { source.log.contains(held) })

        #expect(source.giveUp == nil)
        gate.set(true)

        #expect(await running.value?.linkDestination == "target")
    }

    @Test("Stops deleting when the server does not answer, wherever the deletion is, and reads the folder again", arguments: [
        MemorySource.Call.linkAttributes(MemorySource.path("/d/big")),
        .openListing(MemorySource.path("/d/big")),
        .readListing(MemorySource.path("/d/big")),
        .removeFiles([MemorySource.path("/d/big/f")]),
        .removeDirectory(MemorySource.path("/d/big")),
        .closeListing(MemorySource.path("/d/big")),
    ])
    func stopsWaitingToDelete(held: MemorySource.Call) async throws {
        let source = MemorySource()
        source.addFile("/d/big/f")
        let parts = try await Self.setUp(source)
        let gate = source.hold(held)
        defer { gate.set(true) }
        let listings = Self.calls(source) { $0 == .list(Self.path("/d")) }
        let running = Task { await parts.operations.delete([Self.name("big")]) }
        #expect(await Self.eventually { source.log.contains(held) })

        parts.operations.stop()
        await running.value

        if held == .closeListing(Self.path("/d/big")) {
            // What a CLOSE says changes nothing: the folder was emptied, and is removed.
            #expect(!source.exists("/d/big"))
        } else {
            let report = try #require(parts.operations.report)
            #expect(report.failures.map(\.reason) == [.noAnswer])
            #expect(!report.lostConnection)
            #expect(await Self.eventually { Self.calls(source) { $0 == .list(Self.path("/d")) } == listings + 1 })
        }
        #expect(source.openListings == 0)
    }

    @Test("Says nothing of an operation it stopped waiting for when the pane let go of its source")
    func stopsWaitingQuietlyWhenDetached() async throws {
        let source = MemorySource()
        source.addFile("/d/a")
        let parts = try await Self.setUp(source)
        var lines: [String] = []
        parts.operations.onLog = { lines.append($0) }
        let gate = source.hold(Unanswered.rename.call)
        defer { gate.set(true) }
        let running = Task { await Unanswered.rename.run(parts.operations) }
        #expect(await Self.eventually { source.log.contains(Unanswered.rename.call) })

        parts.pane.detach(keepingItems: false)
        parts.operations.stop()

        #expect(await running.value == nil)
        #expect(lines.isEmpty)
    }

    @Test("Asks where a link points after an operation was stopped, as a stop is only for the operation")
    func asksAfterStop() async throws {
        let source = MemorySource()
        source.addLink("/d/l", to: "/elsewhere")
        let parts = try await Self.setUp(source)
        let held = MemorySource.Call.linkDestination(Self.path("/d/l"))
        let gate = source.hold(held)
        parts.operations.stop()

        let asking = Task { await parts.operations.info(of: Self.name("l")) }
        #expect(await Self.eventually { source.log.contains(held) })
        gate.set(true)

        #expect(await asking.value?.linkDestination == "/elsewhere")
    }

    @Test("Leaves a call of this Mac to end, and says how it went, when told to stop")
    func leavesThisMacAsItIs() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("operations-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data().write(to: folder.appendingPathComponent("a"))
        let started = Latch<Bool>()
        let gate = Latch<Bool>()
        let source = LocalDirectory { url in
            started.set(true)
            _ = gate.wait(until: Date().addingTimeInterval(holdLimit))
            try FileManager.default.removeItem(at: url)
        }
        source.giveUp = { true }
        #expect(source.giveUp == nil)
        let worker = Worker(name: "operations-test")
        let confined = Confined<any DirectorySource>(on: worker)
        try await worker.run { confined.value = source }
        let pane = PaneModel(worker: worker)
        await pane.attach(confined, at: Self.path(folder.path))
        let operations = PaneOperations(pane: pane, side: .local)
        let running = Task { await operations.moveToTrash([Self.name("a")]) }
        #expect(await Self.eventually { started.wait(until: Date()) == true })

        operations.stop()
        #expect(operations.isBusy)
        gate.set(true)

        #expect(await running.value.isEmpty)
        #expect(operations.report == nil)
        #expect(pane.items.isEmpty)
    }
}
