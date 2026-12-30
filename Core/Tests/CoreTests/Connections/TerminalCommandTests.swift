// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Suite("Command of a terminal", .onOwnThreads, .timeLimit(.minutes(10)))
struct TerminalCommandTests {
    private static let start = ["-t", "-o", "RemoteCommand=none", "-o", "SessionType=default"]

    // Names of folders a server can give, each meaning something to some shell or to `printf`.
    static let hostileNames = [
        "$(touch PWNED)", "`touch PWNED`", "'; touch PWNED; '", "\"; touch PWNED; \"", "&& touch PWNED | touch PWNED2 #",
        "two\nlines", "ends in newlines\n\n", "-rf", "%s%n%d%%", #"\101\n\c\\"#, "  spaces  ", "!!", "* ?[a]{b,c}", "~",
        "${HOME}x", "café 123", "\t\u{1B}[2J\u{7F}x",
    ]

    private static func request(_ target: String, key: String? = nil, jump: String? = nil) throws -> ConnectionRequest {
        ConnectionRequest(
            target: try ConnectionTarget(parsing: target), identityFile: key, jumps: try jump.map(JumpList.parse) ?? []
        )
    }

    private static func command(_ target: String = "web-01", folder: [UInt8]? = nil) throws -> TerminalCommand {
        try #require(TerminalCommand(request: try request(target), folder: folder))
    }

    private static func order(_ folder: [UInt8]) throws -> String {
        try #require(try command(folder: folder).arguments.last)
    }

