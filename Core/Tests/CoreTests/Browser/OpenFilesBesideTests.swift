// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

@Suite("What the person saved next to a file open for editing", .timeLimit(.minutes(10)))
@MainActor
struct OpenFilesBesideTests {
    typealias Bench = OpenFilesTests.Bench
    typealias Beside = EditFixtures.Beside

    static let name = Fixtures.name("nginx.conf")

    /// Opens a file, and returns the folder its copy is in.
    static func opened(_ bench: Bench) async throws -> URL {
        bench.connect()
        bench.put("nginx.conf", "one\n")
        await bench.open(["nginx.conf"])
        return try bench.copyFolder("nginx.conf").appendingPathComponent("file")
    }

    /// Opens a file and saves changes that wait, and returns the folder its copy is in.
    static func changed(_ bench: Bench) async throws -> URL {
        let files = try await opened(bench)
        // A save that fails waits with its upload on, as it would go by itself once it can.
        bench.server.holdsWrites = { _ in true }
        try bench.save("mine\n", to: "nginx.conf")
        #expect(await OpenFilesTests.eventually { OpenFilesTests.isUploading(bench.row("nginx.conf")) && bench.server.heldCount == 1 })
        bench.lose()
        bench.server.holdsWrites = nil
        #expect(await OpenFilesTests.eventually { bench.row("nginx.conf")?.state == .unsent(.offline) })
        return files
    }

    static func question(_ names: [String], count: Int? = nil) -> OpenFiles.Question {
        .savedBeside(name, names.map(Fixtures.name), count: count ?? names.count)
    }

    static func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    @Test("Asks before closing a file with something saved next to its copy: cancel leaves it all; to the Trash moves that, and closes the row", arguments: Beside.allCases)
    func asksBeforeClosing(_ beside: Beside) async throws {
        let bench = try Bench()
        let files = try await Self.opened(bench)
        try beside.save(in: files)
        let id = try bench.id("nginx.conf")

        bench.files.remove(id)
        #expect(await OpenFilesTests.eventually { bench.files.question == Self.question([beside.rawValue]) })
        #expect(bench.files.questionRow?.id == id)
        #expect(beside.isWhole(in: files))
        bench.files.answer(.keep)
        #expect(bench.files.question == nil)
        #expect(bench.row("nginx.conf") != nil)
        // The copy is still watched and still uploads.
        try bench.save("two\n", to: "nginx.conf")
        #expect(await OpenFilesTests.eventually { bench.text("/srv/nginx.conf") == "two\n" && OpenFilesTests.isUploaded(bench.row("nginx.conf")) })
        bench.files.remove(id)
        #expect(await OpenFilesTests.eventually { bench.files.question != nil })
        #expect(beside.isWhole(in: files))
        bench.files.answer(.go)

        #expect(await OpenFilesTests.eventually { bench.files.rows.isEmpty })
        #expect(beside.isWhole(in: bench.trash.folder))
        #expect(EditFixtures.entries(bench.store).isEmpty)
        #expect(bench.files.question == nil)
        await bench.clean()
    }

    @Test("Still asks about what was saved next to a copy when the connection is lost meanwhile, and does what it is answered")
    func keepsAskingWithoutConnection() async throws {
        let bench = try Bench()
        let files = try await Self.opened(bench)
        try Beside.file.save(in: files)
        bench.files.remove(try bench.id("nginx.conf"))
        #expect(await OpenFilesTests.eventually { bench.files.question == Self.question(["file"]) })

        bench.lose()
        #expect(bench.files.question == Self.question(["file"]))
        bench.files.answer(.go)

        #expect(await OpenFilesTests.eventually { bench.files.rows.isEmpty })
        #expect(Beside.file.isWhole(in: bench.trash.folder))
        await bench.clean()
    }

