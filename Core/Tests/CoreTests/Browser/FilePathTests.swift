// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Core
import Testing
@testable import Browser

struct FilePathTests {
    private static func path(_ text: String) throws -> FilePath {
        try #require(FilePath(absolute: Array(text.utf8)))
    }

    private static func name(_ text: String) throws -> FileName {
        try #require(FileName(Array(text.utf8)))
    }

    @Test("Takes an absolute path, without repeated or trailing slashes", arguments: [
        ("/", "/"),
        ("/a", "/a"),
        ("/a/b", "/a/b"),
        ("/a/", "/a"),
        ("/a//b/", "/a/b"),
        ("//", "/"),
        ("///a///", "/a"),
        ("/a/../b", "/a/../b"),
        ("/./a", "/./a"),
        ("/a b/ñ", "/a b/ñ"),
    ])
    func takesAbsolutePath(text: String, normalized: String) throws {
        #expect(try Self.path(text).bytes == Array(normalized.utf8))
    }

    @Test("Refuses a path that is empty, relative or has a NUL byte", arguments: [
        [],
        Array("a/b".utf8),
        Array("~/a".utf8),
        [0x2F, 0x61, 0x00],
        [0x2F, 0x00, 0x2F],
    ] as [[UInt8]])
    func refusesPath(bytes: [UInt8]) {
        #expect(FilePath(absolute: bytes) == nil)
    }

    @Test("Goes up one directory, and no further than the root", arguments: [
        ("/a/b", "/a"),
        ("/a", "/"),
        ("/", "/"),
        ("/a/../b", "/a/.."),
    ])
    func goesUp(text: String, parent: String) throws {
        #expect(try Self.path(text).parent == Self.path(parent))
    }

    @Test("Joins a name to a directory with one slash", arguments: [
        ("/", "a", "/a"),
        ("/a", "b", "/a/b"),
        ("/a/b", ".c", "/a/b/.c"),
    ])
    func joinsName(directory: String, name: String, joined: String) throws {
        #expect(try Self.path(directory).appending(Self.name(name)) == Self.path(joined))
    }

    @Test("Gives the name of the last component, and none for the root or a dot", arguments: [
        ("/a/b", "b" as String?),
        ("/a", "a"),
        ("/", nil),
        ("/a/..", nil),
    ])
    func givesLastComponent(text: String, last: String?) throws {
        let expected = try last.map { try Self.name($0) }
        #expect(try Self.path(text).lastComponent == expected)
    }

    @Test("Tells the root apart")
    func tellsRoot() throws {
        #expect(FilePath.root.isRoot)
        #expect(FilePath.root == (try Self.path("/")))
        #expect(!(try Self.path("/a")).isRoot)
    }

    @Test("Shows a path as text that is safe to show")
    func showsPath() throws {
        let path = try #require(FilePath(absolute: Array("/a/exe\u{202E}gpj.".utf8) + [0x1B]))

        #expect(path.displayText == "/a/exe\u{27E8}202E\u{27E9}gpj.\u{241B}")
    }

    // MARK: From a file URL

    // Makes an empty file with exactly these bytes in its name, in a new folder.
    private static func file(named name: String) throws -> (folder: URL, path: FilePath) {
        let folder = try Fixtures.folder("file-url")
        let path = try #require(FilePath(absolute: Array(folder.path.utf8))).appending(try Self.name(name))
        let descriptor = path.bytes.withUnsafeBufferPointer { bytes in
            open(String(decoding: bytes, as: UTF8.self), O_CREAT | O_EXCL | O_WRONLY, 0o600)
        }
        try #require(descriptor >= 0)
        close(descriptor)
        return (folder, path)
    }

    private static func url(of path: FilePath) -> URL {
        URL(fileURLWithFileSystemRepresentation: path.bytes.map { CChar(bitPattern: $0) } + [0], isDirectory: false, relativeTo: nil)
    }

    @Test("Keeps the bytes of a name dragged through a pasteboard", arguments: [
        "caf\u{E9}.txt",
        "cafe\u{301}.txt",
        "100%",
        "a%20b",
        "with a space",
        "a#b?c;d",
    ])
    func keepsBytesOfDraggedName(name: String) throws {
        let (folder, path) = try Self.file(named: name)
        defer { try? FileManager.default.removeItem(at: folder) }
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("file-url-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        #expect(pasteboard.writeObjects([Self.url(of: path) as NSURL]))

        let read = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]

        #expect(FilePath(fileURL: try #require(read?.first))?.lastComponent?.bytes == Array(name.utf8))
    }

    @Test("Takes bytes that are not UTF-8 from a file URL as they are")
    func takesBrokenUTF8() throws {
        #expect(FilePath(fileURL: try #require(URL(string: "file:///a/%FF%e9")))?.bytes == Array("/a/".utf8) + [0xFF, 0xE9])
    }

    @Test("Takes the URL of a folder without its last slash, and that of the root", arguments: [
        ("file:///a/b/", "/a/b"),
        ("file:///", "/"),
    ])
    func takesFolderURL(text: String, path: String) throws {
        #expect(FilePath(fileURL: try #require(URL(string: text))) == (try Self.path(path)))
    }

    @Test("Finds the file a reference URL stands for")
    func takesReferenceURL() throws {
        let (folder, path) = try Self.file(named: "caf\u{E9}.txt")
        defer { try? FileManager.default.removeItem(at: folder) }
        let reference = try #require((Self.url(of: path) as NSURL).fileReferenceURL() as NSURL?)
        let id = try #require(reference.absoluteString?.split(separator: "/").last)
        // Joined in two parts, since a URL made whole from the text is changed to its path by Foundation.
        let url = URL(filePath: "/.file", directoryHint: .isDirectory).appending(path: String(id))
        try #require(url.path(percentEncoded: true).hasPrefix("/.file/id="))

        let found = try #require(FilePath(fileURL: url))

        #expect(found.lastComponent == path.lastComponent)
        #expect(found.parent.lastComponent == path.parent.lastComponent)
    }

    @Test("Reads escapes byte by byte, and refuses a percent sign without two hexadecimal digits", arguments: [
        ("/a%C3%a9", Array("/a\u{E9}".utf8)),
        ("/%25zz", Array("/%zz".utf8)),
        ("/a%zz", nil),
        ("/a%4", nil),
        ("/a%", nil),
        ("/a%+1", nil),
    ] as [(String, [UInt8]?)])
    func readsEscapes(text: String, bytes: [UInt8]?) {
        #expect(FilePath.unescaped(text) == bytes)
    }

    @Test("Refuses a URL that is not of a file, one with a NUL byte and a reference to a file that is gone", arguments: [
        "https://example.com/a",
        "file:///a%00b",
        "file:///.file/id=1.999999999999",
    ])
    func refusesURL(text: String) throws {
        #expect(FilePath(fileURL: try #require(URL(string: text))) == nil)
    }
}