    // The order with a `cd` that only writes where it would go.
    private static func writingOnly(_ order: String) throws -> String {
        try #require(order.contains(#"; cd -- "$d"; exec "${SHELL:-sh}" -l'"#))
        return order.replacingOccurrences(of: "cd --", with: "printf %s").replacingOccurrences(of: #"; exec "${SHELL:-sh}" -l"#, with: "")
    }

    // MARK: Arguments

    @Test("Asks ssh for what was asked for, and nothing it resolved to", arguments: [
        ("web-01", nil, nil, ["--", "web-01"]),
        ("ana@10.0.0.5:2222", nil, nil, ["-l", "ana", "-p", "2222", "--", "10.0.0.5"]),
        ("[fe80::1]:22", nil, nil, ["-p", "22", "--", "fe80::1"]),
        ("web-01", nil, "root@bastion:2200", ["-J", "root@bastion:2200", "--", "web-01"]),
        ("web-01", nil, "gate, ana@bastion:2200", ["-J", "gate,ana@bastion:2200", "--", "web-01"]),
        ("web-01", nil, "[::1]:2200", ["-J", "[::1]:2200", "--", "web-01"]),
        ("web-01", #"/k/my key 100% "a"\b"#, nil,
         ["-o", "IdentitiesOnly=yes", "-o", #"IdentityFile="/k/my key 100%% \"a\"\\b""#, "--", "web-01"]),
    ] as [(String, String?, String?, [String])])
    func arguments(target: String, key: String?, jump: String?, expected: [String]) throws {
        let command = try #require(TerminalCommand(request: try Self.request(target, key: key, jump: jump), folder: nil))

        #expect(command.arguments == Self.start + expected)
    }

    @Test("Has no command for a domain user, of the server or of the jump")
    func domainUser() throws {
        let server = try Self.request(#"EMPRESA\ana@web-01"#)
        let jump = try Self.request("web-01", jump: #"gate, EMPRESA\ana@bastion"#)

        #expect(TerminalCommand(request: server, folder: nil) == nil)
        #expect(TerminalCommand(request: jump, folder: nil) == nil)
        #expect(TerminalCommand.hasDomainUser(server))
        #expect(TerminalCommand.hasDomainUser(jump))
        #expect(try !TerminalCommand.hasDomainUser(Self.request("ana@web-01", jump: "root@bastion")))
    }

    @Test("Writes the folder with letters, digits, /, . and _ only, and any other byte as its number")
    func remoteOrder() throws {
        #expect(try Self.order(Array("/srv/café_1.d".utf8))
            == #"exec sh -c 'd=$(printf "/srv/caf\303\251_1.d/"); cd -- "$d"; exec "${SHELL:-sh}" -l'"#)
        #expect(try Self.order([0x2F, 0x01, 0x2D, 0xFF]).contains(#""/\001\055\377/""#))
        #expect(try Self.order([0x2F]).contains(#"printf "/""#))
        #expect(try Self.order(Array("/srv/".utf8)).contains(#"printf "/srv/""#))
    }

    @Test("Has no command for a folder that is too long, not absolute or cut by a NUL")
    func badFolders() throws {
        let longest = [0x2F] + [UInt8](repeating: 0x61, count: TerminalCommand.maxFolderBytes - 1)
        let request = try Self.request("web-01")

        #expect(TerminalCommand(request: request, folder: longest) != nil)
        #expect(TerminalCommand(request: request, folder: longest + [0x61]) == nil)
        #expect(TerminalCommand(request: request, folder: Array("srv".utf8)) == nil)
        #expect(TerminalCommand(request: request, folder: []) == nil)
        #expect(TerminalCommand(request: request, folder: [0x2F, 0x00, 0x61]) == nil)
    }

    @Test("Quotes for the clipboard only the words a shell would change")
    func text() throws {
        let command = try #require(TerminalCommand(request: try Self.request("ana@web-01", key: "/k/it's"), folder: Array("/srv".utf8)))

        #expect(command.text == #"ssh -t -o RemoteCommand=none -o SessionType=default -l ana -o IdentitiesOnly=yes "#
            + #"-o 'IdentityFile="/k/it'\''s"' -- web-01 "#
            + #"'exec sh -c '\''d=$(printf "/srv/"); cd -- "$d"; exec "${SHELL:-sh}" -l'\'''"#)
    }

    // MARK: The order, run by real shells

    @Test("Lands in the very folder and runs nothing else, whatever its name and the shell", arguments: LandingShell.shells)
    func hostileFolders(shell: String) throws {
        let place = try LandingShell()
        defer { place.remove() }
        for name in Self.hostileNames {
            let folder = try place.makeFolder(Array(name.utf8))

            let outcome = try place.run(try Self.order(folder), with: shell)

            #expect(place.landed() == folder, "\(shell) with \(name.debugDescription): \(String(decoding: outcome.errors, as: UTF8.self))")
            #expect(place.leftovers.isEmpty)
        }
    }

    @Test("Lands in the very folder whatever shell the sh of the server is", arguments: LandingShell.posixShells)
    func hostileFoldersWithOtherSh(sh: String) throws {
        let place = try LandingShell()
        defer { place.remove() }
        for name in Self.hostileNames {
            let folder = try place.makeFolder(Array(name.utf8))

            _ = try place.run(try Self.order(folder), with: "/bin/sh", sh: sh, language: "en_US.UTF-8")

            #expect(place.landed() == folder, "\(sh) with \(name.debugDescription)")
            #expect(place.leftovers.isEmpty)
        }
    }

    @Test("Goes through a folder for each byte of ASCII, followed by a digit", arguments: LandingShell.shells)
    func everyASCIIByte(shell: String) throws {
        let place = try LandingShell()
        defer { place.remove() }
        var folder: [UInt8]?
        for byte in UInt8(1)...127 where byte != 0x2F {
            folder = try place.makeFolder([0x61, byte, 0x37], in: folder)
        }
        let deepest = try #require(folder)

        _ = try place.run(try Self.order(deepest), with: shell)

        #expect(place.landed() == deepest)
    }

    // This Mac makes no folder with a name that is not UTF-8, as a server can: here `cd` only writes where it would go.
    @Test("Gives cd every byte from 1 to 255 as it is", arguments: LandingShell.shells, ["C", "en_US.UTF-8", "zh_CN.GBK"])
    func everyByte(shell: String, language: String) throws {
        let place = try LandingShell()
        defer { place.remove() }
        let folder = [0x2F] + Array(UInt8(1)...255) + Array(UInt8(1)...255).flatMap { [$0, 0x37] }
        let order = try Self.order(folder)
        let written = try Self.writingOnly(order)

        for sh in LandingShell.posixShells {
            #expect(try place.run(written, with: shell, sh: sh, language: language).output == folder + [0x2F], "sh is \(sh)")
        }
    }

    @Test("Gives cd the very folder where the last byte of its name could begin a character of two", arguments: LandingShell.posixShells,
          ["zh_CN.GBK", "zh_CN.GB18030", "zh_TW.Big5", "en_US.UTF-8"])
    func halfCharacterAtTheEnd(sh: String, language: String) throws {
        let place = try LandingShell()
        defer { place.remove() }
        for byte in [0x81, 0xA4, 0xC4, 0xFE] as [UInt8] {
            for name in [[byte], [0x61, byte], [0xC4, 0xE3, byte], [byte, 0x0A]] {
                let folder = Array("/srv/".utf8) + name

                let outcome = try place.run(try Self.writingOnly(try Self.order(folder)), with: "/bin/sh", sh: sh, language: language)

                #expect(outcome.output == folder + [0x2F], "\(name)")
            }
        }
    }

    @Test("Stays in the first folder, and says so, when it cannot go to the one asked for")
    func missingFolder() throws {
        let place = try LandingShell()
        defer { place.remove() }

        let outcome = try place.run(try Self.order(Array((place.root.path + "/missing").utf8)), with: "/bin/sh")

        #expect(place.landed() == Array((place.root.path + "/home").utf8))
        #expect(!outcome.errors.isEmpty)
    }

    // MARK: Against a real server

    @Test("Reaches the folder on a real server, over a configuration that asks for another command and no shell",
          .enabled(if: TemporarySSHD.isAvailable), arguments: ["  RemoteCommand /usr/bin/false\n", "  SessionType none\n"])
    func realServer(configuration: String) throws {
        let place = try LandingShell()
        defer { place.remove() }
        let server = try TemporarySSHD(environment: place.environment)
        defer { server.stop() }
        let config = try FileHandle(forWritingTo: URL(fileURLWithPath: server.configFile))
        try config.seekToEnd()
        try config.write(contentsOf: Data(configuration.utf8))
        try config.close()
        let scripts = TerminalScripts(parent: Array(place.root.path.utf8))
        let request = ConnectionRequest(target: try server.target, identityFile: server.identityFile)

        for name in ["srv", "$(touch PWNED) 'café'\n"] {
            let folder = try place.makeFolder(Array(name.utf8))
            let command = try #require(TerminalCommand(request: request, folder: folder))
            let script = try scripts.write(command, running: server.sshProgram.path)
            let run = try Launched(EditFixtures.url(script), [], environment: ["HOME": place.root.path + "/home", "PATH": "/usr/bin:/bin"])

            let outcome = run.finish(within: 30)

            #expect(place.landed() == folder, "\(String(decoding: outcome.errors, as: UTF8.self))")
            #expect(place.leftovers.isEmpty)
        }
    }
}
