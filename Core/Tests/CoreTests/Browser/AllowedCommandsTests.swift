// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

@Suite("Commands allowed, as Settings shows them", .timeLimit(.minutes(10)))
@MainActor
struct AllowedCommandsTests {
    private static func bytes(_ text: String) -> [UInt8] {
        Array(text.utf8)
    }

    @Test("Shows nothing until it is read, then each command once, in order and by its codes, kept beside the sites")
    func showsCommands() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let commands = temporary.catalog.allowedCommands
        try commands.store.allow(Self.bytes("nc\t%h %p"))
        try commands.store.allow(Self.bytes("caf\u{E9}"))
        let file = temporary.storeFolder.appendingPathComponent("commands.json")
        let twice = #"{"version":1,"commands":["bmMJJWggJXA=","Y2Fmw6k=","bmMJJWggJXA="]}"#
        try Data(twice.utf8).write(to: file)
        #expect(commands.entries.isEmpty)

        await commands.refresh()

        #expect(commands.entries.map(\.text) == ["nc⟨0009⟩%h %p", "caf⟨00E9⟩"])
        #expect(commands.entries.map(\.id) == [Self.bytes("nc\t%h %p"), Self.bytes("caf\u{E9}")])
        #expect(commands.problem == nil)
    }

    @Test("Takes one away from the file, and says why when it cannot")
    func removesCommand() async throws {
        let temporary = try TemporaryCatalog()
        defer { temporary.remove() }
        let commands = temporary.catalog.allowedCommands
        try commands.store.allow(Self.bytes("a"))
        try commands.store.allow(Self.bytes("b"))
        await commands.refresh()

        await commands.remove(try #require(commands.entries.first))
        #expect(commands.entries.map(\.text) == ["b"])
        #expect(commands.store.load() == [Self.bytes("b")])
        #expect(commands.problem == nil)

        chmod(temporary.storeFolder.path, 0o500)
        await commands.remove(try #require(commands.entries.first))
        #expect(commands.problem == .cannotWrite(errno: EACCES))
        #expect(commands.entries.map(\.text) == ["b"])

        await commands.refresh()
        #expect(commands.problem == nil)
    }
}
