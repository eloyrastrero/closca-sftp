// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
@testable import Core

/// Plays a server without `posix-rename@openssh.com` that has `/srv/web.html`, and refuses, holds or cuts the steps of its replacement.
final class SwapServer: @unchecked Sendable {
    /// The requests of a replacement, in order; `putBack` only when `place` is refused.
    enum Step: CaseIterable, Sendable {
        case setAside, place, putBack, clear
    }

    /// What the server does with a step.
    enum Rule: Equatable, Sendable {
        case refuse
        /// Does not answer until `release()`; a step not carried out is carried out then.
        case hold(carriedOut: Bool)
        /// The connection ends there.
        case cut(carriedOut: Bool)
    }

    static let path = "/srv/web.html"
    static let old = Array("the old version".utf8)
    static let new = Array("the new version, which is longer".utf8)

    let memory = MemorySFTPServer()
    private(set) var transport: ScriptedTransport!
    private let rules: [Step: Rule]
    private let onStep: @Sendable (Step) -> Void
    private let lock = NSLock()
    private var asidePath: [UInt8]?
    private var steps: [Step] = []
    private var heldReplies: [[UInt8]] = []
    private var heldPackets: [[UInt8]] = []

    init(_ rules: [Step: Rule] = [:], onStep: @escaping @Sendable (Step) -> Void = { _ in }) {
        self.rules = rules
        self.onStep = onStep
        memory.extensions = [("fsync@openssh.com", "1")]
        memory.put(.folder, at: "/srv")
        memory.put(.file(.init(data: Self.old, permissions: 0o640)), at: Self.path)
        transport = ScriptedTransport { [unowned self] packet in answer(packet) }
    }

    /// The steps asked for so far.
    var asked: [Step] {
        lock.withLock { steps }
    }

    /// The name the old file was set aside with, once asked for.
    var aside: FileName? {
        lock.withLock { asidePath.flatMap { FileName(Array($0.dropFirst("/srv/".utf8.count))) } }
    }

    /// What each file of the folder holds, by its name.
    var files: [String: [UInt8]] {
        var found: [String: [UInt8]] = [:]
        for path in memory.paths {
            if case .file(let file)? = memory.node(at: path) {
                found[String(path.dropFirst("/srv/".count))] = file.data
            }
        }
        return found
    }

    /// Answers what was held.
    func release() {
        let (replies, packets) = lock.withLock {
            defer { (heldReplies, heldPackets) = ([], []) }
            return (heldReplies, heldPackets)
        }
        transport.release(replies + packets.flatMap(memory.answer))
    }

    private func answer(_ packet: [UInt8]) -> [[UInt8]] {
        guard let request = MemorySFTPServer.decode(packet), let (step, id) = step(of: request) else {
            return memory.answer(packet)
        }
        lock.withLock { steps.append(step) }
        defer { onStep(step) }
        switch rules[step] {
        case nil:
            return memory.answer(packet)
        case .refuse:
            return [Self.refusal(id)]
        case .hold(let carriedOut):
            if carriedOut {
                let replies = memory.answer(packet)
                lock.withLock { heldReplies += replies }
            } else {
                lock.withLock { heldPackets.append(packet) }
            }
            return []
        case .cut(let carriedOut):
            if carriedOut {
                _ = memory.answer(packet)
            }
            transport.close()
            return []
        }
    }

    private func step(of request: Request) -> (Step, UInt32)? {
        let destination = Array(Self.path.utf8)
        switch request {
        case .rename(let id, destination, let to):
            lock.withLock { asidePath = to }
            return (.setAside, id)
        case .rename(let id, let from, destination):
            return (from == lock.withLock { asidePath } ? .putBack : .place, id)
        case .remove(let id, let path) where path == lock.withLock { asidePath }:
            return (.clear, id)
        default:
            return nil
        }
    }

    private static func refusal(_ id: UInt32) -> [UInt8] {
        var writer = ByteWriter()
        writer.writeUInt8(101)
        writer.writeUInt32(id)
        writer.writeUInt32(4)
        writer.writeString([])
        writer.writeString([])
        return writer.bytes
    }
}
