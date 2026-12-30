// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

/// A folder with what running the order of a terminal needs: a home with nothing in it, and a program in the place of
/// the shell of the person that writes down the folder it was started in. No shell reads the files of the person.
struct LandingShell {
    /// The shells of this Mac.
    static let shells = ["sh", "bash", "zsh", "dash", "ksh", "csh", "tcsh"].map { "/bin/" + $0 }.filter(exists)

    /// Those that can be the `sh` of a server.
    static let posixShells = shells.filter { !$0.hasSuffix("csh") }

    /// Where the test makes its folders, by its real path.
    let root: URL

    /// The program in the place of the shell of the person.
    let shell: URL

    private let home: URL
    private let record: URL

    init() throws {
        root = try EditFixtures.parent("landing")
        home = root.appendingPathComponent("home")
        shell = root.appendingPathComponent("shell")
        record = root.appendingPathComponent("landed")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        let script = "#!/bin/sh\n{ printf '%s ' \"$*\"; /bin/pwd -P; } > \(FakeSSH.quoted(record.path))\n"
        try Data(script.utf8).write(to: shell)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shell.path)
    }

    /// What a server has to put in the environment for its shell to be this one.
    var environment: [String: String] {
        ["HOME": home.path, "ZDOTDIR": home.path, "SHELL": shell.path]
    }

    /// Removes everything.
    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    /// Makes a folder inside another, with a name of any bytes this Mac takes, and returns its path.
    func makeFolder(_ name: [UInt8], in parent: [UInt8]? = nil) throws -> [UInt8] {
        let path = (parent ?? Array(root.path.utf8)) + [0x2F] + name
        try #require(EditCopy.withName(path) { mkdir($0, 0o700) } == 0, "errno \(errno) for \(name)")
        return path
    }

    /// Runs an order as `sshd` does, with a shell and its `-c`, and `sh` being another.
    func run(_ order: String, with outer: String, sh inner: String = "/bin/sh", language: String = "C") throws -> LaunchOutcome {
        let bin = root.appendingPathComponent("bin-" + inner.replacingOccurrences(of: "/", with: "_"))
        if !exists(bin.path) {
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: false)
            try FileManager.default.createSymbolicLink(atPath: bin.path + "/sh", withDestinationPath: inner)
        }
        let environment = environment.merging(["PATH": bin.path + ":/usr/bin:/bin", "LC_ALL": language]) { $1 }
        return try Launched(
            URL(fileURLWithPath: "/bin/sh"), ["-c", #"cd "$HOME" && exec "$0" -c "$1""#, outer, order], environment: environment
        ).finish()
    }

    /// Takes the folder the shell was started in since the last time, or `nil` if it was not, or not as a login shell.
    func landed() -> [UInt8]? {
        defer { try? FileManager.default.removeItem(at: record) }
        guard let bytes = EditFixtures.bytes(record), bytes.starts(with: Array("-l ".utf8)), bytes.last == 0x0A else {
            return nil
        }
        return Array(bytes.dropFirst(3).dropLast())
    }

    /// The files an order left behind where it ran.
    var leftovers: [String] {
        Fixtures.names(in: home)
    }
}
