// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin

/// What tells one file of this Mac from another: its disk and its inode, which a rename keeps.
public struct LocalIdentity: Hashable, Sendable {
    public let device: UInt64
    public let inode: UInt64

    /// Creates an identity from a disk and an inode.
    public init(device: UInt64, inode: UInt64) {
        self.device = device
        self.inode = inode
    }

    init(_ info: stat) {
        self.init(device: UInt64(UInt32(bitPattern: info.st_dev)), inode: info.st_ino)
    }

    /// Reads the identity an open file has now, or returns `nil` if it cannot be read: on exFAT and FAT it changes when an
    /// empty file is written, renamed or cut to nothing, so one read before does not tell the file from another.
    init?(of descriptor: Int32) {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            return nil
        }
        self.init(info)
    }
}

/// What a name of a local folder is, without following a symbolic link.
public struct LocalEntry: Equatable, Sendable {
    /// The kinds a copy tells apart.
    public enum Kind: Sendable {
        case file, folder, link, other
    }

    public let kind: Kind
    /// The size in bytes.
    public let size: UInt64
    /// The modification date in seconds since 1970, or `nil` if it does not fit in the 32 bits of SFTP v3.
    public let modified: UInt32?
    /// The permission bits, without the type.
    public let permissions: UInt32
    public let identity: LocalIdentity

    init(_ info: stat) {
        switch info.st_mode & S_IFMT {
        case S_IFREG:
            kind = .file
        case S_IFDIR:
            kind = .folder
        case S_IFLNK:
            kind = .link
        default:
            kind = .other
        }
        size = UInt64(max(0, info.st_size))
        modified = UInt32(exactly: info.st_mtimespec.tv_sec)
        permissions = UInt32(info.st_mode) & 0o7777
        identity = LocalIdentity(info)
    }
}

/// What tells a file of this Mac from itself once something was written in it, even if it was given back the date it had:
/// the date its attributes changed goes with it, and that one is not given back.
public struct LocalVersion: Equatable, Sendable {
    private let identity: LocalIdentity
    private let size: Int64
    private let modified: [Int]
    private let changed: [Int]

    init(_ info: stat) {
        identity = LocalIdentity(info)
        size = info.st_size
        modified = [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec]
        changed = [info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec]
    }
}

/// A folder of this Mac, open, that a copy reads from or writes into.
///
/// Everything inside it is reached by its name with the calls relative to the open folder
/// (`openat`, `mkdirat`, `fstatat`), never by a path of text, and without following a link:
/// if the folder is moved meanwhile, the copy still works inside it, and a link someone puts
/// inside it cannot lead the copy anywhere else.
public final class LocalFolder: Sendable {
    /// The path the folder was opened with, only to show.
    public let path: [UInt8]

    /// The open folder.
    let descriptor: Int32

