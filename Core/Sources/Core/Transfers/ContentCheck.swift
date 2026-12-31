// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin
import Dispatch

/// Reads files of the server and compares each, byte by byte, with one of this Mac; it writes nothing on either side.
///
/// Two files are identical only if as many bytes as their listings said were read and are the same, both end there, and
/// neither changed while it was read. Nothing of a file is kept once compared, so memory does not grow with its size.
///
/// It is used on one thread, the one that calls `run`.
public final class ContentCheck {
    /// A file of the server and the one of this Mac to compare it with, as the listings said they are.
    public struct File {
        /// What its verdict carries.
        public let tag: Int
        /// The path on the server.
        public let remote: [UInt8]
        /// The folder of this Mac, open.
        public let folder: LocalFolder
        /// The name in that folder.
        public let name: FileName
        /// The size of both.
        public let size: UInt64
        /// The date of the last change of each, in seconds since 1970 UTC.
        public let modified: (local: UInt32, remote: UInt32)

        /// Creates a file to compare.
        public init(tag: Int, remote: [UInt8], folder: LocalFolder, name: FileName, size: UInt64, modified: (local: UInt32, remote: UInt32)) {
            self.tag = tag
            self.remote = remote
            self.folder = folder
            self.name = name
            self.size = size
            self.modified = modified
        }
    }

    /// What was found of a file.
    public enum Verdict: Equatable, Sendable {
        case identical
        /// A byte differs, or the file of the server does not end where its size says.
        case different
        /// One of the two is not what the listings said, before or after it was read, so nothing is said of them.
        case changed
        /// One of the two could not be read.
        case failed(CopyError)
    }

    private enum Question {
        case look, open, examine
        case read(Range<UInt64>)
        /// One byte past the last one: only the end of the file is there.
        case end
        case examineAgain, close, lookAgain
    }

    // A file being compared.
    private final class Item {
        let file: File
        let descriptor: Int32
        // What the file of this Mac was when it was opened.
        let opened: stat
        var handle: [UInt8]?
        var window: DataWindow
        var isReading = false
        var hasAskedEnd = false
        var endsThere = false
        // How many bytes are the same on both sides, each counted once.
        var equal: UInt64 = 0
        // How many bytes the progress has told.
        var told: UInt64 = 0
        var shortAnswers = 0
        // Why nothing can be said of its contents: the first reason found.
        var problem: Verdict?
        var questions = 0

        init(file: File, descriptor: Int32, opened: stat, chunk: Int) {
            self.file = file
            self.descriptor = descriptor
            self.opened = opened
            window = DataWindow(from: 0, to: file.size, chunk: chunk)
        }

        deinit {
            Darwin.close(descriptor)
        }
    }

    /// The most files open on the server at once: what transfers and editing leave of what it said, as for a comparison.
    let mostFiles: Int

    private let session: SFTPSession
    private let giveUp: GiveUp
    private let piece: Int
    private var inbox = ReplyInbox()
    private var items: [Item] = []
    private var pending: [UInt64: (item: Item, question: Question)] = [:]
    private var lastSerial: UInt64 = 0
    // The data bytes asked for that have no answer yet.
    private(set) var queued = 0

    /// Creates a check on a session, with the limits the server gave; `giveUp` tells it to stop.
    public init(session: SFTPSession, limits: SFTPLimits, giveUp: @escaping GiveUp) {
        self.session = session
        self.giveUp = giveUp
        mostFiles = limits.comparedFolders
        piece = min(limits.readLength, CopyRunner.largestPiece)
    }

    /// Compares the files `next` hands over, many at once, until it gives `nil`, and tells a verdict of each.
    ///
    /// `seen` gets, just before an identical verdict, what the file of this Mac was when it was opened to read it.
    /// `progress` gets how many bytes more are done with: those read, and those there is no need to read.
    ///
    /// - Throws: `SFTPError.gaveUp` once told to stop, or the error the connection ended with. Files with no verdict by then get none.
    public func run(
        next: () -> File?, seen: (Int, LocalVersion) -> Void = { _, _ in }, tell: (Int, Verdict) -> Void, progress: (UInt64) -> Void
    ) throws {
        inbox = ReplyInbox()
        defer { letGo() }
        var taking = true
        while true {
            // Also with a server that never stops answering.
            guard !giveUp() else {
                throw SFTPError.gaveUp
            }
            if taking, items.count < mostFiles {
                if let file = next() {
                    start(file, tell, progress)
                } else {
                    taking = false
                }
                continue
            }
            askForData()
            guard !items.isEmpty else {
                return
            }
            guard let reply = inbox.next(until: .now() + SFTPSession.giveUpPoll) else {
                continue
            }
            try take(reply, seen, tell, progress)
        }
    }

