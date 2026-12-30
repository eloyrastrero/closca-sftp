// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Foundation

/// The scripts of one use that a terminal app is given to run, in a private folder of the app.
///
/// Each removes itself in its first line; those that never got to run are removed by `sweep(now:)`.
public struct TerminalScripts: Sendable {
    /// The name of the folder of the scripts.
    public static let folderName = "Terminal.noindex"

    /// How long a script is left before a sweep removes it: a terminal app may still be starting to run it.
    public static let idleBeforeRemoval: TimeInterval = 60

    // The most entries of the folder a sweep looks at.
    static let mostEntries = 1_000

    // How many names a new script tries, should one be taken.
    static let tries = 4

    // The most characters of the host a name takes.
    static let maxHostLength = 40

    private static let suffix = Array(".command".utf8)

    private let parent: [UInt8]
    private let newID: @Sendable () -> String

    /// Creates the scripts kept in `parent/Terminal.noindex`, which is made when the first one is written.
    public init(parent: [UInt8]) {
        self.init(parent: parent) { String(format: "%08x", UInt32.random(in: .min ... .max)) }
    }

    init(parent: [UInt8], newID: @escaping @Sendable () -> String) {
        self.parent = parent
        self.newID = newID
    }

    /// The path of the folder of the scripts.
    public var folder: [UInt8] {
        EditStore.path(of: Self.folderName, in: parent)
    }

    /// Writes the script of a command to a new file in 700, and returns its path.
    ///
    /// - Parameter program: What to run in the place of `ssh`.
    /// - Throws: `EditStoreError` if the folder cannot be used, or `POSIXError` if the file cannot be written.
    public func write(_ command: TerminalCommand, running program: String = SSHCommand.executableURL.path) throws -> [UInt8] {
        // Made as `EditStore` makes it, and used only if it is a folder of this account in 700.
        let opened = try EditStore.openFolder(named: Self.folderName, in: parent, owner: geteuid())
        defer { close(opened) }
        for _ in 0..<Self.tries {
            let name = Array("\(Self.shownHost(command.host))-\(newID()).command".utf8)
            let file = EditCopy.withName(name) {
                openat(opened, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o700))
            }
            guard file >= 0 else {
                guard errno == EEXIST else {
                    throw EditCopy.failure(errno)
                }
                continue
            }
            let code = Self.fill(file, with: Array(command.script(running: program).utf8))
            close(file)
            guard code == 0 else {
                _ = EditCopy.withName(name) { unlinkat(opened, $0, 0) }
                throw EditCopy.failure(code)
            }
            return folder + [0x2F] + name
        }
        throw EditCopy.failure(EEXIST)
    }

    /// Removes the scripts that nobody ran in `idleBeforeRemoval`, and nothing else: no link, no folder and no other file.
    ///
    /// It reads the disk, so it is not for the main thread.
    public func sweep(now: Date) {
        var info = stat()
        // Nothing is made to be swept.
        guard EditCopy.withName(folder, { lstat($0, &info) }) == 0,
              let opened = try? EditStore.openFolder(named: Self.folderName, in: parent, owner: geteuid())
        else {
            return
        }
        defer { close(opened) }
        for name in (try? EditCopy.names(in: opened, upTo: Self.mostEntries)) ?? [] where name.suffix(Self.suffix.count) == Self.suffix[...] {
            guard EditCopy.withName(name, { fstatat(opened, $0, &info, AT_SYMLINK_NOFOLLOW) }) == 0,
                  info.st_mode & S_IFMT == S_IFREG,
                  now.timeIntervalSince1970 - TimeInterval(info.st_mtimespec.tv_sec) > Self.idleBeforeRemoval
            else {
                continue
            }
            _ = EditCopy.withName(name) { unlinkat(opened, $0, 0) }
        }
    }

    // The host as the name of a file has it, which the title of the window may show: letters, digits, dots and dashes.
    private static func shownHost(_ host: String) -> String {
        let kept = host.utf8.filter { TerminalCommand.isLetterOrDigit($0) || $0 == UInt8(ascii: ".") || $0 == UInt8(ascii: "-") }
        return kept.isEmpty ? "server" : String(decoding: kept.prefix(maxHostLength), as: UTF8.self)
    }

    // Writes the bytes to an open file; returns 0 or the `errno`.
    private static func fill(_ file: Int32, with bytes: [UInt8]) -> Int32 {
        var written = 0
        while written < bytes.count {
            let count = bytes.withUnsafeBytes { Darwin.write(file, $0.baseAddress! + written, $0.count - written) }
            if count < 0 {
                guard errno == EINTR else {
                    return errno
                }
                continue
            }
            written += count
        }
        return 0
    }
}