    /// Opens the folder a person chose, following symbolic links on the way: it is the one they chose.
    ///
    /// - Throws: `CopyError.local` with the `errno` of `open`.
    public init(opening path: [UInt8]) throws {
        let descriptor = (path + [0]).withUnsafeBufferPointer { buffer in
            buffer.withMemoryRebound(to: CChar.self) { open($0.baseAddress!, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        }
        guard descriptor >= 0 else {
            throw CopyError.local(errno)
        }
        self.path = path
        self.descriptor = descriptor
    }

    /// Takes a folder already open, which it closes when it ends.
    init(descriptor: Int32, path: [UInt8]) {
        self.descriptor = descriptor
        self.path = path
    }

    deinit {
        close(descriptor)
    }

    /// What tells the folder from any other now, or `nil` if it cannot be read.
    public var identity: LocalIdentity? {
        LocalIdentity(of: descriptor)
    }

    /// Opens a folder inside this one, making it first if asked; a symbolic link is never followed.
    ///
    /// A folder that is already there is opened as it is: a copy into it merges with it.
    /// A new folder gets what the umask allows.
    ///
    /// - Throws: `CopyError.local` with the `errno` of `mkdirat` or `openat`.
    public func folder(named name: FileName, creating: Bool) throws -> LocalFolder {
        if creating {
            guard Self.withName(name, { mkdirat(descriptor, $0, 0o777) }) == 0 || errno == EEXIST else {
                throw CopyError.local(errno)
            }
        }
        let opened = Self.withName(name) { openat(descriptor, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard opened >= 0 else {
            throw CopyError.local(errno)
        }
        return LocalFolder(descriptor: opened, path: path + [0x2F] + name.bytes)
    }

    /// Marks the folder with the quarantine of macOS, as a file that is downloaded; one that cannot be marked stays as it is.
    public func quarantine() {
        _ = FileDownload.quarantine(descriptor)
    }

    /// Returns what a name of this folder is, without following a symbolic link, or `nil` if there is nothing with that name.
    ///
    /// - Throws: `CopyError.local` with the `errno` of `fstatat`, unless it is `ENOENT`.
    public func entry(named name: FileName) throws -> LocalEntry? {
        try look(at: name).map(LocalEntry.init)
    }

    /// Returns which version of itself a name of this folder is, without following a symbolic link, or `nil` if there is nothing with that name.
    ///
    /// - Throws: `CopyError.local` with the `errno` of `fstatat`, unless it is `ENOENT`.
    public func version(named name: FileName) throws -> LocalVersion? {
        try look(at: name).map(LocalVersion.init)
    }

    private func look(at name: FileName) throws -> stat? {
        var info = stat()
        guard Self.withName(name, { fstatat(descriptor, $0, &info, AT_SYMLINK_NOFOLLOW) }) == 0 else {
            guard errno == ENOENT else {
                throw CopyError.local(errno)
            }
            return nil
        }
        return info
    }

    /// Hands over every name of this folder but `.` and `..`, with what it is itself, until the end or until `body` throws.
    ///
    /// - Throws: The error of `body`, or `CopyError.local` if the folder cannot be read whole, a name that is not a safe
    ///   file name included.
    public func forEachEntry(_ body: (FileName, LocalEntry) throws -> Void) throws {
        // Another opening of the same folder: the place a reading has gone to is kept with it.
        let opened = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard opened >= 0 else {
            throw CopyError.local(errno)
        }
        guard let directory = fdopendir(opened) else {
            let code = errno
            close(opened)
            throw CopyError.local(code)
        }
        defer { closedir(directory) }
        while true {
            // readdir gives nil both at the end and on a failure, and only errno tells them apart.
            errno = 0
            guard let found = readdir(directory) else {
                guard errno == 0 else {
                    throw CopyError.local(errno)
                }
                return
            }
            let bytes = withUnsafeBytes(of: found.pointee.d_name) { Array($0.prefix(Int(found.pointee.d_namlen))) }
            guard bytes != [0x2E], bytes != [0x2E, 0x2E] else {
                continue
            }
            guard let name = FileName(bytes) else {
                throw CopyError.local(EILSEQ)
            }
            guard let entry = try entry(named: name) else {
                throw CopyError.local(ENOENT)
            }
            try body(name, entry)
        }
    }

    /// Sets the date of change of a name of this folder itself, never of what a link leads to, and leaves its date of access.
    ///
    /// - Throws: `CopyError.local` with the `errno` of `utimensat`.
    public func setModified(_ seconds: UInt32, of name: FileName) throws {
        let times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)), timespec(tv_sec: Int(seconds), tv_nsec: 0)]
        guard Self.withName(name, { utimensat(descriptor, $0, times, AT_SYMLINK_NOFOLLOW) }) == 0 else {
            throw CopyError.local(errno)
        }
    }

    /// Calls a function with a name as a C string.
    static func withName<Result>(_ name: FileName, _ body: (UnsafePointer<CChar>) -> Result) -> Result {
        (name.bytes + [0]).withUnsafeBufferPointer { buffer in
            buffer.withMemoryRebound(to: CChar.self) { body($0.baseAddress!) }
        }
    }
}
