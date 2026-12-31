// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation

/// Where two folders were compared, which is the only place a plan made from them is good for.
///
/// The folder of the server is kept as the window showed it and as REALPATH resolved it when the comparison began.
/// Everything is asked through the second one: a link on the way that leads to another folder since then, as `current` does
/// at each release, changes nothing under a comparison, and before a plan is carried out it stops it. A server may leave
/// such a link in what it answers: each folder of the path is looked at, and with a link among them no plan is carried out.
public struct SyncPlace: Equatable, Sendable {
    /// One of the two folders is no longer the one that was compared.
    struct Moved: Error {}

    let server: TransferQueue.Server
    /// The key of the server the folders were compared on.
    let hostKey: TransferQueue.HostKey
    /// The folder of the server as the window showed it.
    let remote: FilePath
    /// The folder of the server REALPATH said it was.
    let resolved: FilePath
    /// Whether that path goes through a link all the same.
    let hasLink: Bool
    let local: FilePath
    /// What told the folder of this Mac from any other; `nil` if it could not be opened, and then no plan is carried out in it.
    let identity: LocalIdentity?

    init(
        server: TransferQueue.Server, hostKey: TransferQueue.HostKey, remote: FilePath, resolved: FilePath, hasLink: Bool = false,
        local: FilePath, identity: LocalIdentity?
    ) {
        self.server = server
        self.hostKey = hostKey
        self.hasLink = hasLink
        self.remote = remote
        self.resolved = resolved
        self.local = local
        self.identity = identity
    }

    /// Asks where the two folders are now.
    ///
    /// - Throws: What `SFTPSession.realPath(_:)` throws, or `BrowseFailure.connectionLost`.
    init(
        server: TransferQueue.Server, hostKey: TransferQueue.HostKey, remote: FilePath, local: FilePath, session: SFTPSession,
        giveUp: @escaping GiveUp
    ) throws {
        let resolved = try Self.resolve(remote, session, giveUp)
        let hasLink = try Self.look(atTheWayTo: resolved, session, giveUp).contains(where: Self.isLink)
        self.init(
            server: server, hostKey: hostKey, remote: remote, resolved: resolved, hasLink: hasLink, local: local,
            identity: (try? LocalFolder(opening: local.bytes))?.identity
        )
    }

    // Asks what each folder of a path is itself, the outermost first and the path last, all at once.
    private static func look(
        atTheWayTo path: FilePath, _ session: SFTPSession, _ giveUp: @escaping GiveUp
    ) throws -> [Result<FileAttributes?, SFTPError>] {
        let bytes = path.bytes
        let ends = bytes.indices.filter { $0 > 0 && bytes[$0] == 0x2F } + [bytes.count]
        var looks = [Result<FileAttributes?, SFTPError>](repeating: .success(nil), count: ends.count)
        try SyncServer(session: session, root: path, giveUp: giveUp).send(ends.map { end in
            { .linkStat(id: $0, path: Array(bytes[..<end])) }
        }) { looks[$0] = $1 }
        return looks
    }

    private static func isLink(_ look: Result<FileAttributes?, SFTPError>) -> Bool {
        kind(look) == .link
    }

    private static func kind(_ look: Result<FileAttributes?, SFTPError>) -> FileItem.Kind? {
        (try? look.get()).map { FileMode.kind(of: $0.permissions) }
    }

    private static func resolve(_ path: FilePath, _ session: SFTPSession, _ giveUp: @escaping GiveUp) throws -> FilePath {
        let bytes = try session.realPath(path.bytes, priority: .control, giveUp: giveUp)
        guard let resolved = FilePath(absolute: bytes) else {
            throw SFTPError.invalidPath([])
        }
        return resolved
    }

    /// Opens the folder of this Mac.
    ///
    /// - Throws: `Moved` if it is not the one that was compared, or `CopyError.local` if it cannot be opened.
    func openLocal() throws -> LocalFolder {
        let folder: LocalFolder
        do {
            folder = try LocalFolder(opening: local.bytes)
        } catch CopyError.local(ENOENT), CopyError.local(ENOTDIR), CopyError.local(ELOOP) {
            throw Moved()
        }
        guard let identity, folder.identity == identity else {
            throw Moved()
        }
        return folder
    }

    /// Looks whether both folders are still the ones compared, on a server with this key, and says which one is not and why, or `nil`.
    ///
    /// - Throws: `BrowseFailure.connectionLost`, or `SFTPError.gaveUp` once nobody waits any more.
    func problem(
        session: SFTPSession, hostKey: TransferQueue.HostKey, giveUp: @escaping GiveUp
    ) throws -> (folder: FilePath, reason: TransferQueue.FailureReason)? {
        guard hostKey == self.hostKey else {
            return (remote, .placeChanged)
        }
        do {
            _ = try openLocal()
        } catch {
            return (local, SyncFolders.reason(error))
        }
        do {
            guard try Self.resolve(remote, session, giveUp) == resolved else {
                return (remote, .placeChanged)
            }
            // Some servers resolve what is not there, and others leave a link as it is: LSTAT says what it is itself.
            let looks = try Self.look(atTheWayTo: resolved, session, giveUp)
            for (position, look) in looks.enumerated() {
                // What a folder above is may not be for this account to know, as in many shared servers.
                if case .failure(.status(.permissionDenied, _)) = look, position < looks.count - 1 {
                    continue
                }
                _ = try look.get()
                guard Self.kind(look) == .directory else {
                    return (remote, .placeChanged)
                }
            }
            return nil
        } catch SFTPError.status(.noSuchFile, _), SFTPError.invalidPath {
            return (remote, .placeChanged)
        } catch SFTPError.status(let code, let message) {
            return (remote, .failed(OperationFailure(SFTPError.refusal(code, message))))
        } catch SFTPError.gaveUp {
            throw SFTPError.gaveUp
        } catch {
            throw BrowseFailure.connectionLost
        }
    }

    // MARK: Files open for editing

    /// Tells whether a file of the server is open for editing in a window of the app, by either path of the folder.
    func isOpenForEditing(_ path: RelativePath) -> Bool {
        [resolved, remote].contains { EditedFiles.shared.contains(path.path(from: $0), on: server) }
    }

    /// Tells whether something inside a folder of the server is open for editing in a window of the app.
    func hasOpenForEditing(inside path: RelativePath) -> Bool {
        [resolved, remote].contains { EditedFiles.shared.contains(inside: path.path(from: $0), on: server) }
    }
}