    @Test("Shows in the Finder what was saved next to a copy, all of it, and leaves the row")
    func showsInFinder() async throws {
        let bench = try Bench()
        let files = try await Self.opened(bench)
        let names = (1...7).map { "note \($0)" }
        for name in names {
            try Data("mine".utf8).write(to: files.appendingPathComponent(name))
        }
        try EditFixtures.leaveRemains(in: files)

        bench.files.remove(try bench.id("nginx.conf"))
        #expect(await OpenFilesTests.eventually { bench.files.question == Self.question(Array(names.prefix(5)), count: 7) })
        bench.files.answer(.showInFinder)

        #expect(await OpenFilesTests.eventually { bench.opened.count == 2 })
        #expect(bench.opened.last == .finder(paths: names.map { Array(files.appendingPathComponent($0).path.utf8) }))
        #expect(bench.row("nginx.conf")?.uploadsOnSave == true)
        #expect(names.allSatisfy { Self.exists(files.appendingPathComponent($0)) })
        #expect(Fixtures.names(in: bench.trash.folder).isEmpty)
        await bench.clean()
    }

    @Test("Closes a file with only what macOS leaves next to its copy, asking nothing")
    func closesWithRemains() async throws {
        let bench = try Bench()
        let files = try await Self.opened(bench)
        try EditFixtures.leaveRemains(in: files)

        bench.files.remove(try bench.id("nginx.conf"))

        #expect(await OpenFilesTests.eventually { bench.files.rows.isEmpty })
        #expect(bench.files.question == nil)
        #expect(EditFixtures.entries(bench.store).isEmpty)
        await bench.clean()
    }

    @Test("Asks also before discarding changes with something saved next to the copy; to the Trash moves only that, and discards the changes", arguments: Beside.allCases)
    func asksBeforeDiscarding(_ beside: Beside) async throws {
        let bench = try Bench()
        let files = try await Self.changed(bench)
        try beside.save(in: files)

        bench.files.remove(try bench.id("nginx.conf"))
        #expect(bench.files.question == .discard(Self.name))
        bench.files.answer(.go)
        #expect(await OpenFilesTests.eventually { bench.files.question == Self.question([beside.rawValue]) })
        #expect(beside.isWhole(in: files))
        #expect(EditFixtures.bytes(files.appendingPathComponent("nginx.conf")) == Array("mine\n".utf8))
        bench.files.answer(.go)

        #expect(await OpenFilesTests.eventually { bench.files.rows.isEmpty && !Self.exists(files) })
        #expect(beside.isWhole(in: bench.trash.folder))
        #expect(Fixtures.names(in: bench.trash.folder) == [beside.rawValue])
        #expect(bench.text("/srv/nginx.conf") == "one\n")
        await bench.clean()
    }

    @Test("Uploads nothing by itself of a file whose changes were to be discarded, while asked, once shown in the Finder or when the Trash took nothing", arguments: [true, false])
    func holdsDiscardedChanges(shows: Bool) async throws {
        let bench = try Bench()
        let files = try await Self.changed(bench)
        try Beside.file.save(in: files)
        bench.trash.refuse(["file"])

        bench.files.remove(try bench.id("nginx.conf"))
        bench.files.answer(.go)
        #expect(await OpenFilesTests.eventually { bench.files.question == Self.question(["file"]) })
        try bench.connectAgain()
        try? await Task.sleep(for: .milliseconds(300))
        #expect(bench.text("/srv/nginx.conf") == "one\n")
        #expect(bench.files.question == Self.question(["file"]))
        bench.files.answer(shows ? .showInFinder : .go)
        #expect(await OpenFilesTests.eventually { bench.row("nginx.conf")?.state == .unsent(.uploadOff) })
        #expect(bench.files.question == (shows ? nil : .notMovedToTrash(count: 1)))
        try? await Task.sleep(for: .milliseconds(300))

        #expect(bench.text("/srv/nginx.conf") == "one\n")
        #expect(Beside.file.isWhole(in: files))
        await bench.clean()
    }

