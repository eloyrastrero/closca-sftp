// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

private func name(_ text: String) -> FileName {
    FileName(Array(text.utf8))!
}

private func makeFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("local-folder-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    return folder
}

// The permissions a file made with all of them gets here: what the umask of this process lets through.
private func umaskedPermissions() throws -> UInt32 {
    let folder = try makeFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let probe = folder.appendingPathComponent("probe").path
    let descriptor = open(probe, O_CREAT | O_EXCL | O_WRONLY, 0o777)
    defer { close(descriptor) }
    var info = stat()
    fstat(descriptor, &info)
    return UInt32(info.st_mode) & 0o777
}

@Suite("Local folder: a folder of this Mac opened to copy into or out of")
struct LocalFolderTests {
    @Test("Opens the chosen folder through a symbolic link")
    func opensThroughALink() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let real = folder.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: false)
        try Data("x".utf8).write(to: real.appendingPathComponent("inside"))
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("link").path, withDestinationPath: "real")

        let opened = try LocalFolder(opening: Array(folder.appendingPathComponent("link").path.utf8))

        #expect(try opened.entry(named: name("inside"))?.kind == .file)
        #expect(opened.path == Array(folder.appendingPathComponent("link").path.utf8))
    }

    @Test("Refuses to open a folder that is not there")
    func refusesAMissingFolder() throws {
        #expect(throws: CopyError.local(ENOENT)) {
            try LocalFolder(opening: Array("/nonexistent-\(UUID().uuidString)".utf8))
        }
    }

    @Test("Does not follow a symbolic link to a folder inside the chosen folder")
    func doesNotFollowALinkInside() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("real"), withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("link").path, withDestinationPath: "real")
        let opened = try LocalFolder(opening: Array(folder.path.utf8))

        for creating in [false, true] {
            do {
                _ = try opened.folder(named: name("link"), creating: creating)
                Issue.record("A link to a folder was opened as a folder")
            } catch let error as CopyError {
                #expect(error == .local(ELOOP) || error == .local(ENOTDIR))
            }
        }
    }

    @Test("Makes a folder with what the umask allows, and opens one that is already there")
    func makesAFolder() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let opened = try LocalFolder(opening: Array(folder.path.utf8))

        let made = try opened.folder(named: name("new"), creating: true)
        try Data("y".utf8).write(to: folder.appendingPathComponent("new/inside"))
        let again = try opened.folder(named: name("new"), creating: true)

        let permissions = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent("new").path)[.posixPermissions] as? Int
        #expect(permissions.map(UInt32.init) == (try umaskedPermissions()))
        #expect(try made.entry(named: name("inside"))?.kind == .file)
        #expect(try again.entry(named: name("inside"))?.kind == .file)
        #expect(made.path == Array(folder.appendingPathComponent("new").path.utf8))
    }

    @Test("Refuses to open a file as the chosen folder")
    func refusesAFileAsTheFolder() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("file")
        try Data("x".utf8).write(to: file)

        #expect(throws: CopyError.local(ENOTDIR)) {
            try LocalFolder(opening: Array(file.path.utf8))
        }
    }

    @Test("Says why it cannot look at a name of a folder it may not search, rather than saying nothing is there")
    func saysWhyItCannotLook() throws {
        let folder = try makeFolder()
        defer {
            chmod(folder.path, 0o700)
            try? FileManager.default.removeItem(at: folder)
        }
        try Data("x".utf8).write(to: folder.appendingPathComponent("file"))
        let opened = try LocalFolder(opening: Array(folder.path.utf8))
        chmod(folder.path, 0o600)

        #expect(throws: CopyError.local(EACCES)) {
            try opened.entry(named: name("file"))
        }
    }

    @Test("Refuses to open a folder that is not there unless it makes it")
    func refusesAMissingFolderInside() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let opened = try LocalFolder(opening: Array(folder.path.utf8))

        #expect(throws: CopyError.local(ENOENT)) {
            try opened.folder(named: name("missing"), creating: false)
        }
    }

    @Test("Tells a file, a folder, a link and a named pipe apart, with the identity stat gives")
    func tellsKindsApart() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("file")
        try Data("hello".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o640, .modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: file.path)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("folder"), withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("link").path, withDestinationPath: "file")
        #expect(mkfifo(folder.appendingPathComponent("pipe").path, 0o600) == 0)
        let opened = try LocalFolder(opening: Array(folder.path.utf8))

        let entry = try #require(try opened.entry(named: name("file")))
        var info = stat()
        stat(file.path, &info)
        #expect(entry.kind == .file)
        #expect(entry.size == 5)
        #expect(entry.permissions == 0o640)
        #expect(entry.modified == 1_600_000_000)
        #expect(entry.identity == LocalIdentity(device: UInt64(UInt32(bitPattern: info.st_dev)), inode: info.st_ino))
        #expect(try opened.entry(named: name("folder"))?.kind == .folder)
        #expect(try opened.entry(named: name("link"))?.kind == .link)
        #expect(try opened.entry(named: name("pipe"))?.kind == .other)
        #expect(try opened.entry(named: name("missing")) == nil)
    }
}