    // MARK: This Mac

    private func start(_ file: File, _ tell: (Int, Verdict) -> Void, _ progress: (UInt64) -> Void) {
        // Without waiting: a named pipe put in its place would leave this thread waiting for whoever writes in it.
        let descriptor = LocalFolder.withName(file.name) {
            openat(file.folder.descriptor, $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_NOCTTY | O_CLOEXEC)
        }
        guard descriptor >= 0 else {
            let code = errno
            progress(file.size)
            return tell(file.tag, code == ENOENT || code == ELOOP ? .changed : .failed(.local(code)))
        }
        var info = stat()
        let isRead = fstat(descriptor, &info) == 0
        let item = Item(file: file, descriptor: descriptor, opened: info, chunk: piece)
        let entry = LocalEntry(info)
        guard isRead, entry.kind == .file, entry.size == file.size, entry.modified == file.modified.local else {
            progress(file.size)
            return tell(file.tag, .changed)
        }
        items.append(item)
        // Before opening it: a server that opens a named pipe waits for whoever writes in it, and answers nothing more.
        ask(.look, of: item) { .linkStat(id: $0, path: file.remote) }
    }

    // Tells whether the name is still the file that was opened, with nothing written in it since: a program that saves a
    // file often puts another one in its place.
    private static func isUnchanged(_ item: Item) -> Bool {
        var now = stat()
        guard LocalFolder.withName(item.file.name, { fstatat(item.file.folder.descriptor, $0, &now, AT_SYMLINK_NOFOLLOW) }) == 0 else {
            return false
        }
        let before = item.opened
        return LocalIdentity(now) == LocalIdentity(before) && now.st_size == before.st_size
            && now.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec && now.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec
    }

    // MARK: The server

    private func ask(_ question: Question, of item: Item, cost: Int = 0, _ make: (UInt32) -> Request) {
        lastSerial += 1
        pending[lastSerial] = (item, question)
        item.questions += 1
        queued += cost
        session.send(make, priority: cost > 0 ? .data : .control, to: inbox, tag: lastSerial)
    }

    // Asks for the next bytes of the files being read, the first ones taken first, while there is room.
    private func askForData() {
        for item in items where item.isReading {
            guard let handle = item.handle else {
                continue
            }
            while queued == 0 || queued + piece <= CopyRunner.queuedData, let next = item.window.take(span: CopyRunner.maxSpan) {
                ask(.read(next), of: item, cost: next.count) { .read(id: $0, handle: handle, offset: next.lowerBound, length: UInt32(next.count)) }
            }
            if item.window.isHandedOut, !item.hasAskedEnd {
                item.hasAskedEnd = true
                ask(.end, of: item, cost: 1) { .read(id: $0, handle: handle, offset: item.file.size, length: 1) }
            }
        }
    }

    private func take(_ reply: Reply, _ seen: (Int, LocalVersion) -> Void, _ tell: (Int, Verdict) -> Void, _ progress: (UInt64) -> Void) throws {
        guard let (item, question) = pending.removeValue(forKey: reply.tag) else {
            return
        }
        item.questions -= 1
        switch question {
        case .read(let range): queued -= range.count
        case .end: queued -= 1
        default: break
        }
        let response = try reply.result.get()
        switch (question, response) {
        case (.close, .status):
            // Whatever it says, the bytes were read.
            break
        case (.read(let range), .data(_, let data)):
            compare(data, at: range, of: item)
            item.told += UInt64(data.count)
            progress(UInt64(data.count))
        case (.end, .data(_, let data)):
            if data.isEmpty {
                stop(item, .failed(.serverStalls))
            }
        case (.read, .status(_, .endOfFile, _, _)):
            stop(item)
        case (.end, .status(_, .endOfFile, _, _)):
            item.endsThere = true
        case (_, .status(_, let code, let message, _)):
            stop(item, code == .noSuchFile ? .changed : .failed(.remote(.status(code: code, message: message))))
        case (.look, .attributes(_, let attributes)), (.examine, .attributes(_, let attributes)),
             (.examineAgain, .attributes(_, let attributes)), (.lookAgain, .attributes(_, let attributes)):
            guard Self.isAsListed(attributes, item.file) else {
                stop(item, .changed)
                break
            }
            if case .look = question {
                return ask(.open, of: item) { .open(id: $0, path: item.file.remote, flags: [.read], attributes: FileAttributes()) }
            }
            if case .examine = question {
                item.isReading = true
            }
        case (.open, .handle(_, let handle)):
            item.handle = handle
            return ask(.examine, of: item) { .fileStat(id: $0, handle: handle) }
        default:
            // The session already refuses a reply its request does not allow, so this is a second barrier.
            session.close()
            throw SFTPError.unexpectedResponse
        }
        settle(item, seen, tell, progress)
    }

