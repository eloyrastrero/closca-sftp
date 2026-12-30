// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// What the helper becomes to run a command of the person: the shell of the account, as `ssh` does, with an environment made from nothing.
///
/// The command is not trusted: it gets neither where the app listens nor where the helper is.
struct ProxyCommandLaunch {
    /// The most bytes read of a file of paths.
    static let maxPathsFile = 16 * 1024

    /// The most files of paths read of the folder.
    static let maxPathsFiles = 100

    /// The most bytes of the `PATH`.
    static let maxPath = 16 * 1024

    private static let pathsFile = "/etc/paths"
    private static let pathsFolder = "/etc/paths.d"
    // Where Homebrew puts its programs, which its installer may not have written in the folder.
    private static let usualFolders = ["/opt/homebrew/bin", "/usr/local/bin"]
    private static let locales = "/usr/share/locale"

    /// Returns the shell with the command, launched from the home of the account.
    ///
    /// - Parameters:
    ///   - command: The command, byte for byte as the person was shown it.
    ///   - base: The environment `ssh` is given, of which only the account and the agent of keys are taken.
    ///   - shell: The shell the system has for the account, or `nil` if it has none.
    static func launch(_ command: [UInt8], base: [String: String], shell: String? = accountShell()) -> JumpCommand {
        // As ssh: the shell becomes the command, when it is a single one, instead of waiting for it.
        let program = shell.flatMap { $0.hasPrefix("/") ? $0 : nil } ?? "/bin/sh"
        var environment = ["SHELL": program, "PATH": searchPath(file: pathsFile, folder: pathsFolder), "LANG": language()]
        for name in ["HOME", "USER", "LOGNAME", "SSH_AUTH_SOCK"] {
            environment[name] = base[name]
        }
        environment["TMPDIR"] = temporaryFolder()
        return JumpCommand(
            program: Array(program.utf8),
            arguments: [Array("-c".utf8), Array("exec ".utf8) + command],
            environment: environment.sorted { $0.key < $1.key }.map { Array("\($0.key)=\($0.value)".utf8) },
            directory: Array((base["HOME"] ?? "/").utf8)
        )
    }

    /// Returns the folders programs are looked up in: those of the file and of each file of the folder, by name, as a
    /// terminal has them, and the usual ones of Homebrew, each once.
    ///
    /// Only full paths are taken: a folder that depends on where a program runs would let that place choose the program.
    static func searchPath(file: String, folder: String) -> String {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).sorted().prefix(maxPathsFiles)
        var folders: [String] = []
        var length = 0
        for path in ([file] + names.map { folder + "/" + $0 }).flatMap(lines) + usualFolders {
            guard path.hasPrefix("/"), !path.contains(":"), !folders.contains(path), length + path.utf8.count < maxPath else {
                continue
            }
            folders.append(path)
            length += path.utf8.count + 1
        }
        return folders.joined(separator: ":")
    }

    // The lines of a file of paths that are text without control characters, or none if it cannot be read whole.
    private static func lines(of file: String) -> [String] {
        guard let bytes = try? RegularFile.read(file, upTo: maxPathsFile) else {
            return []
        }
        return bytes.split(separator: UInt8(ascii: "\n")).compactMap { line in
            line.contains { $0 < 0x20 || $0 == 0x7F } ? nil : String(bytes: line, encoding: .utf8)
        }
    }

    /// Returns the language programs write in: that of the person if the system has it with UTF-8, or English.
    static func language(of locale: Locale = .current) -> String {
        let name = "\(locale.language.languageCode?.identifier ?? "en")_\(locale.region?.identifier ?? "US").UTF-8"
        return !name.contains("/") && FileManager.default.fileExists(atPath: locales + "/" + name) ? name : "en_US.UTF-8"
    }

    /// Returns the shell the system has for the account this runs as, or `nil` if it has none.
    static func accountShell() -> String? {
        getpwuid(getuid()).map { String(cString: $0.pointee.pw_shell) }
    }

    // The temporary folder the system gives the account, whatever the environment says.
    private static func temporaryFolder() -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
        guard length > 0, length <= buffer.count else {
            return nil
        }
        return String(decoding: buffer[..<(length - 1)].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
