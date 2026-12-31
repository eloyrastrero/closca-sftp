// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Dispatch

/// Lists many folders of the server at once, on the session the panes use, behind what they ask.
///
/// A folder is given as ended only when its list is whole: the server said END OF FILE, no READDIR on its way was answered with
/// anything else, and it showed that it can look inside. OpenSSH leaves out without a word the names it cannot look at,
/// so a folder it can read and not enter ends at once, with no names and no error.
///
/// It is used on one thread, that of the comparison.
final class RemoteListings {
    enum Event: Equatable {
        case part(tag: Int, [DirectoryEntry])
        /// The whole folder has been read, and nothing in it was hidden.
        case ended(tag: Int)
        /// It is not a folder, but a link or something else, whatever the listing said.
        case notFolder(tag: Int, FileItem.Kind)
        case failed(tag: Int, FolderDifference.Unread)
    }

    /// The most bytes of listings on their way: more would keep what a pane asks waiting behind them.
    static let mostBytesUnderway = 256 * 1_024

    /// How many READDIR of a folder go together: the second says the end of a folder whose names fit in the first.
    ///
    /// The next ones wait for both, or every small folder would ask for a third, whose answer it would have to wait for.
    static let readsAtOnce = 2

    /// The bytes expected of a READDIR, by how many the folder has had: most folders end within the first two.
    static func expectedBytes(ofRead number: Int) -> Int {
        number < 2 ? 8 * 1_024 : 16 * 1_024
    }

    /// The most LSTAT in flight when many paths are asked for.
    static let looksAtOnce = 64

    private enum Question {
        /// What the path is: LSTAT, or STAT for the root.
        case kind
        case open
        case read(bytes: Int)
        /// Whether it can look inside: LSTAT of its `.`.
        case itself
    }

    private struct Folder {
        let path: [UInt8]
        let isRoot: Bool
        var kind: FileItem.Kind?
        var cursor: DirectoryCursor?
        var questions = 0
        var readsInFlight = 0
        /// How many READDIR of the ones that go together have not gone yet.
        var readsToSend = RemoteListings.readsAtOnce
        var reads = 0
        var hasEnded = false
        var canLookInside = false
        var hasAskedItself = false
        var problem: FolderDifference.Unread?
        /// Whoever asked for it wants nothing more of it.
        var isLeft = false

        var wantsReading: Bool {
            readsToSend > 0 && cursor != nil && !hasEnded && problem == nil && !isLeft && (kind == nil || kind == .directory)
        }
    }

    private let session: SFTPSession
    private let openFolders: Int
    private let giveUp: GiveUp
    private let inbox = ReplyInbox()
    private var waiting: [(path: [UInt8], tag: Int, isRoot: Bool)] = []
    // The folders open or being opened, in the order they were.
    private var order: [Int] = []
    private var folders: [Int: Folder] = [:]
    private var pending: [UInt64: (tag: Int, question: Question)] = [:]
    private var lastSerial: UInt64 = 0
    private var bytesUnderway = 0
    private var events: [Event] = []

    /// Creates it with no folder; `openFolders` is how many the server has open at once, at most.
    init(session: SFTPSession, openFolders: Int, giveUp: @escaping GiveUp) {
        self.session = session
        self.openFolders = max(1, openFolders)
        self.giveUp = giveUp
    }

    /// Tells whether another folder would be opened now, instead of waiting for one to end.
    var hasRoom: Bool {
        folders.count + waiting.count < openFolders
    }

    /// Adds a folder to list, with a tag that no folder not ended yet has; the root, which the person chose, may be a link to one.
    func add(_ path: FilePath, tag: Int, isRoot: Bool = false) {
        waiting.append((path.bytes, tag, isRoot))
    }

    /// Stops reading a folder: nothing more is told of it, and it is closed once what was asked of it has come back.
    func leave(_ tag: Int) {
        guard folders[tag] != nil else {
            return
        }
        folders[tag]?.isLeft = true
        events.removeAll { event in
            switch event {
            case .part(tag, _), .ended(tag), .notFolder(tag, _), .failed(tag, _): true
            default: false
            }
        }
        settle(tag)
    }