@Suite("What a folder of this Mac holds")
struct LocalFolderContentsTests {
    private static func open(_ url: URL) throws -> LocalFolder {
        try LocalFolder(opening: Array(url.path.utf8))
    }

    @Test("Hands over every name with what it is itself, each time from the start, without . and ..")
    func handsOverEntries() throws {
        let url = try Fixtures.folder("contents")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data([1, 2]).write(to: url.appendingPathComponent("file"))
        try FileManager.default.createDirectory(at: url.appendingPathComponent("folder"), withIntermediateDirectories: false)
        symlink("folder", url.appendingPathComponent("link").path)
        let folder = try Self.open(url)
        for _ in 0..<2 {
            var found: [String: LocalEntry.Kind] = [:]
            try folder.forEachEntry { name, entry in
                found[String(decoding: name.bytes, as: UTF8.self)] = entry.kind
                let again = try folder.entry(named: name)
                #expect(again == entry)
            }
            #expect(found == ["file": .file, "folder": .folder, "link": .link])
        }
    }

    @Test("Throws what whoever looks throws, and that the folder cannot be read")
    func throwsErrors() throws {
        let url = try Fixtures.folder("contents")
        defer {
            chmod(url.path, 0o700)
            try? FileManager.default.removeItem(at: url)
        }
        try Data().write(to: url.appendingPathComponent("file"))
        let folder = try Self.open(url)
        #expect(throws: CopyError.stopped) { try folder.forEachEntry { _, _ in throw CopyError.stopped } }
        guard getuid() != 0 else {
            return
        }
        chmod(url.path, 0)
        #expect(throws: CopyError.local(EACCES)) { try folder.forEachEntry { _, _ in } }
    }

    @Test("Sets the date of change of a file and leaves that of access, and sets that of a link itself")
    func setsTheDate() throws {
        let url = try Fixtures.folder("contents")
        defer { try? FileManager.default.removeItem(at: url) }
        let file = url.appendingPathComponent("file")
        let link = url.appendingPathComponent("link")
        try Data().write(to: file)
        symlink("file", link.path)
        var times = [timeval(tv_sec: 1_000, tv_usec: 0), timeval(tv_sec: 2_000, tv_usec: 0)]
        utimes(file.path, &times)
        let folder = try Self.open(url)

        try folder.setModified(3_000, of: Fixtures.name("file"))
        try folder.setModified(4_000, of: Fixtures.name("link"))

        var info = stat()
        stat(file.path, &info)
        #expect(info.st_atimespec.tv_sec == 1_000)
        #expect(info.st_mtimespec.tv_sec == 3_000)
        #expect(Fixtures.modified(link) == 4_000)
        #expect(throws: CopyError.local(ENOENT)) { try folder.setModified(1, of: Fixtures.name("nothing")) }
    }
}
