// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// The `ssh` command that opens a terminal of the person on a server, in a folder of it.
///
/// It is made of what was asked for, not of what it resolved to: that `ssh` reads the configuration of the person, as
/// one typed by hand does. The name of the folder comes from the server and goes through two shells: it is written with
/// letters, digits, `/`, `.` and `_` only, and every other byte as its number, which `printf` undoes at the other end.
public struct TerminalCommand: Equatable, Sendable {
    /// The longest path of a folder taken, in bytes.
    public static let maxFolderBytes = 4_096

    /// The arguments for `ssh`.
    public let arguments: [String]

    /// The host asked for, which names the script.
    let host: String

    /// Creates the command for a request, in a folder of the server or in the one the server starts in.
    ///
    /// It is `nil` if `ssh` takes no such command (`hasDomainUser(_:)`), or if the folder is not an absolute path, has a
    /// NUL byte or is longer than `maxFolderBytes`.
    public init?(request: ConnectionRequest, folder: [UInt8]?) {
        guard !Self.hasDomainUser(request) else {
            return nil
        }
        // Either of the two options in the configuration would leave out the shell or the folder.
        var arguments = ["-t", "-o", "RemoteCommand=none", "-o", "SessionType=default"]
        if let user = request.target.user {
            arguments += ["-l", user]
        }
        if let port = request.target.port {
            arguments += ["-p", String(port)]
        }
        let jumps = Self.jumps(of: request)
        if !jumps.isEmpty {
            arguments += ["-J", jumps.map(\.text).joined(separator: ",")]
        }
        if let key = request.identityFile {
            // A literal path: ssh would read a `%` in it as the start of a token.
            let path = key.replacingOccurrences(of: "%", with: "%%")
            arguments += ["-o", "IdentitiesOnly=yes", "-o", "IdentityFile=" + SSHCommand.quoted(path)]
        }
        // Nothing after the double dash is read as an option, whatever the host looks like.
        arguments += ["--", request.target.host]
        if let folder {
            guard let order = Self.remoteOrder(folder) else {
                return nil
            }
            arguments.append(order)
        }
        self.arguments = arguments
        host = request.target.host
    }

    /// Tells whether the user of the server or of a jump has a `\`, which `ssh` refuses in its arguments.
    public static func hasDomainUser(_ request: ConnectionRequest) -> Bool {
        ([request.target] + jumps(of: request)).contains { target in
            target.user.map(SSHCommand.needsConfiguration(forUser:)) ?? false
        }
    }

    // The servers of the site on the way, in the order they are gone through.
    private static func jumps(of request: ConnectionRequest) -> [ConnectionTarget] {
        request.jump.map { [$0] } ?? []
    }

    /// The command as it is typed in a terminal.
    public var text: String {
        Self.line("ssh", arguments)
    }

    /// Returns the script a terminal app runs: it removes itself and becomes `ssh`, or the program given in its place.
    public func script(running program: String = SSHCommand.executableURL.path) -> String {
        "#!/bin/sh\nrm -f -- \"$0\"\nexec \(Self.line(program, arguments))\n"
    }

    // Returns what the server runs: a shell in the folder, or in the one it starts in if it cannot go there.
    private static func remoteOrder(_ folder: [UInt8]) -> String? {
        guard folder.first == UInt8(ascii: "/"), folder.count <= maxFolderBytes, !folder.contains(0) else {
            return nil
        }
        // `$(…)` takes away the newlines at the end: the slash keeps those of the name. In no encoding is it the second
        // half of a character, as a letter can be, so a shell never joins it to the last byte of the name.
        let ended = folder.last == UInt8(ascii: "/") ? folder : folder + [UInt8(ascii: "/")]
        return #"exec sh -c 'd=$(printf "\#(escaped(ended))"); cd -- "$d"; exec "${SHELL:-sh}" -l'"#
    }

    // Writes a letter, a digit, `/`, `.` and `_` as they are, and any other byte as `\` and three octal digits.
    private static func escaped(_ bytes: [UInt8]) -> String {
        bytes.map { byte in
            isLetterOrDigit(byte) || Array("/._".utf8).contains(byte)
                ? String(UnicodeScalar(byte))
                : "\\" + String(UInt16(byte) + 0o1000, radix: 8).dropFirst()
        }.joined()
    }

    private static func line(_ program: String, _ arguments: [String]) -> String {
        ([program] + arguments).map(word).joined(separator: " ")
    }

    // Writes a word of a shell: as it is if none of its characters means anything there, or between single quotes.
    private static func word(_ text: String) -> String {
        guard !text.isEmpty, text.utf8.allSatisfy({ isLetterOrDigit($0) || Array("@+=:,./_-".utf8).contains($0) }) else {
            return "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        return text
    }

    // By ASCII range on purpose: `Character.isLetter` also accepts the letters of every other alphabet.
    static func isLetterOrDigit(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
    }
}