    // Tells whether what the server says of a file is a regular file with the size and the date of its listing; what it does not say is not.
    private static func isAsListed(_ attributes: FileAttributes, _ file: File) -> Bool {
        FileCopy.kind(attributes) == FileCopy.regularFile && attributes.size == file.size && attributes.times?.modified == file.modified.remote
    }

    // Compares some bytes of the server with those of this Mac, and asks again for what a short answer left out.
    private func compare(_ data: [UInt8], at range: Range<UInt64>, of item: Item) {
        item.window.answered(range)
        guard !data.isEmpty else {
            return stop(item, .failed(.serverStalls))
        }
        var local = [UInt8](repeating: 0, count: data.count)
        let read = FileCopy.readFully(item.descriptor, &local, at: range.lowerBound)
        guard read >= 0 else {
            return stop(item, .failed(.local(errno)))
        }
        guard read == data.count, memcmp(data, local, read) == 0 else {
            return stop(item)
        }
        item.equal += UInt64(read)
        item.window.askAgain(range.lowerBound + UInt64(read)..<range.upperBound)
        // As in a download: a server that gives a few bytes at a time would make it last for ever.
        item.shortAnswers = data.count * FileDownload.shortShare < range.count ? item.shortAnswers + 1 : 0
        if item.shortAnswers >= FileDownload.mostShortAnswers {
            stop(item, .failed(.serverStalls))
        }
    }

    // Asks for nothing more of the contents of a file, with why nothing can be said of them, if that is so.
    private func stop(_ item: Item, _ problem: Verdict? = nil) {
        item.isReading = false
        item.hasAskedEnd = true
        item.problem = item.problem ?? problem
    }

    // Moves a file on once nothing asked of it is on its way: it is looked at again when it has been read, and then it has a verdict.
    private func settle(_ item: Item, _ seen: (Int, LocalVersion) -> Void, _ tell: (Int, Verdict) -> Void, _ progress: (UInt64) -> Void) {
        guard item.questions == 0, !item.isReading || (item.window.isComplete && item.hasAskedEnd) else {
            return
        }
        if let handle = item.handle {
            item.isReading = false
            item.handle = nil
            ask(.examineAgain, of: item) { .fileStat(id: $0, handle: handle) }
            ask(.close, of: item) { .close(id: $0, handle: handle) }
            // By its name too: what is open may not be what has the name any more.
            ask(.lookAgain, of: item) { .linkStat(id: $0, path: item.file.remote) }
            return
        }
        items.removeAll { $0 === item }
        progress(item.file.size - item.told)
        let verdict = verdict(of: item)
        if verdict == .identical {
            seen(item.file.tag, LocalVersion(item.opened))
        }
        tell(item.file.tag, verdict)
    }

    private func verdict(of item: Item) -> Verdict {
        if let problem = item.problem {
            return problem
        }
        guard Self.isUnchanged(item) else {
            return .changed
        }
        return item.equal == item.file.size && item.endsThere ? .identical : .different
    }

    // Closes what is open on the server without waiting for it, however the check ended.
    private func letGo() {
        // An OPEN no longer due has its answer in the inbox or about to be: it is waited for, or nobody would close that file.
        var opened: Set<UInt64> = []
        for (serial, asked) in pending {
            switch asked.question {
            case .open:
                if !session.abandon(inbox, where: { $0 == serial }) {
                    opened.insert(serial)
                }
            case .close:
                break
            default:
                session.abandon(inbox, where: { $0 == serial })
            }
        }
        var handles = items.compactMap(\.handle)
        let deadline = DispatchTime.now() + 1
        while !opened.isEmpty, let reply = inbox.next(until: deadline) {
            if opened.remove(reply.tag) != nil, case .success(.handle(_, let handle)) = reply.result {
                handles.append(handle)
            }
        }
        for handle in handles {
            session.send({ .close(id: $0, handle: handle) }, priority: .control, to: ReplyInbox(), tag: 0)
        }
        items = []
        pending = [:]
        queued = 0
    }
}
