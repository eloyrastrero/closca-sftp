// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation

/// How something of a plan stands at the destination just before it is touched.
enum SyncStanding {
    /// It is what was seen, reached through folders that are folders and no links.
    case asSeen
    /// Nothing has its name any more.
    case gone
    /// It is something else, it is not reached as it was, or it cannot be looked at.
    case other(TransferQueue.FailureReason)
}

extension RelativePath {
    /// Returns the path of the first names of this one.
    func prefix(_ count: Int) -> RelativePath {
        RelativePath(Array(components.prefix(count)))
    }

    /// The folder it is in, which for a single name is the folder compared, with no names.
    var parent: RelativePath {
        prefix(max(0, components.count - 1))
    }

    /// Returns the whole path from a folder.
    func path(from root: FilePath) -> FilePath {
        components.reduce(root) { $0.appending($1) }
    }
}

/// What a synchronization asks the server, many things at once so that they cost one round trip, on the thread that waits.
///
/// No request it makes on its own changes anything: it looks with LSTAT, which never follows a link. The folder compared is
/// no exception: it is asked for by the path it resolved to, which has none.
struct SyncServer {
    /// What the server says of a path.
    enum Look {
        case found(FileAttributes)
        /// The server says there is no such file. OpenSSH says it too of what is below something that is not a folder.
        case absent
        case refused(SFTPError)

        /// Tells whether it is a folder itself, and not a link to one.
        var isFolder: Bool {
            if case .found(let attributes) = self {
                return FileMode.kind(of: attributes.permissions) == .directory
            }
            return false
        }
    }

    /// The most requests in flight at once.
    static let atOnce = 256

    let session: SFTPSession
    /// The folder compared, as it was resolved.
    let root: FilePath
    /// Tells whether to stop waiting for the server.
    let giveUp: GiveUp

    /// Sends the requests and hands over each answer as it comes, with its position: the attributes, `nil` for an OK, or the refusal.
    ///
    /// If it ends before every answer came, `unanswered` gets first the positions of those sent whose answer never did:
    /// the server may have done them or not.
    ///
    /// - Throws: `BrowseFailure.connectionLost`, or `SFTPError.gaveUp` once nobody waits any more.
    func send(
        _ requests: [(UInt32) -> Request], unanswered: ([Int]) -> Void = { _ in }, answered: (Int, Result<FileAttributes?, SFTPError>) -> Void
    ) throws {
        for start in stride(from: 0, to: requests.count, by: Self.atOnce) {
            let inbox = ReplyInbox()
            let range = start..<min(requests.count, start + Self.atOnce)
            var waiting = Set(range)
            func take(_ reply: Reply) throws {
                let index = Int(reply.tag)
                let answer: Result<FileAttributes?, SFTPError>
                switch reply.result {
                case .success(.attributes(_, let attributes)):
                    answer = .success(attributes)
                case .success(.status(_, .ok, _, _)):
                    answer = .success(nil)
                case .success(.status(_, let code, let message, _)):
                    answer = .failure(.refusal(code, message))
                case .success, .failure:
                    // A reply of another kind does not get here: the session closes the connection for it.
                    throw BrowseFailure.connectionLost
                }
                waiting.remove(index)
                answered(index, answer)
            }
            for index in range {
                session.send(requests[index], priority: .control, to: inbox, tag: UInt64(index))
            }
            do {
                while !waiting.isEmpty {
                    try take(next(from: inbox))
                }
            } catch {
                // What had come by then is known all the same.
                while let reply = inbox.next(until: .now()) {
                    try? take(reply)
                }
                unanswered(waiting.sorted())
                throw error
            }
        }
    }

    private func next(from inbox: ReplyInbox) throws -> Reply {
        while true {
            if let reply = inbox.next(until: .now() + SFTPSession.giveUpPoll) {
                return reply
            }
            if giveUp() {
                session.abandon(inbox)
                throw SFTPError.gaveUp
            }
        }
    }

    /// Asks what each path is itself, once each.
    ///
    /// - Throws: What `send(_:take:)` throws.
    func look(at paths: [RelativePath]) throws -> [RelativePath: Look] {
        var seen: Set<RelativePath> = []
        let paths = paths.filter { seen.insert($0).inserted }
        var looks: [RelativePath: Look] = [:]
        try send(paths.map { path in
            let bytes = path.path(from: root).bytes
            return { .linkStat(id: $0, path: bytes) }
        }) { index, answer in
            switch answer {
            case .success(let attributes):
                looks[paths[index]] = .found(attributes ?? FileAttributes())
            case .failure(let refusal):
                if case .status(.noSuchFile, _) = refusal {
                    looks[paths[index]] = .absent
                } else {
                    looks[paths[index]] = .refused(refusal)
                }
            }
        }
        return looks
    }