    @Test("Uploads nothing of a file being discarded while it looks for something saved next to the copy")
    func holdsDiscardedChangesWhileLooking() async throws {
        let hold = OpenFilesTests.Hold()
        var held: EditCopy?
        let bench = try Bench(makeWatch: { copy, _, _, _ in
            copy.whileCloning = { hold.pass() }
            held = copy
            return EditWatch(copy, onQuiet: {}, onBusy: {})
        })
        let files = try await Self.opened(bench)
        let copy = try #require(held)
        let id = try bench.id("nginx.conf")
        bench.lose()
        try Beside.file.save(in: files)
        try bench.save("mine\n", to: "nginx.conf")
        bench.files.uploadNow(id)
        #expect(await OpenFilesTests.eventually { bench.row("nginx.conf")?.hasChanges == true && bench.row("nginx.conf")?.state == .unsent(.offline) })
        for uploads in [false, true] {
            bench.files.setUploadsOnSave(uploads, row: id)
            #expect(await OpenFilesTests.eventually { copy.record.uploadsOnSave == uploads })
        }
        hold.arm()
        Thread.detachNewThread { _ = try? copy.snapshot() }
        #expect(await OpenFilesTests.eventually { hold.isEntered })

        bench.files.remove(id)
        #expect(bench.files.question == .discard(Self.name))
        bench.files.answer(.go)
        try bench.connectAgain()
        #expect(await OpenFilesTests.eventually { bench.row("nginx.conf")?.state == .unsent(.waitingAnswer) })
        #expect(bench.files.question == nil)
        hold.open()

        #expect(await OpenFilesTests.eventually { bench.files.question == Self.question(["file"]) })
        bench.files.answer(.showInFinder)
        #expect(await OpenFilesTests.eventually { !copy.record.uploadsOnSave })
        #expect(bench.row("nginx.conf")?.state == .unsent(.uploadOff))
        #expect(bench.text("/srv/nginx.conf") == "one\n")
        #expect(bench.writes == 0)
        await bench.clean()
    }

    @Test("Keeps the row, and says how many, when something could not be moved to the Trash; what was gone already needs no moving")
    func tellsWhatTheTrashDidNotTake() async throws {
        let bench = try Bench()
        let files = try await Self.opened(bench)
        for beside in Beside.allCases {
            try beside.save(in: files)
        }
        bench.trash.refuse(["folder"])

        bench.files.remove(try bench.id("nginx.conf"))
        #expect(await OpenFilesTests.eventually { bench.files.question == Self.question(["file", "folder", "link"]) })
        try FileManager.default.removeItem(at: files.appendingPathComponent("file"))
        bench.files.answer(.go)

        #expect(await OpenFilesTests.eventually { bench.files.question == .notMovedToTrash(count: 1) })
        #expect(bench.row("nginx.conf") != nil)
        #expect(Beside.folder.isWhole(in: files))
        #expect(Beside.link.isWhole(in: bench.trash.folder))
        await bench.clean()
    }

    @Test("Asks again for what was saved next to the copy while the question was on screen, moving to the Trash only what it named")
    func asksAgainAboutWhatCameLater() async throws {
        let bench = try Bench()
        let files = try await Self.opened(bench)
        try Beside.file.save(in: files)
        bench.files.remove(try bench.id("nginx.conf"))
        #expect(await OpenFilesTests.eventually { bench.files.question == Self.question(["file"]) })
        try Beside.folder.save(in: files)

        bench.files.answer(.go)

        #expect(await OpenFilesTests.eventually { bench.files.question == Self.question(["folder"]) })
        #expect(Fixtures.names(in: bench.trash.folder) == ["file"])
        #expect(Beside.folder.isWhole(in: files))
        await bench.clean()
    }

