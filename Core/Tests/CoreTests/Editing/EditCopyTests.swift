// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation
import Testing
@testable import Core

@Suite("Copy of a file being edited", .timeLimit(.minutes(10)), .onOwnThreads)
struct EditCopyTests {
    enum Change: String, CaseIterable, Sendable {
        case replacedKeepingSizeAndTime, grownKeepingTime, rewrittenKeepingSize
    }

    static func permissions(_ url: URL) -> UInt32? {
        Fixtures.permissions(url).map { $0 & 0o777 }
    }

    static func modification(_ url: URL) throws -> timespec {
        var info = stat()
        try #require(lstat(url.path, &info) == 0)
        return info.st_mtimespec
    }

    static func setModification(_ url: URL, _ time: timespec) throws {
        var times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)), time]
        try #require(utimensat(AT_FDCWD, url.path, &times, AT_SYMLINK_NOFOLLOW) == 0)
    }

    static func append(_ bytes: [UInt8], to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(bytes))
        try handle.close()
    }

    static func overwrite(_ bytes: [UInt8], in url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: Data(bytes))
        try handle.close()
    }

    static func change(_ url: URL, by change: Change) throws {
        let before = try modification(url)
        switch change {
        case .replacedKeepingSizeAndTime:
            let replacement = url.deletingLastPathComponent().appendingPathComponent("replacement")
            try Data("HOLA".utf8).write(to: replacement)
            try setModification(replacement, before)
            try #require(rename(replacement.path, url.path) == 0)
        case .grownKeepingTime:
            try append(Array("!".utf8), to: url)
            try setModification(url, before)
        case .rewrittenKeepingSize:
            usleep(10_000)
            try overwrite(Array("HOLA".utf8), in: url)
        }
    }

    static func hdiutil(_ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        do {
            try process.run()
        } catch {
            return false
        }
        endIfStuck(process)
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    static func mounted(_ url: URL) -> Bool {
        var mounts: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&mounts, MNT_NOWAIT)
        guard count > 0, let mounts else {
            return false
        }
        return (0..<Int(count)).contains { index in
            var point = mounts[index].f_mntonname
            return withUnsafeBytes(of: &point) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } == url.path
        }
    }

    @Test("Makes the folders in 700, and record.json, lock, base and outgoing in 600 whatever the file had")
    func makesPrivateFiles() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let store = try EditFixtures.store(parent)
        let copy = try store.create(try EditFixtures.record())
        let file = EditFixtures.file(of: copy)
        try Data("hola".utf8).write(to: file)
        try #require(chmod(file.path, 0o644) == 0)

        try copy.makeBase()
        try Data("adios".utf8).write(to: file)
        let snapshot = try copy.snapshot()

        let folder = EditFixtures.folder(of: copy)
        #expect(snapshot == .taken(size: 5))
        #expect(Self.permissions(parent.appendingPathComponent(EditStore.folderName)) == 0o700)
        #expect(Self.permissions(folder) == 0o700)
        #expect(Self.permissions(folder.appendingPathComponent("file")) == 0o700)
        #expect(Self.permissions(folder.appendingPathComponent("record.json")) == 0o600)
        #expect(Self.permissions(folder.appendingPathComponent("lock")) == 0o600)
        #expect(Self.permissions(folder.appendingPathComponent("base")) == 0o600)
        #expect(Self.permissions(folder.appendingPathComponent("outgoing")) == 0o600)
        #expect(Self.permissions(file) == 0o644)
    }

    @Test("Snapshots the file of the copy into outgoing, and nothing else of file/")
    func snapshotsFile() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try EditFixtures.copy(in: try EditFixtures.store(parent))
        let file = EditFixtures.file(of: copy)
        try Data("server {}\n".utf8).write(to: file)
        try Data("saved as".utf8).write(to: file.deletingLastPathComponent().appendingPathComponent("other.conf"))

        let snapshot = try copy.snapshot()

        let folder = EditFixtures.folder(of: copy)
        #expect(snapshot == .taken(size: 10))
        #expect(EditFixtures.bytes(folder.appendingPathComponent("outgoing")) == Array("server {}\n".utf8))
        #expect(Fixtures.names(in: folder) == ["base", "file", "lock", "outgoing", "record.json"])
    }

    @Test("Refuses a link in the place of the file and clones nothing of what it leads to, even its own base")
    func refusesLink() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try EditFixtures.copy(in: try EditFixtures.store(parent))
        let file = EditFixtures.file(of: copy)
        let outside = parent.appendingPathComponent("secret")
        try Data("hola".utf8).write(to: outside)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: outside)

        let snapshot = try copy.snapshot()

        let folder = EditFixtures.folder(of: copy)
        #expect(snapshot == .notRegularFile)
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("outgoing").path))
        #expect(try !copy.fileMatchesBase())
        #expect(throws: (any Error).self) {
            try copy.makeBase()
        }
        #expect(EditFixtures.bytes(folder.appendingPathComponent("base")) == Array("hola".utf8))
    }

    @Test("Says the file is missing")
    func saysMissing() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try EditFixtures.copy(in: try EditFixtures.store(parent))
        try FileManager.default.removeItem(at: EditFixtures.file(of: copy))

        let snapshot = try copy.snapshot()

        #expect(snapshot == .missing)
        #expect(try !copy.fileMatchesBase())
    }

    @Test("Refuses a folder or a named pipe in the place of the file, without waiting for a writer")
    func refusesFolderAndPipe() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let store = try EditFixtures.store(parent)
        let folder = try EditFixtures.copy(in: store, "a.conf")
        let pipe = try EditFixtures.copy(in: store, "b.conf")
        try FileManager.default.removeItem(at: EditFixtures.file(of: folder))
        try FileManager.default.createDirectory(at: EditFixtures.file(of: folder), withIntermediateDirectories: false)
        try FileManager.default.removeItem(at: EditFixtures.file(of: pipe))
        try #require(mkfifo(EditFixtures.file(of: pipe).path, 0o600) == 0)

        #expect(try folder.snapshot() == .notRegularFile)
        #expect(try pipe.snapshot() == .notRegularFile)
        #expect(try !pipe.fileMatchesBase())
    }

    @Test("Throws away a snapshot of a file that changed while it was cloned, and keeps the one before", arguments: Change.allCases)
    func throwsAwayChanged(change: Change) throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try EditFixtures.copy(in: try EditFixtures.store(parent))
        let file = EditFixtures.file(of: copy)
        try Data("adios".utf8).write(to: file)
        try #require(try copy.snapshot() == .taken(size: 5))
        try Data("bien".utf8).write(to: file)
        copy.whileCloning = {
            try? Self.change(file, by: change)
        }

        let snapshot = try copy.snapshot()

        let folder = EditFixtures.folder(of: copy)
        #expect(snapshot == .changedWhileCopying)
        #expect(EditFixtures.bytes(folder.appendingPathComponent("outgoing")) == Array("adios".utf8))
        #expect(Fixtures.names(in: folder) == ["base", "file", "lock", "outgoing", "record.json"])
    }

    @Test("Copies instead of cloning on a disk that takes no clones: the same bytes, in 600")
    func copiesWithoutClones() throws {
        let parent = try EditFixtures.parent("edit-hfs")
        defer { try? FileManager.default.removeItem(at: parent) }
        let image = parent.appendingPathComponent("plain.dmg").path
        let mountPoint = parent.appendingPathComponent("plain")
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: false)
        try #require(Self.hdiutil(["create", "-size", "5m", "-fs", "HFS+", "-volname", "plain", "-quiet", image]))
        try #require(Self.hdiutil(["attach", "-nobrowse", "-noverify", "-noautoopen", "-mountpoint", mountPoint.path, "-quiet", image]))
        do {
            defer { _ = Self.hdiutil(["detach", mountPoint.path, "-force", "-quiet"]) }
            try Self.copyOnDiskWithoutClones(mountPoint)
        }
        #expect(!Self.mounted(mountPoint))
    }

    static func copyOnDiskWithoutClones(_ mountPoint: URL) throws {
        let copy = try EditFixtures.copy(in: try EditFixtures.store(mountPoint), bytes: Array("hola".utf8))
        let file = EditFixtures.file(of: copy)
        try #require(chmod(file.path, 0o644) == 0)
        try Data("adios".utf8).write(to: file)

        let snapshot = try copy.snapshot()

        let folder = EditFixtures.folder(of: copy)
        #expect(snapshot == .taken(size: 5))
        #expect(EditFixtures.bytes(folder.appendingPathComponent("base")) == Array("hola".utf8))
        #expect(EditFixtures.bytes(folder.appendingPathComponent("outgoing")) == Array("adios".utf8))
        #expect(Self.permissions(folder.appendingPathComponent("base")) == 0o600)
        #expect(Self.permissions(folder.appendingPathComponent("outgoing")) == 0o600)
        #expect(try copy.outgoingDiffers())
        copy.release()
    }

    @Test("Tells outgoing from base by its size and by one byte, and counts no base as different")
    func tellsOutgoingFromBase() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try EditFixtures.copy(in: try EditFixtures.store(parent), bytes: Array("abcd".utf8))
        let file = EditFixtures.file(of: copy)

        try Data("abce".utf8).write(to: file)
        _ = try copy.snapshot()
        #expect(try copy.outgoingDiffers())
        try Data("abcd".utf8).write(to: file)
        _ = try copy.snapshot()
        #expect(try !copy.outgoingDiffers())
        try Data("abcde".utf8).write(to: file)
        _ = try copy.snapshot()
        #expect(try copy.outgoingDiffers())
        try Data("abcd".utf8).write(to: file)
        _ = try copy.snapshot()
        try FileManager.default.removeItem(at: EditFixtures.folder(of: copy).appendingPathComponent("base"))
        #expect(try copy.outgoingDiffers())
    }

    @Test("Tells whether the file is its base now, by every byte")
    func tellsFileFromBase() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try EditFixtures.copy(in: try EditFixtures.store(parent), bytes: Array("abcd".utf8))
        let file = EditFixtures.file(of: copy)

        #expect(try copy.fileMatchesBase())
        try Data("abce".utf8).write(to: file)
        #expect(try !copy.fileMatchesBase())
        try Data("abcd".utf8).write(to: file)
        #expect(try copy.fileMatchesBase())
        try FileManager.default.removeItem(at: EditFixtures.folder(of: copy).appendingPathComponent("base"))
        #expect(try !copy.fileMatchesBase())
    }

    @Test("Puts outgoing in the place of base, and removes outgoing")
    func promotesAndRemovesOutgoing() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try EditFixtures.copy(in: try EditFixtures.store(parent))
        let file = EditFixtures.file(of: copy)
        let folder = EditFixtures.folder(of: copy)
        try Data("adios".utf8).write(to: file)
        _ = try copy.snapshot()

        let sent = try #require(try copy.snapshotIdentity())
        #expect(try copy.promoteOutgoing(ifStill: sent))

        #expect(EditFixtures.bytes(folder.appendingPathComponent("base")) == Array("adios".utf8))
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("outgoing").path))
        #expect(try copy.fileMatchesBase())

        try Data("otra vez".utf8).write(to: file)
        _ = try copy.snapshot()
        try copy.removeOutgoing()

        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("outgoing").path))
        #expect(EditFixtures.bytes(folder.appendingPathComponent("base")) == Array("adios".utf8))
        try copy.removeOutgoing()
    }

    @Test("Leaves base and outgoing as they are when outgoing is no longer the snapshot that was sent, or is gone")
    func promotesOnlyTheSnapshotSent() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try EditFixtures.copy(in: try EditFixtures.store(parent))
        let file = EditFixtures.file(of: copy)
        let folder = EditFixtures.folder(of: copy)
        try Data("sent".utf8).write(to: file)
        _ = try copy.snapshot()
        let sent = try #require(try copy.snapshotIdentity())
        #expect(sent.size == 4)
        try Data("sent".utf8).write(to: file)
        _ = try copy.snapshot()

        #expect(try !copy.promoteOutgoing(ifStill: sent))

        #expect(EditFixtures.bytes(folder.appendingPathComponent("base")) == Array("hola".utf8))
        #expect(EditFixtures.bytes(folder.appendingPathComponent("outgoing")) == Array("sent".utf8))
        try copy.removeOutgoing()
        #expect(try copy.snapshotIdentity() == nil)
        #expect(try !copy.promoteOutgoing(ifStill: sent))
        #expect(EditFixtures.bytes(folder.appendingPathComponent("base")) == Array("hola".utf8))
    }

    @Test("Takes no snapshot while the record says an upload began, and leaves outgoing as it was", arguments: [false, true])
    func takesNoSnapshotWhileUploading(_ hasOutgoing: Bool) throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try EditFixtures.copy(in: try EditFixtures.store(parent))
        let file = EditFixtures.file(of: copy)
        let outgoing = EditFixtures.folder(of: copy).appendingPathComponent("outgoing")
        try Data("sent".utf8).write(to: file)
        if hasOutgoing {
            _ = try copy.snapshot()
        }
        let before = try copy.snapshotIdentity()
        var record = copy.record
        record.state = .uploading(before: FileAttributes(size: 4), after: FileAttributes(size: 4))
        try copy.save(record)
        try Data("saved meanwhile".utf8).write(to: file)

        #expect(try copy.snapshot() == .uploadPending)

        #expect(try copy.snapshotIdentity() == before)
        #expect(EditFixtures.bytes(outgoing) == (hasOutgoing ? Array("sent".utf8) : nil))
        record.state = .open
        try copy.save(record)
        #expect(try copy.snapshot() == .taken(size: 15))
    }

    @Test("Removes a copy whose file/ has links to a folder and a file outside, and leaves everything outside")
    func removesWithoutFollowingLinks() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let store = try EditFixtures.store(parent)
        let copy = try EditFixtures.copy(in: store)
        let outside = parent.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside.appendingPathComponent("inner"), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: outside.appendingPathComponent("a"))
        try Data("b".utf8).write(to: outside.appendingPathComponent("inner/b"))
        let files = EditFixtures.file(of: copy).deletingLastPathComponent()
        let folder = EditFixtures.folder(of: copy)
        try FileManager.default.createSymbolicLink(at: files.appendingPathComponent("out"), withDestinationURL: outside)
        try FileManager.default.createDirectory(at: files.appendingPathComponent("sub"), withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: files.appendingPathComponent("sub/a"), withDestinationURL: outside.appendingPathComponent("a"))
        try Data("finder".utf8).write(to: folder.appendingPathComponent(".DS_Store"))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("away"), withDestinationURL: outside)

        try copy.remove(withFilesBeside: true)

        #expect(EditFixtures.entries(store).isEmpty)
        #expect(Fixtures.names(in: outside) == ["a", "inner"])
        #expect(EditFixtures.bytes(outside.appendingPathComponent("a")) == Array("a".utf8))
        #expect(EditFixtures.bytes(outside.appendingPathComponent("inner/b")) == Array("b".utf8))
    }

    @Test("With a link to a folder outside in the place of file/, removes nothing of that folder and is not taken for removed", arguments: [EditRecord.State.open, .downloading], [false, true])
    func followsNoLinkInThePlaceOfItsFolder(state: EditRecord.State, withFilesBeside: Bool) throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let store = try EditFixtures.store(parent)
        let copy = try EditFixtures.copy(in: store, state: state)
        let files = EditFixtures.file(of: copy).deletingLastPathComponent()
        let folder = EditFixtures.folder(of: copy)
        let outside = parent.appendingPathComponent("outside")
        try FileManager.default.moveItem(at: files, to: outside)
        try EditFixtures.leaveRemains(in: outside)
        let names = Fixtures.names(in: outside)
        try FileManager.default.createSymbolicLink(at: files, withDestinationURL: outside)

        #expect(throws: POSIXError.self) { try copy.remove(withFilesBeside: withFilesBeside) }
        copy.release()
        let swept = store.sweep(now: Date().addingTimeInterval(2 * EditStore.idleBeforeRemoval))
        let discarded = store.discardLoose(of: Summary.Server(copy.record.server))

        #expect(swept.removed == 0)
        #expect(swept.kept == 1)
        #expect(discarded.removed == 0)
        #expect(Fixtures.names(in: outside) == names)
        #expect(EditFixtures.bytes(outside.appendingPathComponent("nginx.conf")) == Array("hola".utf8))
        #expect(Fixtures.names(in: folder).contains("record.json"))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: files.path) == outside.path)
    }

    @Test("Removes a link of its own folder that leads to a locked file outside, and leaves that file locked and whole", arguments: [false, true])
    func leavesLockedWhatALinkLeadsTo(linkIsLocked: Bool) throws {
        let parent = try EditFixtures.parent()
        let store = try EditFixtures.store(parent)
        let copy = try EditFixtures.copy(in: store)
        let outside = parent.appendingPathComponent("outside.txt")
        let link = EditFixtures.folder(of: copy).appendingPathComponent("outgoing.new")
        defer {
            [outside, link].forEach { lchflags($0.path, 0) }
            try? FileManager.default.removeItem(at: parent)
        }
        try Data("theirs".utf8).write(to: outside)
        try #require(chflags(outside.path, UInt32(UF_IMMUTABLE)) == 0)
        let isOutsideWhole = {
            var info = stat()
            return lstat(outside.path, &info) == 0 && info.st_flags & UInt32(UF_IMMUTABLE) != 0
                && EditFixtures.bytes(outside) == Array("theirs".utf8)
        }
        let putLink = {
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
            try #require(!linkIsLocked || lchflags(link.path, UInt32(UF_IMMUTABLE)) == 0)
        }

        try putLink()
        #expect(try copy.snapshot() == .taken(size: 4))
        #expect(isOutsideWhole())
        try putLink()
        try copy.remove()

        #expect(isOutsideWhole())
        #expect(EditFixtures.entries(store).isEmpty)
    }

    @Test("Names what the person saved next to the file, and not the file nor what macOS leaves by itself")
    func namesFilesBeside() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try EditFixtures.copy(in: try EditFixtures.store(parent))
        let files = EditFixtures.file(of: copy).deletingLastPathComponent()
        try EditFixtures.leaveRemains(in: files)
        #expect(try copy.filesBeside().isEmpty)

        for beside in EditFixtures.Beside.allCases {
            try beside.save(in: files)
        }
        for name in ["nginx.conf copy", ".hidden", "DS_Store"] {
            try Data().write(to: files.appendingPathComponent(name))
        }

        #expect(try copy.filesBeside() == [".hidden", "DS_Store", "file", "folder", "link", "nginx.conf copy"].map(Fixtures.name))
        try FileManager.default.removeItem(at: files)
        #expect(try copy.filesBeside().isEmpty)
    }

    @Test("Knows its file when an editor leaves its name with the accents apart, and removes it as its own")
    func knowsItsFileTakenApart() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let store = try EditFixtures.store(parent)
        let name = "caf\u{E9}.conf"
        let copy = try EditFixtures.copy(in: store, name)
        let files = Array(copy.filePath.dropLast(name.utf8.count))
        let apart = files + Array("cafe\u{301}.conf".utf8) + [0]
        #expect(unlink(String(decoding: copy.filePath, as: UTF8.self)) == 0)
        let descriptor = apart.map { CChar(bitPattern: $0) }.withUnsafeBufferPointer { open($0.baseAddress!, O_CREAT | O_EXCL | O_WRONLY, 0o644) }
        try #require(descriptor >= 0)
        #expect(Array("hola".utf8).withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) } == 4)
        close(descriptor)

        #expect(try copy.fileMatchesBase())
        #expect(try copy.filesBeside().isEmpty)
        try EditFixtures.Beside.file.save(in: EditFixtures.url(Array(files.dropLast())))
        #expect(try copy.filesBeside() == [Fixtures.name("file")])
        #expect(throws: FilesBeside.self) { try copy.remove() }
        #expect(unlink(String(decoding: files, as: UTF8.self) + "file") == 0)

        try copy.remove()

        #expect(EditFixtures.entries(store).isEmpty)
    }

    @Test("Takes other names of the file, next to it, for something the person saved")
    func keepsAnotherNameOfTheFile() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try EditFixtures.copy(in: try EditFixtures.store(parent))
        let file = EditFixtures.file(of: copy)
        // Enough of them for the disk to list some before the file of the copy.
        let names = (10..<30).map { "again\($0).conf" }
        let others = names.map { file.deletingLastPathComponent().appendingPathComponent($0) }
        #expect(others.allSatisfy { link(file.path, $0.path) == 0 })

        #expect(throws: FilesBeside(names: names.map(Fixtures.name))) { try copy.remove() }

        #expect(others.allSatisfy { EditFixtures.bytes($0) == Array("hola".utf8) })
        copy.release()
    }

    @Test("Removes nothing with something of the person next to the file, and is still held and in use", arguments: EditFixtures.Beside.allCases)
    func keepsWhatIsBeside(_ beside: EditFixtures.Beside) throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let store = try EditFixtures.store(parent)
        let copy = try EditFixtures.copy(in: store)
        let files = EditFixtures.file(of: copy).deletingLastPathComponent()
        try beside.save(in: files)
        let before = Fixtures.names(in: EditFixtures.folder(of: copy))

        #expect(throws: FilesBeside(names: [Fixtures.name(beside.rawValue)])) {
            try copy.remove()
        }

        #expect(beside.isWhole(in: files))
        #expect(try copy.fileMatchesBase())
        #expect(Fixtures.names(in: EditFixtures.folder(of: copy)) == before)
        #expect(store.takeLoose(of: copy.record.server).isEmpty)
    }

    @Test("Removes nothing when the folder of the file cannot be read, and is still held")
    func keepsWhatCannotBeRead() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let store = try EditFixtures.store(parent)
        let copy = try EditFixtures.copy(in: store)
        let files = EditFixtures.file(of: copy).deletingLastPathComponent()
        try EditFixtures.Beside.file.save(in: files)
        try #require(chmod(files.path, 0o300) == 0)
        defer { chmod(files.path, 0o700) }

        #expect(throws: POSIXError(.EACCES)) {
            try copy.remove()
        }

        try #require(chmod(files.path, 0o700) == 0)
        #expect(EditFixtures.Beside.file.isWhole(in: files))
        #expect(try copy.fileMatchesBase())
    }

    @Test("Keeps what is saved next to the file while the copy is being removed", arguments: EditFixtures.Beside.allCases)
    func keepsWhatIsSavedWhileRemoving(_ beside: EditFixtures.Beside) throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let store = try EditFixtures.store(parent)
        let copy = try EditFixtures.copy(in: store)
        let files = EditFixtures.file(of: copy).deletingLastPathComponent()
        copy.beforeRemoving = { _ = try? beside.save(in: files) }

        #expect(throws: POSIXError(.ENOTEMPTY)) {
            try copy.remove()
        }

        #expect(beside.isWhole(in: files))
        #expect(EditFixtures.takeLoose(1, of: copy.record.server, from: store).count == 1)
    }

    @Test("Takes snapshots of a file the person locked and unlocked, leaving the file locked while it is, and removes the copy", arguments: [UF_IMMUTABLE, UF_APPEND])
    func snapshotsLockedFile(lock: Int32) throws {
        let parent = try EditFixtures.parent()
        let store = try EditFixtures.store(parent)
        let copy = try EditFixtures.copy(in: store)
        let file = EditFixtures.file(of: copy)
        let folder = EditFixtures.folder(of: copy)
        defer {
            for url in [file] + Fixtures.names(in: folder).map(folder.appendingPathComponent) {
                lchflags(url.path, 0)
            }
            try? FileManager.default.removeItem(at: parent)
        }
        try #require(chflags(file.path, UInt32(lock)) == 0)

        #expect(try copy.snapshot() == .taken(size: 4))
        var info = stat()
        try #require(lstat(file.path, &info) == 0)
        #expect(info.st_flags & UInt32(lock) != 0)
        #expect(Fixtures.names(in: folder) == ["base", "file", "lock", "outgoing", "record.json"])
        try #require(chflags(file.path, 0) == 0)
        try Data("adios".utf8).write(to: file)
        #expect(try copy.snapshot() == .taken(size: 5))
        #expect(EditFixtures.bytes(folder.appendingPathComponent("outgoing")) == Array("adios".utf8))
        try copy.remove()

        #expect(EditFixtures.entries(store).isEmpty)
    }

    @Test("Takes the place of a locked file of its own left from before, and removes locked files of its own, but not the file the person has locked")
    func removesOnlyItsOwnLockedFiles() throws {
        let parent = try EditFixtures.parent()
        let store = try EditFixtures.store(parent)
        let copy = try EditFixtures.copy(in: store)
        let file = EditFixtures.file(of: copy)
        let folder = EditFixtures.folder(of: copy)
        let (left, base) = (folder.appendingPathComponent("outgoing.new"), folder.appendingPathComponent("base"))
        defer {
            [file, left, base].forEach { lchflags($0.path, 0) }
            try? FileManager.default.removeItem(at: parent)
        }
        try Data("old".utf8).write(to: left)
        try #require(chflags(left.path, UInt32(UF_IMMUTABLE)) == 0)

        #expect(try copy.snapshot() == .taken(size: 4))
        try Data("old".utf8).write(to: left)
        for url in [left, base, file] {
            try #require(chflags(url.path, UInt32(UF_IMMUTABLE)) == 0)
        }
        #expect(throws: POSIXError(.EPERM)) {
            try copy.remove()
        }
        #expect(EditFixtures.bytes(file) == Array("hola".utf8))
        #expect(EditFixtures.bytes(base) == Array("hola".utf8))
        try #require(chflags(file.path, 0) == 0)
        let again = try #require(EditFixtures.takeLoose(1, of: copy.record.server, from: store).first)
        try again.remove()

        #expect(EditFixtures.entries(store).isEmpty)
    }

    @Test("Snapshots a locked file macOS keeps compressed with all its bytes")
    func snapshotsCompressedFile() throws {
        let parent = try EditFixtures.parent()
        let store = try EditFixtures.store(parent)
        let copy = try EditFixtures.copy(in: store)
        let file = EditFixtures.file(of: copy)
        defer {
            lchflags(file.path, 0)
            try? FileManager.default.removeItem(at: parent)
        }
        // The attribute of a compressed file: its mark, the kind 3 (within the attribute), its size, and 0xFF for bytes kept as they are.
        let contents = Array("compressed contents".utf8)
        let attribute = Array("fpmc".utf8) + [3, 0, 0, 0, UInt8(contents.count), 0, 0, 0, 0, 0, 0, 0, 0xFF] + contents
        try Data().write(to: file)
        try #require(setxattr(file.path, "com.apple.decmpfs", attribute, attribute.count, 0, XATTR_SHOWCOMPRESSION) == 0)
        try #require(chflags(file.path, UInt32(UF_COMPRESSED | UF_IMMUTABLE)) == 0)
        try #require(EditFixtures.bytes(file) == contents)

        #expect(try copy.snapshot() == .taken(size: UInt64(contents.count)))

        #expect(EditFixtures.bytes(EditFixtures.folder(of: copy).appendingPathComponent("outgoing")) == contents)
    }

    @Test("Goes into no more than 32 folders inside one another when it removes a copy, and lets go of the lock")
    func stopsGoingDeeper() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let store = try EditFixtures.store(parent)
        let copy = try EditFixtures.copy(in: store)
        let server = copy.record.server
        var deep = EditFixtures.file(of: copy).deletingLastPathComponent()
        for _ in 0..<EditCopy.deepest {
            deep.appendPathComponent("d")
        }
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)

        #expect(throws: POSIXError(.ELOOP)) {
            try copy.remove(withFilesBeside: true)
        }
        #expect(EditFixtures.entries(store) == [copy.id])
        #expect(EditFixtures.takeLoose(1, of: server, from: store).count == 1)
    }

    @Test("Moves lastTouched when the file is written in place, a file appears in file/ or leaves it, and the record is saved")
    func movesLastTouched() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try EditFixtures.copy(in: try EditFixtures.store(parent))
        let file = EditFixtures.file(of: copy)
        let other = file.deletingLastPathComponent().appendingPathComponent("other")
        let actions: [() throws -> Void] = [
            { try Self.overwrite(Array("HOLA".utf8), in: file) },
            { try Data("x".utf8).write(to: other) },
            { try FileManager.default.removeItem(at: other) },
            { try copy.save(copy.record) },
        ]

        for action in actions {
            usleep(10_000)
            let mark = Date()
            #expect(try copy.lastTouched() < mark)
            try action()
            #expect(try copy.lastTouched() >= mark)
        }
    }

    @Test("Counts a change of status as a touch, even with the modification times put back")
    func countsStatusChange() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try EditFixtures.copy(in: try EditFixtures.store(parent))
        let file = EditFixtures.file(of: copy)
        usleep(10_000)
        let mark = Date()

        let past = timespec(tv_sec: 1_000_000_000, tv_nsec: 0)
        try Self.setModification(file, past)
        try Self.setModification(file.deletingLastPathComponent(), past)
        try Self.setModification(EditFixtures.folder(of: copy).appendingPathComponent("record.json"), past)

        #expect(try copy.lastTouched() >= mark)
    }

    @Test("Writes the record whole, and refuses one that reading would refuse, keeping the one before")
    func savesRecord() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try EditFixtures.copy(in: try EditFixtures.store(parent))
        let recordFile = EditFixtures.folder(of: copy).appendingPathComponent("record.json")
        var record = copy.record
        record.state = .uploading(before: FileAttributes(size: 4), after: FileAttributes(size: .max))
        record.uploadsOnSave = false

        try copy.save(record)

        #expect(try EditRecord(decoding: #require(EditFixtures.bytes(recordFile))) == record)
        #expect(copy.record == record)
        #expect(Fixtures.names(in: EditFixtures.folder(of: copy)) == ["base", "file", "lock", "record.json"])

        var broken = record
        broken.remotePath = []
        #expect(throws: EditRecordError.emptyPath) {
            try copy.save(broken)
        }
        #expect(try EditRecord(decoding: #require(EditFixtures.bytes(recordFile))) == record)
        #expect(copy.record == record)
    }

    @Test("Reads the start of the file, and refuses a link with its name and a missing file without reading what is elsewhere")
    func readsTheStartOfTheFile() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try EditFixtures.copy(in: try EditFixtures.store(parent), bytes: Array("server {}\n".utf8))
        let file = EditFixtures.file(of: copy)

        #expect(try copy.fileStart(6) == Array("server".utf8))
        #expect(try copy.fileStart(100) == Array("server {}\n".utf8))

        let outside = parent.appendingPathComponent("secret")
        try Data("secret".utf8).write(to: outside)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: outside)
        #expect(throws: POSIXError(.EFTYPE)) {
            try copy.fileStart(100)
        }
        try FileManager.default.removeItem(at: file)
        #expect(throws: POSIXError(.ENOENT)) {
            try copy.fileStart(100)
        }
    }

    @Test("Opens its own folder again for an upload of outgoing, and nothing once let go")
    func opensItsFolderForAnUpload() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try EditFixtures.copy(in: try EditFixtures.store(parent))
        try Data("server {}\n".utf8).write(to: EditFixtures.file(of: copy))
        #expect(try copy.snapshot() == .taken(size: 10))

        let folder = try copy.snapshotFolder()

        #expect(folder.path == Array(EditFixtures.folder(of: copy).path.utf8))
        #expect(try folder.entry(named: EditCopy.snapshotName)?.size == 10)
        #expect(try folder.entry(named: EditCopy.snapshotName)?.kind == .file)
        copy.release()
        #expect(throws: POSIXError(.EBADF)) {
            try copy.snapshotFolder()
        }
        #expect(throws: POSIXError(.EBADF)) {
            try copy.fileStart(4)
        }
    }

    @Test("Touches nothing once let go, even through a number another folder now has")
    func touchesNothingOnceLetGo() throws {
        let parent = try EditFixtures.parent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let copy = try EditFixtures.copy(in: try EditFixtures.store(parent))
        let record = copy.record
        let other = parent.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)

        copy.release()
        let opened = (0..<4).map { _ in open(other.path, O_RDONLY | O_DIRECTORY) }
        defer { opened.forEach { close($0) } }

        #expect(throws: (any Error).self) {
            try copy.save(record)
        }
        #expect(throws: (any Error).self) {
            try copy.snapshot()
        }
        #expect(Fixtures.names(in: other).isEmpty)
    }
}
