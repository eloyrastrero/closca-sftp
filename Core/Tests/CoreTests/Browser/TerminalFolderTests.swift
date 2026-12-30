// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

@Suite("Folder of a terminal", .timeLimit(.minutes(10)))
@MainActor
struct TerminalFolderTests {
    private static func path(_ text: String) throws -> FilePath {
        try #require(FilePath(absolute: Array(text.utf8)))
    }

    private static func connected(to entry: ServerEntry, _ fake: FakeSSH) async throws -> (model: ConnectionModel, pane: PaneModel, worker: Worker) {
        let worker = Worker(name: "terminal-test")
        let pane = PaneModel(worker: worker)
        let model = ConnectionModel(askpassURL: try builtProduct("sftp-askpass"), sshURL: fake.url, knownHosts: fake.knownHosts, pane: pane)
        _ = await model.connect(to: entry)
        return (model, pane, worker)
    }

    private static func isConnected(_ model: ConnectionModel) -> Bool {
        guard case .connected = model.state else {
            return false
        }
        return true
    }

    @Test("Is that of the only row chosen if it is a folder, and else the one shown")
    func folder() async throws {
        let source = MemorySource()
        source.addDirectory("/srv/www")
        source.addDirectory("/srv/logs")
        source.addFile("/srv/notes")
        source.addLink("/srv/link", to: "www")
        let worker = Worker(name: "terminal-test")
        defer { worker.shutDown() }
        let confined = Confined<any DirectorySource>(on: worker)
        try await worker.run { confined.value = source }
        let pane = PaneModel(worker: worker)
        #expect(pane.terminalFolder(for: []) == nil)
        await pane.attach(confined, at: try Self.path("/srv"))
        let names = (www: Fixtures.name("www"), logs: Fixtures.name("logs"), notes: Fixtures.name("notes"), link: Fixtures.name("link"))
        let shown = try Self.path("/srv")

        #expect(pane.terminalFolder(for: []) == shown)
        #expect(pane.terminalFolder(for: [names.www]) == (try Self.path("/srv/www")))
        #expect(pane.terminalFolder(for: [names.www, names.logs]) == shown)
        #expect(pane.terminalFolder(for: [names.notes]) == shown)
        #expect(pane.terminalFolder(for: [names.link]) == shown)
        #expect(pane.terminalFolder(for: [Fixtures.name("gone")]) == shown)
        #expect(pane.offersTerminal(for: []))
        #expect(pane.offersTerminal(for: [names.www]))
        #expect(!pane.offersTerminal(for: [names.www, names.logs]))
        #expect(!pane.offersTerminal(for: [names.notes]))
        #expect(!pane.offersTerminal(for: [names.link]))

        pane.detach(keepingItems: true)
        #expect(pane.terminalFolder(for: [names.www]) == nil)
    }

    @Test("Opens a terminal of this Mac only where there is a folder now, and through a link only for the folder shown", arguments: [
        ("folder", true, true), ("script.command", false, false), ("nothing", false, false),
        ("to folder", false, true), ("to script", false, false), ("to nothing", false, false),
    ])
    func looksAgain(name: String, row: Bool, shown: Bool) throws {
        let folder = try EditFixtures.parent("terminal-folder")
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = { (name: String) in folder.path + "/" + name }
        try FileManager.default.createDirectory(atPath: path("folder"), withIntermediateDirectories: false)
        try Data("#!/bin/sh\n".utf8).write(to: URL(fileURLWithPath: path("script.command")))
        for (link, end) in [("to folder", "folder"), ("to script", "script.command"), ("to nothing", "nothing")] {
            try FileManager.default.createSymbolicLink(atPath: path(link), withDestinationPath: path(end))
        }
        let place = try Self.path(path(name))

        #expect(LocalDirectory().canOpenTerminal(in: place, isShown: false) == row)
        #expect(LocalDirectory().canOpenTerminal(in: place, isShown: true) == shown)
    }

    @Test("Has a command for what was asked for while connected, and none once disconnected")
    func command() async throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let site = try SavedSite(name: "Site", target: try ConnectionTarget(parsing: "root@127.0.0.1:1"), identityFile: "/k/id")
        let parts = try await Self.connected(to: ServerEntry(site: site, section: .saved), fake)
        defer { parts.worker.shutDown() }
        try #require(Self.isConnected(parts.model))
        let folder = try Self.path("/srv/a\u{202E}\"b")

        let command = try #require(parts.model.terminalCommand(in: folder))
        #expect(command == TerminalCommand(
            request: ConnectionRequest(target: site.target, identityFile: "/k/id"), folder: folder.bytes
        ))
        #expect(!parts.model.hasDomainUser)

        parts.model.logTerminal(in: folder, with: "Terminal", command: command)
        let lines = parts.model.log.lines.suffix(2)
        #expect(lines.first?.text == "Opened a terminal in \(LogText.quoted(folder.displayText)) with Terminal")
        #expect(lines.last?.source == .command)
        #expect(lines.last?.text == command.text)

        await parts.model.disconnect()
        #expect(parts.model.terminalCommand(in: folder) == nil)
    }

    @Test("Has no command for a domain user, and tells so only while connected")
    func domainUser() async throws {
        let fake = try FakeSSH("serve")
        defer { fake.remove() }
        let entry = ServerEntry(typed: try TypedDestination(parsing: #"EMPRESA\ana@127.0.0.1:1"#), section: .typed)
        let parts = try await Self.connected(to: entry, fake)
        defer { parts.worker.shutDown() }
        try #require(Self.isConnected(parts.model))

        #expect(parts.model.hasDomainUser)
        #expect(parts.model.terminalCommand(in: .root) == nil)

        await parts.model.disconnect()
        #expect(!parts.model.hasDomainUser)
    }
}