    @Test("Keeps a copy with something saved next to it when asked for the new file of the server, downloading nothing, until that is in the Trash", arguments: Beside.allCases)
    func keepsOldCopy(_ beside: Beside) async throws {
        let bench = try Bench()
        let files = try await Self.opened(bench)
        try beside.save(in: files)
        bench.put("nginx.conf", "two, longer\n", modified: 1_700_000_100)
        let path = try bench.copyPath("nginx.conf")
        await bench.open(["nginx.conf"])
        let openings = bench.openings

        bench.files.answer(.go)
        #expect(await OpenFilesTests.eventually { bench.files.question == Self.question([beside.rawValue]) })
        #expect(beside.isWhole(in: files))
        #expect(try bench.copyPath("nginx.conf") == path)
        #expect(bench.openings == openings)
        bench.files.answer(.go)

        #expect(await OpenFilesTests.eventually { bench.opened.count == 2 })
        #expect(beside.isWhole(in: bench.trash.folder))
        #expect(EditFixtures.bytes(EditFixtures.url(try bench.copyPath("nginx.conf"))) == Array("two, longer\n".utf8))
        #expect(EditFixtures.entries(bench.store).count == 1)
        await bench.clean()
    }

    @Test("Keeps the old copy, still in use, when something is saved next to it while the new file downloads")
    func keepsOldCopyWithSomethingSavedMeanwhile() async throws {
        let bench = try Bench()
        let files = try await Self.opened(bench)
        let path = try bench.copyPath("nginx.conf")
        bench.put("nginx.conf", "two, longer\n", modified: 1_700_000_100)
        await bench.open(["nginx.conf"])
        bench.server.holdsReads = { _ in true }
        bench.files.answer(.go)
        #expect(await OpenFilesTests.eventually { bench.server.heldCount == 1 })
        try Beside.file.save(in: files)
        bench.server.holdsReads = nil
        bench.transport.release(bench.server.takeHeld())

        #expect(await OpenFilesTests.eventually { bench.files.question == Self.question(["file"]) })
        #expect(try bench.copyPath("nginx.conf") == path)
        #expect(Beside.file.isWhole(in: files))
        #expect(await OpenFilesTests.eventually { EditFixtures.entries(bench.store).count == 1 })
        bench.files.answer(.keep)
        try bench.save("three\n", to: "nginx.conf")
        #expect(await OpenFilesTests.eventually {
            if case .changedOnServer? = bench.files.question { true } else { false }
        })
        #expect(bench.opened.count == 1)
        await bench.clean()
    }

    @Test("Goes on with the new file of the server when the old copy cannot be removed, as with its file locked, and leaves the old one in its folder")
    func leavesALockedOldCopy() async throws {
        let bench = try Bench()
        let old = try await Self.opened(bench).appendingPathComponent("nginx.conf")
        try #require(chflags(old.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { chflags(old.path, 0) }
        bench.put("nginx.conf", "two, longer\n", modified: 1_700_000_100)
        await bench.open(["nginx.conf"])

        bench.files.answer(.go)

        #expect(await OpenFilesTests.eventually { bench.opened.count == 2 })
        #expect(EditFixtures.bytes(EditFixtures.url(try bench.copyPath("nginx.conf"))) == Array("two, longer\n".utf8))
        #expect(EditFixtures.bytes(old) == Array("one\n".utf8))
        try bench.save("three\n", to: "nginx.conf")
        #expect(await OpenFilesTests.eventually { bench.text("/srv/nginx.conf") == "three\n" })
        chflags(old.path, 0)
        await bench.clean()
    }

    @Test("Leaves at closing the window what was saved next to a copy, asking nothing, and gives the copy back once connected again")
    func keepsAtClosing() async throws {
        let bench = try Bench()
        let files = try await Self.opened(bench)
        try Beside.file.save(in: files)

        await bench.files.close()

        #expect(Beside.file.isWhole(in: files))
        #expect(bench.files.question == nil)
        let taken = EditFixtures.takeLoose(1, of: bench.identity, from: bench.store)
        #expect(taken.count == 1)
        taken.forEach { $0.release() }
        await bench.clean()
    }
}
