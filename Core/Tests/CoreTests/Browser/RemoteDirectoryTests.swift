// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

@Suite("Remote directory", .timeLimit(.minutes(10)), .onOwnThreads)
struct RemoteDirectoryTests {
    private struct Stop: Error {}

    private static func bytes(_ text: String) -> [UInt8] {
        Array(text.utf8)
    }

    private static func path(_ text: String) throws -> FilePath {
        try #require(FilePath(absolute: bytes(text)))
    }

    private static func scripted(_ replies: [[UInt8]]) throws -> (RemoteDirectory, ScriptedTransport) {
        let transport = ScriptedTransport(replies: [versionReply] + replies)
        return (RemoteDirectory(session: try SFTPSession(transport: transport)), transport)
    }

    private static func realServer() throws -> (RemoteDirectory, SFTPSession) {
        let transport = try ProcessTransport(executableURL: URL(fileURLWithPath: "/usr/libexec/sftp-server"))
        endIfStuck(transport.process)
        let session = try SFTPSession(transport: transport)
        return (RemoteDirectory(session: session), session)
    }

    private static func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-directory-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    @Test("Starts in the directory REALPATH gives for a dot")
    func startsAtHome() throws {
        let (source, transport) = try Self.scripted([nameReply(id: 1, names: [Self.bytes("/home/eloy")])])

        #expect(try source.home() == Self.path("/home/eloy"))
        #expect(transport.sent.last == Request.realPath(id: 1, path: [0x2E]).encoded())
    }

    @Test("Sends REALPATH what was typed, trimmed, with the home for a tilde", arguments: [
        ("/etc", "/etc"),
        ("  /etc/ \n", "/etc/"),
        ("", "."),
        (" \t\n", "."),
        ("docs", "docs"),
        ("~", "."),
        ("~/", "."),
        ("~/x", "x"),
        ("~x", "~x"),
        ("/a/~/b", "/a/~/b"),
    ])
    func resolvesTypedPath(text: String, sent: String) throws {
        let (source, transport) = try Self.scripted([nameReply(id: 1, names: [Self.bytes("/r")])])

        #expect(try source.resolve(typed: text) == Self.path("/r"))
        #expect(transport.sent.last == Request.realPath(id: 1, path: Self.bytes(sent)).encoded())
    }

