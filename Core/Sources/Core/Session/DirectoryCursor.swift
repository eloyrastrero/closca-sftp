// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// A directory open on the server, read a part at a time with `SFTPSession.readDirectory(_:priority:giveUp:)`.
public struct DirectoryCursor: Sendable {
    /// The handle the server gave the directory.
    public let handle: [UInt8]

    // Servers list the directory itself and its parent, `.` and `..`, which are not files of the
    // directory. Each is skipped once; a second one is refused like any other unsafe name, or a
    // server could repeat them forever.
    var skippable: Set<[UInt8]> = [[0x2E], [0x2E, 0x2E]]

    /// Creates a cursor for the handle an OPENDIR gave.
    public init(handle: [UInt8]) {
        self.handle = handle
    }

    /// Tells whether the server has listed the directory itself, `.`, which OpenSSH does only when it can look inside.
    public var hasListedItself: Bool {
        !skippable.contains([0x2E])
    }

    /// Returns the entries of a reply to READDIR without `.` and `..`, each of which is taken once in the whole directory.
    ///
    /// - Throws: `SFTPError.invalidFileName` if a name is not safe.
    public mutating func take(_ entries: [NameEntry]) throws -> [DirectoryEntry] {
        var batch: [DirectoryEntry] = []
        for entry in entries where skippable.remove(entry.filename) == nil {
            guard let name = FileName(entry.filename) else {
                // Only its beginning is kept: a name can be refused for being too long.
                throw SFTPError.invalidFileName(Array(entry.filename.prefix(FileName.maxLength)))
            }
            batch.append(DirectoryEntry(name: name, longname: entry.longname, attributes: entry.attributes))
        }
        return batch
    }
}
