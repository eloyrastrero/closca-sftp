// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Suite("Launch of a ProxyCommand")
struct ProxyCommandLaunchTests {
    private static func names(_ command: JumpCommand) -> [String: String] {
        Dictionary(uniqueKeysWithValues: command.environment.map { variable in
            let parts = String(decoding: variable, as: UTF8.self).split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            return (String(parts[0]), String(parts[1]))
        })
    }

    private func withFolder<Result>(_ body: (URL) throws -> Result) throws -> Result {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("paths-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("d"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        return try body(folder)
    }

    @Test("Has the shell of the account run the command after an exec, byte for byte, from the home of the account")
    func launchesShell() {
        let command: [UInt8] = [0x6E, 0x63, 0x20, 0xFF, 0x09, 0x27]

        let launch = ProxyCommandLaunch.launch(command, base: ["HOME": "/Users/x"], shell: "/bin/zsh")

        #expect(launch.program == Array("/bin/zsh".utf8))
        #expect(launch.arguments == [Array("-c".utf8), Array("exec ".utf8) + command])
        #expect(launch.directory == Array("/Users/x".utf8))
    }

    @Test("Uses the plain shell for an account with none or one that is not a full path", arguments: [nil, "", "zsh"])
    func fallsBackToPlainShell(shell: String?) {
        let launch = ProxyCommandLaunch.launch([0x61], base: [:], shell: shell)

        #expect(launch.program == Array("/bin/sh".utf8))
        #expect(Self.names(launch)["SHELL"] == "/bin/sh")
        #expect(launch.directory == Array("/".utf8))
    }

    @Test("Uses the shell the system has for the account")
    func knowsAccountShell() {
        #expect(ProxyCommandLaunch.accountShell() == String(cString: getpwuid(getuid()).pointee.pw_shell))
    }

    @Test("Gives the command the account, its folders and the agent of keys, and nothing that tells where the app listens or its helper is")
    func givesClosedEnvironment() {
        let base = SSHEnvironment.launching(
            base: SSHEnvironment.base(agentSocket: "/tmp/agent").merging(["EXTRA": "x", "DISPLAY": ":0"]) { _, new in new },
            askpassURL: URL(fileURLWithPath: "/tmp/helper"), socketPath: "/tmp/s", throughJump: true
        )

        let environment = Self.names(ProxyCommandLaunch.launch([0x61], base: base, shell: "/bin/zsh"))

        #expect(Set(environment.keys) == ["HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "PATH", "SSH_AUTH_SOCK"])
        #expect(environment["HOME"] == base["HOME"])
        #expect(environment["USER"] == base["USER"])
        #expect(environment["SHELL"] == "/bin/zsh")
        #expect(environment["SSH_AUTH_SOCK"] == "/tmp/agent")
        #expect(environment["TMPDIR"]?.hasPrefix("/var/folders/") == true)
        #expect(environment["LANG"]?.hasSuffix(".UTF-8") == true)
        #expect(environment["PATH"]?.split(separator: ":").suffix(1) == ["/usr/local/bin"] || environment["PATH"]?.contains("/usr/local/bin") == true)
        #expect(environment["PATH"]?.contains("/opt/homebrew/bin") == true)
        #expect(environment["PATH"]?.contains("/usr/bin") == true)
    }

    @Test("Looks programs up in the folders of the file, those of each file of the folder by name and the usual ones, each once and only if it is a full path")
    func makesSearchPath() throws {
        try withFolder { folder in
            let file = folder.appendingPathComponent("paths")
            try Data("/usr/bin\n/bin\n\n~/tools\nrelative\n.\n/with:colon\n/with\ttab\n/bin\n/Users/é\n".utf8).write(to: file)
            try Data("/second\n/usr/bin\n".utf8).write(to: folder.appendingPathComponent("d/20-b"))
            try (Data("/first\n/bad".utf8) + Data([0xFF])).write(to: folder.appendingPathComponent("d/10-a"))
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("d/30-c"), withIntermediateDirectories: false)
            try Data(repeating: 0x2F, count: ProxyCommandLaunch.maxPathsFile + 1).write(to: folder.appendingPathComponent("d/40-d"))

            let path = ProxyCommandLaunch.searchPath(file: file.path, folder: folder.appendingPathComponent("d").path)

            #expect(path == "/usr/bin:/bin:/Users/é:/first:/second:/opt/homebrew/bin:/usr/local/bin")
        }
    }

    @Test("Keeps the folders to look in within their longest, and reads so many files and no more")
    func boundsSearchPath() throws {
        try withFolder { folder in
            for index in 0..<(ProxyCommandLaunch.maxPathsFiles + 5) {
                try Data("/n\(index)\n".utf8).write(to: folder.appendingPathComponent(String(format: "d/%03d", index)))
            }
            let file = folder.appendingPathComponent("paths")
            let many = ProxyCommandLaunch.searchPath(file: file.path, folder: folder.appendingPathComponent("d").path)
            #expect(many.split(separator: ":").count == ProxyCommandLaunch.maxPathsFiles + 2)

            try Data((0..<900).map { "/\($0)/aaaaaaaaaa\n" }.joined().utf8).write(to: file)
            for index in 0..<5 {
                try Data((0..<900).map { "/\(index)/\($0)/aaaaaaaa\n" }.joined().utf8).write(to: folder.appendingPathComponent(String(format: "d/%03d", index)))
            }
            let long = ProxyCommandLaunch.searchPath(file: file.path, folder: folder.appendingPathComponent("d").path)
            #expect(long.utf8.count <= ProxyCommandLaunch.maxPath)
            #expect(long.hasPrefix("/0/aaaaaaaaaa:"))
        }
    }

    @Test("Has programs write in the language of the person if the system has it, or in English", arguments: [
        ("es_ES", "es_ES.UTF-8"), ("ca_ES", "ca_ES.UTF-8"), ("en_US", "en_US.UTF-8"), ("en_ES", "en_US.UTF-8"), ("xx_YY", "en_US.UTF-8"),
    ])
    func choosesLanguage(locale: String, expected: String) {
        #expect(ProxyCommandLaunch.language(of: Locale(identifier: locale)) == expected)
    }
}