    @Test("Sends nothing for a typed path with a NUL byte")
    func refusesTypedNUL() throws {
        let (source, transport) = try Self.scripted([nameReply(id: 1, names: [Self.bytes("/r")])])

        #expect(throws: BrowseFailure.invalidPath) {
            try source.resolve(typed: "/a\u{0}b")
        }
        #expect(transport.sent.count == 1)
    }

    @Test("Hands over the rows in the order and the batches of the server")
    func listsInBatches() throws {
        let (source, transport) = try Self.scripted([
            handleReply(id: 1),
            nameReply(id: 2, names: [Self.bytes("b"), Self.bytes(".")]),
            nameReply(id: 3, names: [Self.bytes("a"), Self.bytes("c\u{202E}")]),
            statusReply(id: 4, code: 1),
            statusReply(id: 5, code: 0),
        ])
        var batches: [[String]] = []

        try source.list(Self.path("/d")) { batches.append($0.map(\.displayName)) }

        #expect(batches == [["b"], ["a", "c\u{27E8}202E\u{27E9}"]])
        #expect(transport.sent[1] == Request.openDirectory(id: 1, path: Self.bytes("/d")).encoded())
        #expect(transport.sent.last == Request.close(id: 5, handle: [0xAB, 0xCD]).encoded())
    }

    @Test("Stops listing when the rows are not wanted, and closes the directory on the server")
    func stopsListing() throws {
        let (source, transport) = try Self.scripted([
            handleReply(id: 1),
            nameReply(id: 2, names: [Self.bytes("a")]),
            statusReply(id: 3, code: 0),
        ])

        #expect(throws: Stop.self) {
            try source.list(Self.path("/d")) { _ in throw Stop() }
        }
        #expect(transport.sent.last == Request.close(id: 3, handle: [0xAB, 0xCD]).encoded())
        #expect(!transport.isClosed)
    }

    @Test("Tells where a link leads from the attributes the server gives", arguments: [
        (attributesReply(id: 1, permissions: 0o040755), FileItem.LinkTarget.directory),
        (attributesReply(id: 1, permissions: 0o100644), .notDirectory),
        (attributesReply(id: 1, permissions: 0o120777), .notDirectory),
        ([0x69, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00], .notDirectory),
        (statusReply(id: 1, code: 2, message: "No such file"), .broken),
        (statusReply(id: 1, code: 3, message: "Permission denied"), .broken),
    ])
    func tellsLinkTarget(reply: [UInt8], target: FileItem.LinkTarget) throws {
        let (source, transport) = try Self.scripted([reply])

        #expect(try source.linkTarget(of: Self.path("/l")) == target)
        #expect(transport.sent.last == Request.stat(id: 1, path: Self.bytes("/l")).encoded())
        #expect(!transport.isClosed)
    }

    @Test("Passes on a broken conversation when asked where a link leads")
    func passesOnBrokenLinkReply() throws {
        let (source, transport) = try Self.scripted([nameReply(id: 1, names: [Self.bytes("/x")])])

        #expect(throws: SFTPError.unexpectedResponse) {
            try source.linkTarget(of: Self.path("/l"))
        }
        #expect(transport.isClosed)
    }

    @Test("Lists a directory of the real sftp-server, and follows its links")
    func listsRealDirectory() throws {
        let directory = try Self.makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("hola\n".utf8).write(to: directory.appendingPathComponent("notes.txt"))
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("sub"), withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("to-sub").path, withDestinationPath: "sub")
        try FileManager.default.createSymbolicLink(atPath: directory.appendingPathComponent("nowhere").path, withDestinationPath: "missing")
        let (source, session) = try Self.realServer()
        defer { session.close() }
        let path = try Self.path(directory.path)

        var items: [FileItem] = []
        try source.list(path) { items += $0 }

        let kinds = Dictionary(uniqueKeysWithValues: items.map { ($0.displayName, $0.kind) })
        #expect(kinds == ["notes.txt": .file, "sub": .directory, "to-sub": .link, "nowhere": .link])
        #expect(items.first { $0.displayName == "notes.txt" }?.size == 5)
        #expect(try source.linkTarget(of: path.appending(#require(FileName(Self.bytes("to-sub"))))) == .directory)
        #expect(try source.linkTarget(of: path.appending(#require(FileName(Self.bytes("nowhere"))))) == .broken)
        #expect(try source.linkTarget(of: path.appending(#require(FileName(Self.bytes("notes.txt"))))) == .notDirectory)
    }

    // Reads a listing to its end, and tells how many names it gave and why there may be more.
    private static func readAll(_ path: FilePath, of source: RemoteDirectory) throws -> (names: Int, missing: OperationFailure?) {
        let cursor = try source.openListing(path)
        defer { source.closeListing(cursor) }
        var names = 0
        while let part = try source.readListing(cursor, upTo: 100) {
            names += part.count
        }
        return (names, try source.unlisted(cursor))
    }

    @Test("Tells a folder of OpenSSH that can be read and not entered from an empty one")
    func tellsHiddenFromEmpty() throws {
        guard getuid() != 0 else {
            return
        }
        let directory = try Self.makeDirectory()
        let closed = directory.appendingPathComponent("closed")
        defer {
            chmod(closed.path, 0o700)
            try? FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.createDirectory(at: closed, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("empty"), withIntermediateDirectories: false)
        try Data([1]).write(to: closed.appendingPathComponent("inside"))
        chmod(closed.path, 0o444)
        let (source, session) = try Self.realServer()
        defer { session.close() }

        #expect(try Self.readAll(Self.path(closed.path), of: source) == (0, .hidden))
        #expect(try Self.readAll(Self.path(directory.appendingPathComponent("empty").path), of: source) == (0, nil))
        #expect(try Self.readAll(Self.path(directory.path), of: source) == (2, nil))
    }

    @Test("Asks what a folder that gave no name is by its dot, once, and only then", arguments: [
        // What READDIR gives before the end, the answer to LSTAT if it is asked, and whether it hides names.
        ([], attributesReply(id: 0, permissions: 0o040755), false),
        ([], attributesReply(id: 0, permissions: 0o100644), true),
        ([], statusReply(id: 0, code: 3), true),
        ([], statusReply(id: 0, code: 2), true),
        ([["."]], nil, false),
        ([["a"]], nil, false),
        ([["a"], [".."]], nil, false),
        ([[".."]], attributesReply(id: 0, permissions: 0o040755), false),
        ([[".."]], statusReply(id: 0, code: 3), true),
    ] as [([[String]], [UInt8]?, Bool)])
    func asksByTheDot(parts: [[String]], answer: [UInt8]?, hides: Bool) throws {
        var replies = [handleReply(id: 0)] + parts.map { nameReply(id: 0, names: $0.map(Self.bytes)) } + [statusReply(id: 0, code: 1)]
        if let answer {
            replies.append(answer)
        }
        replies.append(statusReply(id: 0, code: 0))
        // Each answer takes the number of its request.
        for index in replies.indices {
            replies[index][4] = UInt8(index + 1)
        }
        let (source, transport) = try Self.scripted(replies)

        #expect(try Self.readAll(Self.path("/d"), of: source).missing == (hides ? .hidden : nil))
        let look = Request.linkStat(id: UInt32(parts.count + 3), path: Self.bytes("/d/.")).encoded()
        #expect(transport.sent.filter { $0 == look }.count == (answer == nil ? 0 : 1))
        // The greeting, and one request for each answer.
        #expect(transport.sent.count == 1 + replies.count)
    }

    @Test("Asks for the dot of the root as it is")
    func asksByTheDotOfTheRoot() throws {
        let (source, transport) = try Self.scripted([
            handleReply(id: 1), statusReply(id: 2, code: 1), attributesReply(id: 3, permissions: 0o040755), statusReply(id: 4, code: 0),
        ])

        #expect(try Self.readAll(Self.path("/"), of: source).missing == nil)
        #expect(transport.sent[3] == Request.linkStat(id: 3, path: Self.bytes("/.")).encoded())
    }

    @Test("Asks for a name as long as they can be only where its path might not fit, and takes any answer but a refusal for all is there", arguments: [
        // The bytes of the path of the folder, the answer to LSTAT if it is asked, and why names may be missing.
        (767, nil, nil),
        (768, statusReply(id: 0, code: 2), nil),
        (768, attributesReply(id: 0, permissions: 0o100644), nil),
        (768, statusReply(id: 0, code: 4), .longPath),
        (768, statusReply(id: 0, code: 3), .longPath),
        (3_000, statusReply(id: 0, code: 2), nil),
    ] as [(Int, [UInt8]?, OperationFailure?)])
    func asksWhereThePathIsLong(length: Int, answer: [UInt8]?, missing: OperationFailure?) throws {
        let folder = "/" + String(repeating: "d", count: length - 1)
        var replies = [handleReply(id: 0), nameReply(id: 0, names: [Self.bytes("."), Self.bytes("a")]), statusReply(id: 0, code: 1)]
        if let answer {
            replies.append(answer)
        }
        replies.append(statusReply(id: 0, code: 0))
        for index in replies.indices {
            replies[index][4] = UInt8(index + 1)
        }
        let (source, transport) = try Self.scripted(replies)

        #expect(try Self.readAll(Self.path(folder), of: source) == (1, missing))
        let look = Request.linkStat(id: 4, path: Self.bytes(folder + "/" + String(repeating: "x", count: 255))).encoded()
        #expect(transport.sent.filter { $0 == look }.count == (answer == nil ? 0 : 1))
        #expect(transport.sent.count == 1 + replies.count)
    }

    @Test("Tells that OpenSSH leaves out the names whose path does not fit")
    func tellsOfNamesThatDoNotFit() throws {
        let directory = try Fixtures.folder("long-path")
        defer { Fixtures.removeTree(directory) }
        var folder = try LocalFolder(opening: Self.bytes(directory.path))
        // The path of the folder and of `a` fit in the 1024 bytes a Mac takes, and that of the other file does not.
        while folder.path.count < 940 {
            folder = try folder.folder(named: Fixtures.name(String(repeating: "e", count: 40)), creating: true)
        }
        let long = Fixtures.name(String(repeating: "n", count: 200))
        for name in [Fixtures.name("a"), long] {
            close(LocalFolder.withName(name) { openat(folder.descriptor, $0, O_CREAT | O_WRONLY, 0o600) })
        }
        defer { _ = LocalFolder.withName(long) { unlinkat(folder.descriptor, $0, 0) } }
        let (source, session) = try Self.realServer()
        defer { session.close() }

        #expect(try Self.readAll(#require(FilePath(absolute: folder.path)), of: source) == (1, .longPath))
    }

    @Test("Resolves typed paths with the real sftp-server")
    func resolvesWithRealServer() throws {
        let (source, session) = try Self.realServer()
        defer { session.close() }
        let current = try #require(realpath(".", nil))
        defer { free(current) }
        let home = try Self.path(String(cString: current))

        #expect(try source.home() == home)
        #expect(try source.resolve(typed: "~") == home)
        #expect(try source.resolve(typed: " /tmp/ ") == Self.path("/private/tmp"))
    }
}