    /// Waits for the next thing the server says; `nil` once every folder added has ended or failed.
    ///
    /// - Throws: `SFTPError.gaveUp` once told to stop, or the error the connection ended with.
    func next() throws -> Event? {
        while true {
            // Also with a server that never stops answering.
            guard !giveUp() else {
                throw SFTPError.gaveUp
            }
            if !events.isEmpty {
                return events.removeFirst()
            }
            ask()
            guard !folders.isEmpty else {
                return nil
            }
            guard let reply = inbox.next(until: .now() + SFTPSession.giveUpPoll) else {
                continue
            }
            try take(reply)
        }
    }

    /// What the server says of a path.
    enum Look {
        case found(FileAttributes)
        /// It says that there is no such file.
        case absent
        case refused
    }

    /// Asks what many paths are (LSTAT), and returns what the server says of each.
    ///
    /// - Throws: `SFTPError.gaveUp` once told to stop, or the error the connection ended with.
    func look(count: Int, path: (Int) -> FilePath) throws -> [Look] {
        let answers = ReplyInbox()
        var found = [Look](repeating: .refused, count: count)
        var asked = 0
        var answered = 0
        while answered < count {
            while asked < count, asked - answered < Self.looksAtOnce {
                let bytes = path(asked).bytes
                session.send({ .linkStat(id: $0, path: bytes) }, priority: .control, to: answers, tag: UInt64(asked))
                asked += 1
            }
            guard !giveUp() else {
                session.abandon(answers)
                throw SFTPError.gaveUp
            }
            guard let reply = answers.next(until: .now() + SFTPSession.giveUpPoll) else {
                continue
            }
            answered += 1
            switch try reply.result.get() {
            case .attributes(_, let attributes):
                found[Int(reply.tag)] = .found(attributes)
            case .status(_, .noSuchFile, _, _):
                found[Int(reply.tag)] = .absent
            case .status:
                break
            default:
                throw brokenReply()
            }
        }
        return found
    }

    /// Closes what is open without waiting for the server; what it opens from now on is closed too.
    func close() {
        // An OPENDIR no longer due has its answer in the inbox or about to be: it is waited for, or nobody would close that folder.
        var opened: Set<UInt64> = []
        for (serial, asked) in pending {
            if case .open = asked.question, !session.abandon(inbox, where: { $0 == serial }) {
                opened.insert(serial)
            }
        }
        let deadline = DispatchTime.now() + 1
        while !opened.isEmpty, let reply = inbox.next(until: deadline) {
            if opened.remove(reply.tag) != nil, case .success(.handle(_, let handle)) = reply.result {
                session.closeDirectoryWithoutWaiting(DirectoryCursor(handle: handle), priority: .control)
            }
        }
        for folder in folders.values {
            if let cursor = folder.cursor {
                session.closeDirectoryWithoutWaiting(cursor, priority: .control)
            }
        }
        waiting = []
        order = []
        folders = [:]
        pending = [:]
        events = []
    }

    // Opens the folders there is room for, and asks for the next parts of those open: first of the ones with nothing on its way.
    private func ask() {
        while folders.count < openFolders, !waiting.isEmpty {
            let (path, tag, isRoot) = waiting.removeFirst()
            folders[tag] = Folder(path: path, isRoot: isRoot)
            order.append(tag)
            send(.kind, of: tag) { isRoot ? .stat(id: $0, path: path) : .linkStat(id: $0, path: path) }
            send(.open, of: tag) { .openDirectory(id: $0, path: path) }
        }
        for sent in 0..<Self.readsAtOnce {
            for tag in order {
                guard let folder = folders[tag], folder.wantsReading, folder.readsToSend == Self.readsAtOnce - sent, let handle = folder.cursor?.handle else {
                    continue
                }
                let bytes = Self.expectedBytes(ofRead: folder.reads)
                guard bytesUnderway + bytes <= Self.mostBytesUnderway else {
                    return
                }
                bytesUnderway += bytes
                folders[tag]?.reads += 1
                folders[tag]?.readsToSend -= 1
                folders[tag]?.readsInFlight += 1
                send(.read(bytes: bytes), of: tag) { .readDirectory(id: $0, handle: handle) }
            }
        }
    }

    private func send(_ question: Question, of tag: Int, _ request: (UInt32) -> Request) {
        lastSerial += 1
        pending[lastSerial] = (tag, question)
        folders[tag]?.questions += 1
        session.send(request, priority: .control, to: inbox, tag: lastSerial)
    }

