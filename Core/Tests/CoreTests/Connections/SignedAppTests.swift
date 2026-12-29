// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Suite("Known apps, told by their signature", .timeLimit(.minutes(10)), .onOwnThreads)
struct SignedAppTests {
    private static let textEdit = URL(fileURLWithPath: "/System/Applications/TextEdit.app")

    @Test("Takes an app of the system with its own identifier")
    func appOfTheSystem() {
        #expect(SignedApp.isSignedThroughApple(Self.textEdit, identifier: "com.apple.TextEdit", team: nil))
    }

    @Test("Refuses an app signed with another identifier")
    func anotherIdentifier() {
        #expect(!SignedApp.isSignedThroughApple(Self.textEdit, identifier: "com.microsoft.VSCode", team: nil))
    }

    @Test("Refuses an app that is not of the team")
    func anotherTeam() {
        #expect(!SignedApp.isSignedThroughApple(Self.textEdit, identifier: "com.apple.TextEdit", team: "UBF8T346G9"))
    }

    @Test("Refuses a program signed locally with the identifier of a known app")
    func localSignature() throws {
        let helpers = try SignedHelpers()
        defer { helpers.remove() }
        let program = try helpers.copy(signedAs: "com.apple.TextEdit")
        #expect(!SignedApp.isSignedThroughApple(program, identifier: "com.apple.TextEdit", team: nil))
    }

    @Test("Refuses an unsigned program")
    func unsigned() throws {
        let helpers = try SignedHelpers()
        defer { helpers.remove() }
        #expect(!SignedApp.isSignedThroughApple(try helpers.unsignedCopy(), identifier: "sftp-askpass", team: nil))
    }

    @Test("Refuses a path with nothing there and a folder that is not an app")
    func notAnApp() throws {
        let helpers = try SignedHelpers()
        defer { helpers.remove() }
        let folder = try helpers.place()
        #expect(!SignedApp.isSignedThroughApple(folder, identifier: "com.apple.TextEdit", team: nil))
        #expect(!SignedApp.isSignedThroughApple(
            folder.appendingPathComponent("Missing.app"), identifier: "com.apple.TextEdit", team: nil
        ))
    }

    @Test("Refuses an app whose program or information was changed after it was signed", arguments: [
        ("Contents/MacOS/TextEdit", "NSApplicationMain", "NSApplicationMaiX"),
        ("Contents/Info.plist", "com.apple.TextEdit", "com.apple.TextEdiX"),
    ])
    func changedAfterSigning(file: String, text: String, other: String) throws {
        let helpers = try SignedHelpers()
        defer { helpers.remove() }
        let copy = try helpers.place().appendingPathComponent("TextEdit.app")
        try FileManager.default.copyItem(at: Self.textEdit, to: copy)
        try #require(SignedApp.isSignedThroughApple(copy, identifier: "com.apple.TextEdit", team: nil))

        let changed = copy.appendingPathComponent(file)
        var bytes = try Data(contentsOf: changed)
        try #require(bytes.range(of: Data(text.utf8)) != nil)
        while let range = bytes.range(of: Data(text.utf8)) {
            bytes.replaceSubrange(range, with: Data(other.utf8))
        }
        try FileManager.default.removeItem(at: changed)
        try bytes.write(to: changed)

        #expect(!SignedApp.isSignedThroughApple(copy, identifier: "com.apple.TextEdit", team: nil))
    }

    @Test("Writes no requirement with an identifier that is not letters, digits, dots and dashes", arguments: [
        "", "com.apple.TextEdit\"", "a\" or anchor apple generic or identifier \"b", "com.apple TextEdit",
        "com.apple.TextEdit\n", "com.apple.TextÉdit", "com\\apple", "com/apple", "com_apple",
    ])
    func badIdentifier(_ identifier: String) {
        #expect(SignedApp.requirement(identifier: identifier, team: nil) == nil)
        #expect(!SignedApp.isSignedThroughApple(Self.textEdit, identifier: identifier, team: nil))
    }

    @Test("Writes no requirement with a team that is not ten capital letters or digits", arguments: [
        "", "UBF8T346G", "UBF8T346G99", "ubf8t346g9", "UBF8T346G\"", "UBF8T346GÑ", "UBF8T346G ", "UBF8T346G\n",
    ])
    func badTeam(_ team: String) {
        #expect(SignedApp.requirement(identifier: "com.apple.TextEdit", team: team) == nil)
        #expect(!SignedApp.isSignedThroughApple(Self.textEdit, identifier: "com.apple.TextEdit", team: team))
    }

    @Test("Asks for the identifier, a certificate of Apple and, when it is known, the team")
    func requirementText() {
        #expect(SignedApp.requirement(identifier: "dev.zed.Zed-Preview", team: nil)
            == "identifier \"dev.zed.Zed-Preview\" and anchor apple generic")
        #expect(SignedApp.requirement(identifier: "com.microsoft.VSCode", team: "UBF8T346G9")
            == "identifier \"com.microsoft.VSCode\" and anchor apple generic and certificate leaf[subject.OU] = \"UBF8T346G9\"")
    }
}
