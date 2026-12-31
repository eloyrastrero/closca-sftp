// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os
import Testing
@testable import Browser
@testable import Core

/// Two folders to compare and to make alike: one of this Mac, and `/r` of a server in memory.
///
/// What goes to the Trash goes to a folder of its own, never to that of the person.
@MainActor
final class SyncBench {
    typealias Facts = (size: Int, date: Int)

    nonisolated static let old: Facts = (3, 1_600_000_000)
    nonisolated static let new: Facts = (5, 1_700_000_000)

    let folder: URL
    let trash: URL
    let server = MemorySFTPServer()
    let queue: TransferQueue
    private(set) var log: [String] = []
    private(set) var session: SFTPSession
    private(set) var transport: ScriptedTransport
    /// The paths sent to the Trash, in order.
    nonisolated let trashed = OSAllocatedUnfairLock(initialState: [String]())
    /// Whether the disk of this Mac has no Trash.
    nonisolated let hasNoTrash = OSAllocatedUnfairLock(initialState: false)
    /// What happens just before something goes to the Trash.
    nonisolated let beforeTrash = OSAllocatedUnfairLock<(@Sendable (String) -> Void)?>(initialState: nil)

    init() throws {
        folder = try Fixtures.folder("sync")
        trash = try Fixtures.folder("sync-trash")
        server.put(.folder, at: "/r")
        transport = server.transport()
        session = try SFTPSession(transport: transport)
        let (trash, trashed, hasNoTrash, beforeTrash) = (trash, trashed, hasNoTrash, beforeTrash)
        let local = LocalDirectory { url in
            beforeTrash.withLock { $0 }?(url.path)
            guard !hasNoTrash.withLock({ $0 }) else {
                throw CocoaError(.featureUnsupported)
            }
            try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(UUID().uuidString))
            trashed.withLock { $0.append(url.path) }
        }
        final class Lines { var add: (String) -> Void = { _ in } }
        let lines = Lines()
        queue = TransferQueue(
            local: PaneModel(worker: Worker(name: "sync local")), remote: PaneModel(worker: Worker(name: "sync remote")),
            log: { lines.add($0) }, silenceNotice: CopyRunner.silenceNotice, localDirectory: local
        )
        lines.add = { [weak self] in self?.log.append($0) }
        queue.connected(session, server: .named("server"))
    }

    deinit {
        chmod(folder.path, 0o700)
        for name in (try? FileManager.default.subpathsOfDirectory(atPath: folder.path)) ?? [] {
            chmod(folder.path + "/" + name, 0o700)
        }
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.removeItem(at: trash)
    }

    // MARK: The two folders

    /// Makes a file here, there or on both sides, and the folders that lead to it.
    func file(_ name: String, here: Facts? = nil, there: Facts? = nil) throws {
        if let here {
            let url = folder.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 0x48, count: here.size).write(to: url)
            try Fixtures.setModified(url, here.date)
        }
        if let there {
            put(name, there)
        }
    }

    /// Makes a file of the server, and the folders that lead to it.
    func put(_ name: String, _ facts: Facts) {
        folders((name as NSString).deletingLastPathComponent)
        server.put(.file(.init(data: Array(repeating: 0x54, count: facts.size), modified: UInt32(facts.date))), at: "/r/" + name)
    }

    /// Makes a folder of the server and those above it.
    func folders(_ name: String) {
        var path = "/r"
        for part in name.split(separator: "/") {
            path += "/" + part
            server.put(.folder, at: path)
        }
    }

    func url(_ name: String) -> URL {
        folder.appendingPathComponent(name)
    }

    /// The files and folders of the server below `/r`, each file with its size.
    var there: [String] {
        server.paths.filter { $0.hasPrefix("/r/") }.map { path in
            if case .file(let file)? = server.node(at: path) { "\(path.dropFirst(3)) \(file.data.count)" } else { String(path.dropFirst(3)) }
        }
    }

    /// The files and folders of this Mac, each file with its size.
    var here: [String] {
        let names = (try? FileManager.default.subpathsOfDirectory(atPath: folder.path)) ?? []
        return names.sorted().map { name in
            var info = stat()
            lstat(url(name).path, &info)
            return info.st_mode & S_IFMT == S_IFREG ? "\(name) \(info.st_size)" : name
        }
    }

    /// What went to the Trash, by its path inside the folder compared.
    var trashedNames: [String] {
        trashed.withLock { $0 }.map { String($0.dropFirst(folder.path.count + 1)) }
    }

    nonisolated static func path(_ url: URL) -> FilePath {
        FilePath(absolute: Array(url.path.utf8))!
    }

    nonisolated static let remote = FilePath(absolute: Array("/r".utf8))!

    // MARK: Comparing and carrying out

    /// Compares the two folders.
    func compare() async throws -> FolderComparison {
        try await Self.compare(Self.path(folder), Self.remote, session)
    }

    nonisolated static func compare(_ local: FilePath, _ remote: FilePath, _ session: SFTPSession) async throws -> FolderComparison {
        let worker = Worker(name: "sync comparison")
        defer { worker.shutDown() }
        return try await worker.run {
            try ComparisonWalk(local: local, remote: remote, excluding: .standard, foldsCase: true).run(session: session, on: LocalDirectory(), stop: StopFlag())
        }
    }

    /// Returns the plan of everything that can be marked.
    nonisolated static func everything(_ comparison: FolderComparison, _ direction: SyncDirection) -> SyncPlan {
        var marks = SyncMarks(comparison, direction)
        comparison.differences.forEach { marks.set($0.id, true) }
        return SyncPlan(marks)
    }

    /// Compares and returns the plan of everything that can be marked.
    func plan(_ direction: SyncDirection) async throws -> SyncPlan {
        Self.everything(try await compare(), direction)
    }

    /// Adds a plan to the queue.
    func start(_ plan: SyncPlan) throws -> TransferQueue.ID {
        let (from, to) = plan.direction == .upload ? (Self.path(folder), Self.remote) : (Self.remote, Self.path(folder))
        return try #require(queue.synchronize(plan, from: from, to: to, on: .named("server")))
    }

    /// Carries out a plan and returns how it ended, checking that the server was asked to change nothing that is not in it.
    func carryOut(_ plan: SyncPlan) async throws -> TransferQueue.Report {
        let before = server.requests.count
        let id = try start(plan)
        let report = try await report(id)
        #expect(changes(notIn: plan, after: before).isEmpty)
        return report
    }

    func state(_ id: TransferQueue.ID) -> TransferQueue.State? {
        queue.items.first { $0.id == id }?.state
    }

    func progress(_ id: TransferQueue.ID) -> TransferQueue.Progress? {
        queue.items.first { $0.id == id }?.progress
    }

    /// Waits until an item ends, and returns how.
    func report(_ id: TransferQueue.ID) async throws -> TransferQueue.Report {
        var report: TransferQueue.Report?
        let ended = await Self.eventually { [self] in
            switch state(id) {
            case .finished(let ended), .stopped(let ended):
                report = ended
                return true
            case .deciding, .askingOversized:
                Issue.record("It asked something")
                return true
            default:
                return false
            }
        }
        #expect(ended)
        return try #require(report)
    }

    static func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(patience)
        while !condition() {
            guard Date() < deadline else {
                return false
            }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return true
    }

    /// Connects again to the same server.
    func connectAgain() throws {
        transport = server.transport()
        session = try SFTPSession(transport: transport)
        queue.connected(session, server: .named("server"))
    }

    // MARK: What the server was asked

    /// The paths of the server asked to be removed, folders with a `/` at the end, but for our temporary files.
    var removals: [String] {
        server.requests.compactMap { request in
            switch request {
            case .remove(_, let path) where !Self.isTemporary(path): String(decoding: path.dropFirst(3), as: UTF8.self)
            case .removeDirectory(_, let path): String(decoding: path.dropFirst(3), as: UTF8.self) + "/"
            default: nil
            }
        }
    }

    nonisolated static func isTemporary(_ path: [UInt8]) -> Bool {
        FilePath(absolute: path)?.lastComponent.map(PartialName.isTemporary) ?? false
    }

    /// The requests that change something a plan does not say, but for our temporary files beside what it copies.
    func changes(notIn plan: SyncPlan, after count: Int = 0) -> [Request] {
        let isUpload = plan.direction == .upload
        func paths(_ all: [RelativePath]) -> Set<[UInt8]> {
            isUpload ? Set(all.map { $0.path(from: Self.remote).bytes }) : []
        }
        let copies = paths(plan.copies.map(\.destination))
        let beside = paths(plan.copies.map(\.destination.parent))
        let folders = paths(plan.folders.map(\.destination))
        let files = paths(plan.deletions.filter { !$0.isFolder }.map(\.destination))
        let emptied = paths(plan.deletions.filter(\.isFolder).map(\.destination))
        let dates = paths(plan.dates.map(\.destination))
        func isOurs(_ path: [UInt8]) -> Bool {
            Self.isTemporary(path) && beside.contains(FilePath(absolute: path)!.parent.bytes)
        }
        return server.requests.dropFirst(count).filter { request in
            switch request {
            case .open(_, let path, let flags, _): flags != [.read] && !isOurs(path)
            case .remove(_, let path): !files.contains(path) && !isOurs(path)
            case .removeDirectory(_, let path): !emptied.contains(path)
            case .makeDirectory(_, let path, _): !folders.contains(path)
            case .setStat(_, let path, let attributes): !dates.contains(path) || attributes != FileAttributes(times: attributes.times)
            case .rename(_, let from, let to): !isOurs(from) && !copies.contains(from) || !isOurs(to) && !copies.contains(to)
            case .extended(_, let name, let data):
                switch String(decoding: name, as: UTF8.self) {
                case "posix-rename@openssh.com":
                    {
                        var reader = ByteReader(data)
                        let (from, to) = ((try? reader.readString()) ?? [], (try? reader.readString()) ?? [])
                        return !isOurs(from) || !copies.contains(to)
                    }()
                case "lsetstat@openssh.com":
                    {
                        var reader = ByteReader(data)
                        return !dates.contains((try? reader.readString()) ?? [])
                    }()
                default: false
                }
            default: false
            }
        }
    }
}

extension TransferQueue.Report {
    /// The reasons of the failures, by name.
    var reasons: [String: TransferQueue.FailureReason] {
        Dictionary(failures.map { ($0.name, $0.reason) }) { first, _ in first }
    }
}