    private func take(_ reply: Reply) throws {
        guard let (tag, question) = pending.removeValue(forKey: reply.tag) else {
            return
        }
        if case .read(let bytes) = question {
            bytesUnderway -= bytes
            folders[tag]?.readsInFlight -= 1
            if folders[tag]?.readsInFlight == 0 {
                folders[tag]?.readsToSend = Self.readsAtOnce
            }
        }
        folders[tag]?.questions -= 1
        let response = try reply.result.get()
        switch (question, response) {
        case (.kind, .attributes(_, let attributes)):
            folders[tag]?.kind = FileMode.kind(of: attributes.permissions)
        case (.open, .handle(_, let handle)):
            folders[tag]?.cursor = DirectoryCursor(handle: handle)
        case (.read, .name(_, let entries)):
            takeNames(entries, of: tag)
        case (.read, .status(_, .endOfFile, _, _)):
            folders[tag]?.hasEnded = true
        case (.itself, .attributes(_, let attributes)):
            folders[tag]?.canLookInside = FileMode.kind(of: attributes.permissions) == .directory
        case (.itself, .status):
            break
        case (_, .status(_, let code, let message, _)):
            fail(tag, .failed(OperationFailure(SFTPError.refusal(code, message))))
        default:
            throw brokenReply()
        }
        settle(tag)
    }

    // Hands over the names of a part, also of one that comes after the end: they are names of the folder all the same.
    private func takeNames(_ entries: [NameEntry], of tag: Int) {
        guard folders[tag]?.isLeft == false, folders[tag]?.problem == nil else {
            return
        }
        // A part without names is neither names nor an end: what is missing cannot be told.
        guard !entries.isEmpty else {
            fail(tag, .hidden)
            return
        }
        do {
            if let part = try folders[tag]?.cursor?.take(entries), !part.isEmpty {
                events.append(.part(tag: tag, part))
            }
        } catch {
            fail(tag, .failed(OperationFailure(error)))
        }
    }

    // Keeps the first problem of a folder: the later ones may come of it.
    private func fail(_ tag: Int, _ problem: FolderDifference.Unread) {
        if folders[tag]?.problem == nil {
            folders[tag]?.problem = problem
        }
    }

    // Says how a folder ended, once nothing asked of it is on its way, and closes it.
    private func settle(_ tag: Int) {
        guard let folder = folders[tag], folder.questions == 0 else {
            return
        }
        if folder.isLeft {
            finish(tag, nil)
        } else if let kind = folder.kind, kind != .directory {
            finish(tag, .notFolder(tag: tag, kind))
        } else if let problem = folder.problem {
            finish(tag, .failed(tag: tag, problem))
        } else if folder.hasEnded {
            if folder.cursor?.hasListedItself == true || folder.canLookInside {
                finish(tag, .ended(tag: tag))
            } else if folder.hasAskedItself {
                finish(tag, .failed(tag: tag, .hidden))
            } else {
                folders[tag]?.hasAskedItself = true
                let itself = (folder.path == [0x2F] ? [] : folder.path) + [0x2F, 0x2E]
                send(.itself, of: tag) { .linkStat(id: $0, path: itself) }
            }
        }
    }

    private func finish(_ tag: Int, _ event: Event?) {
        if let cursor = folders[tag]?.cursor {
            session.closeDirectoryWithoutWaiting(cursor, priority: .control)
        }
        folders[tag] = nil
        order.removeAll { $0 == tag }
        if let event {
            events.append(event)
        }
    }

    // The session already refuses a reply its request does not allow, so this is a second barrier.
    private func brokenReply() -> SFTPError {
        session.close()
        return .unexpectedResponse
    }
}

extension SFTPError {
    /// The most bytes kept of a message of the server: a comparison may keep one for each folder.
    static let messageKept = 200

    /// Creates a refusal with the beginning of its message, cut between two characters: the server chooses how long it is.
    static func refusal(_ code: StatusCode, _ message: [UInt8]) -> SFTPError {
        guard message.count > messageKept else {
            return .status(code: code, message: message)
        }
        var end = messageKept
        // A character of UTF-8 takes four bytes at most, and all but the first begin with 10.
        while end > messageKept - 3, message[end] & 0xC0 == 0x80 {
            end -= 1
        }
        return .status(code: code, message: Array(message[..<end]))
    }
}
