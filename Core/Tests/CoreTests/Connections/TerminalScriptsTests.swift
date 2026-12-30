// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os
import Testing
@testable import Core

@Suite("Scripts of a terminal", .onOwnThreads, .timeLimit(.minutes(10)))
struct TerminalScriptsTests {
    private static func command(_ host: String = "web-01", key: String? = nil) throws -> TerminalCommand {
        let target = try ConnectionTarget(user: nil, host: host, port: nil)
        return try #require(TerminalCommand(request: ConnectionRequest(target: target, identityFile: key), folder: Array("/srv/it's".utf8)))
    }

    private static func scripts(_ parent: URL, ids: [String]? = nil) -> TerminalScripts {
        guard let ids else {
            return TerminalScripts(parent: Array(parent.path.utf8))
        }
        let left = OSAllocatedUnfairLock(initialState: ids)
        return TerminalScripts(parent: Array(parent.path.utf8)) { left.withLock { $0.count > 1 ? $0.removeFirst() : $0[0] } }
    }

    private static func folder(_ parent: URL) -> URL {
        parent.appendingPathComponent(TerminalScripts.folderName)
    }

    // Makes the folder of the scripts, as a script written before left it.
    private static func madeFolder(_ parent: URL) throws -> URL {
        let folder = folder(parent)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return folder
    }

    @Test("Writes a script only this account can read, in a folder only it can open, named after the host")
    func writes() throws {
        let parent = try EditFixtures.parent("terminal")
        defer { try? FileManager.default.removeItem(at: parent) }
        let command = try Self.command()

        let script = EditFixtures.url(try TerminalScripts(parent: Array(parent.path.utf8)).write(command))

        #expect(script.deletingLastPathComponent().path == Self.folder(parent).path)
        #expect(script.lastPathComponent.wholeMatch(of: /web-01-[0-9a-f]{8}\.command/) != nil)
        #expect(Fixtures.permissions(script) == 0o700)
        #expect(Fixtures.permissions(Self.folder(parent)) == 0o700)
        #expect(EditFixtures.bytes(script) == Array(command.script().utf8))
        #expect(command.script().hasPrefix("#!/bin/sh\nrm -f -- \"$0\"\nexec /usr/bin/ssh -t -o "))
    }

    @Test("Keeps only letters, digits, dots and dashes of the host in the name, up to 40", arguments: [
        ("fe80::1%en0", "fe801en0"), ("under_score", "underscore"), ("___", "server"),
        (String(repeating: "a", count: 60), String(repeating: "a", count: 40)),
    ])
    func names(host: String, shown: String) throws {
        let parent = try EditFixtures.parent("terminal")
        defer { try? FileManager.default.removeItem(at: parent) }

        let script = try Self.scripts(parent, ids: ["01234567"]).write(try Self.command(host))

        #expect(EditFixtures.url(script).lastPathComponent == shown + "-01234567.command")
    }

    @Test("Runs ssh with the very arguments, once the script is gone")
    func runs() throws {
        let parent = try EditFixtures.parent("it's a \"terminal\"")
        defer { try? FileManager.default.removeItem(at: parent) }
        let ssh = parent.appendingPathComponent("fake ssh")
        let record = parent.appendingPathComponent("record")
        try Data("#!/bin/sh\n{ ls \"$SCRIPTS\"; printf '%s\\0' \"$@\"; } > \"$RECORD\"\n".utf8).write(to: ssh)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ssh.path)
        let command = try Self.command(key: "/k/$(id) `id` it's \"100%\" \\")

        let script = try Self.scripts(parent).write(command, running: ssh.path)
        let outcome = try Launched(
            EditFixtures.url(script), [], environment: ["RECORD": record.path, "SCRIPTS": Self.folder(parent).path]
        ).finish()