    /// Returns a path, with every folder on the way to it from the folder compared, which is the first.
    static func way(to path: RelativePath) -> [RelativePath] {
        (0...path.components.count).map(path.prefix)
    }

    /// Tells whether the folder compared and every folder on the way to a path are folders themselves.
    static func leads(to path: RelativePath, _ looks: [RelativePath: Look]) -> Bool {
        way(to: path).dropLast().allSatisfy { looks[$0]?.isFolder == true }
    }

    /// Says why a path is not reached as it was when the folders were compared, or `nil` if it is.
    static func problem(onTheWayTo path: RelativePath, _ looks: [RelativePath: Look]) -> TransferQueue.FailureReason? {
        for folder in way(to: path).dropLast() {
            switch looks[folder] {
            case .refused(let error):
                return .failed(OperationFailure(error))
            case let look where look?.isFolder == true:
                continue
            default:
                return .changedSinceCompared
            }
        }
        return nil
    }

    /// Tells how something of the plan stands, from what the server said of it and of every folder on the way to it.
    static func standing(of path: RelativePath, _ facts: SyncPlan.Facts, _ looks: [RelativePath: Look]) -> SyncStanding {
        // Below a folder that went, everything went; below anything else that is not a folder, nothing is told.
        let missing = way(to: path).dropFirst().first { if case .absent? = looks[$0] { true } else { false } }
        if let problem = problem(onTheWayTo: missing ?? path, looks) {
            return .other(problem)
        }
        if missing != nil {
            return .gone
        }
        switch looks[path] {
        case .found(let attributes) where facts.isKnown && facts.isStill(SyncPlan.Facts(attributes)):
            return .asSeen
        case .refused(let error):
            return .other(.failed(OperationFailure(error)))
        case .found, .absent, nil:
            return .other(.changedSinceCompared)
        }
    }
}

/// The folders of this Mac on the way to what a synchronization reads or writes, opened name by name and never through a link.
///
/// Only those on the way to the last one asked for stay open.
struct SyncFolders {
    private let root: LocalFolder
    private var open: [RelativePath: LocalFolder] = [:]

    /// Opens the folder compared, which the person chose and may be a link, if it is still the same one.
    ///
    /// - Throws: `SyncPlace.Moved` or `CopyError.local`.
    init(_ place: SyncPlace) throws {
        root = try place.openLocal()
    }

    /// Returns a folder, open.
    ///
    /// - Throws: `CopyError.local` if it, or one on the way to it, is not a folder itself or cannot be opened.
    mutating func folder(_ path: RelativePath) throws -> LocalFolder {
        open = open.filter { path.components.starts(with: $0.key.components) }
        var folder = root
        for way in SyncServer.way(to: path).dropFirst() {
            if let known = open[way] {
                folder = known
            } else {
                folder = try folder.folder(named: way.components[way.components.count - 1], creating: false)
                open[way] = folder
            }
        }
        return folder
    }

    /// Closes every folder but the one compared, so that each is looked at again.
    mutating func forget() {
        open = [:]
    }

    /// Tells how something of the plan stands on this Mac, and gives the folder it is in when it is as it was seen.
    mutating func standing(of path: RelativePath, _ facts: SyncPlan.Facts) -> (SyncStanding, LocalFolder?) {
        do {
            let folder = try folder(path.parent)
            guard let entry = try folder.entry(named: path.components[path.components.count - 1]) else {
                return (.gone, nil)
            }
            guard facts.isKnown, facts.isStill(SyncPlan.Facts(entry)) else {
                return (.other(.changedSinceCompared), nil)
            }
            return (.asSeen, folder)
        } catch CopyError.local(ENOENT) {
            return (.gone, nil)
        } catch {
            return (.other(Self.reason(error)), nil)
        }
    }

    /// Says why something of this Mac is not reached: it is no longer the folder that was compared, or it is refused.
    static func reason(_ error: any Error) -> TransferQueue.FailureReason {
        switch error {
        case is SyncPlace.Moved:
            .placeChanged
        case CopyError.local(ENOENT), CopyError.local(ENOTDIR), CopyError.local(ELOOP):
            .changedSinceCompared
        case CopyError.local(let code):
            .failed(OperationFailure(POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)))
        default:
            .failed(OperationFailure(error))
        }
    }
}