        #expect(outcome.status == 0)
        #expect(EditFixtures.bytes(record) == command.arguments.flatMap { Array($0.utf8) + [0] })
    }

    @Test("Refuses a folder that is a link, a file or open to others, and writes nothing through it")
    func refusesFolder() throws {
        let parent = try EditFixtures.parent("terminal")
        defer { try? FileManager.default.removeItem(at: parent) }
        let folder = Self.folder(parent)
        let real = parent.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: real)
        let scripts = Self.scripts(parent)
        let command = try Self.command()

        #expect(throws: EditStoreError.isLink) { try scripts.write(command) }
        #expect(Fixtures.names(in: real).isEmpty)
        try FileManager.default.removeItem(at: folder)
        try Data().write(to: folder)
        #expect(throws: EditStoreError.notFolder) { try scripts.write(command) }
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        #expect(throws: EditStoreError.notPrivate) { try scripts.write(command) }
        #expect(Fixtures.names(in: folder).isEmpty)
    }

    @Test("Never writes over what has the name of a new script, nor through a link, and takes another name")
    func takenNames() throws {
        let parent = try EditFixtures.parent("terminal")
        defer { try? FileManager.default.removeItem(at: parent) }
        let folder = try Self.madeFolder(parent)
        let mine = parent.appendingPathComponent("mine")
        try Data("mine".utf8).write(to: mine)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("web-01-aaaaaaaa.command"), withDestinationURL: mine)
        try Data("other".utf8).write(to: folder.appendingPathComponent("web-01-bbbbbbbb.command"))
        let command = try Self.command()

        #expect(throws: POSIXError(.EEXIST)) { try Self.scripts(parent, ids: ["aaaaaaaa"]).write(command) }
        #expect(throws: POSIXError(.EEXIST)) { try Self.scripts(parent, ids: ["bbbbbbbb"]).write(command) }
        let script = try Self.scripts(parent, ids: ["aaaaaaaa", "bbbbbbbb", "cccccccc"]).write(command)

        #expect(EditFixtures.url(script).lastPathComponent == "web-01-cccccccc.command")
        #expect(EditFixtures.bytes(mine) == Array("mine".utf8))
        #expect(EditFixtures.bytes(folder.appendingPathComponent("web-01-bbbbbbbb.command")) == Array("other".utf8))
    }

    @Test("Sweeps the scripts left for more than a minute, and nothing else")
    func sweeps() throws {
        let parent = try EditFixtures.parent("terminal")
        defer { try? FileManager.default.removeItem(at: parent) }
        let folder = try Self.madeFolder(parent)
        let outside = parent.appendingPathComponent("outside.command")
        for url in [outside] + ["old.command", "limit.command", "old.txt", "command"].map(folder.appendingPathComponent) {
            try Data().write(to: url)
        }
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("folder.command"), withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("link.command"), withDestinationURL: outside)
        let start = 1_800_000_000
        for name in Fixtures.names(in: folder) {
            var times = [timeval(tv_sec: start - (name == "limit.command" ? 0 : 1), tv_usec: 0)]
            times.append(times[0])
            try #require(lutimes(folder.appendingPathComponent(name).path, times) == 0)
        }

        Self.scripts(parent).sweep(now: Date(timeIntervalSince1970: TimeInterval(start + 60)))

        #expect(Set(Fixtures.names(in: folder)) == ["limit.command", "old.txt", "command", "folder.command", "link.command"])
        #expect(exists(outside.path))
    }

    @Test("Sweeps nothing through a folder that is a link, and makes no folder to sweep")
    func sweepsNoLink() throws {
        let parent = try EditFixtures.parent("terminal")
        defer { try? FileManager.default.removeItem(at: parent) }
        let scripts = Self.scripts(parent)

        scripts.sweep(now: .distantFuture)
        #expect(Fixtures.names(in: parent).isEmpty)

        let real = parent.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try Data().write(to: real.appendingPathComponent("old.command"))
        try FileManager.default.createSymbolicLink(at: Self.folder(parent), withDestinationURL: real)
        scripts.sweep(now: .distantFuture)
        #expect(Fixtures.names(in: real) == ["old.command"])
    }
}
