// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os

/// Keeps which files were read and found the same as those of a server, so that they are not read again to know it.
///
/// Of each one there is only a hash of everything that was known of it: with anything changed it has another hash, which is
/// not here. So nothing kept can be out of date, and no name of a file or of a server is written to the disk.
///
/// It is kept in a file beside the saved sites. One that does not read whole counts for nothing and is written over: what
/// is lost is read again.
public final class ContentRecord: Sendable {
    /// The hash of what was known of a file.
    public typealias Hash = SIMD4<UInt64>

    /// How a file was found the same.
    public enum Kind: UInt8, Sendable {
        case identical, sameText
    }

    /// A file found the same.
    public struct Entry: Equatable, Sendable {
        public let hash: Hash
        public let kind: Kind

        /// Creates an entry.
        public init(hash: Hash, kind: Kind) {
            self.hash = hash
            self.kind = kind
        }
    }

    /// The name of the file.
    public static let fileName = "contents"

    /// The most files kept: one more takes the place of the one found the same longest ago.
    public static let mostFiles = 100_000

    // What the file starts with, which says how the rest is written.
    static let mark = Array("closca-contents1".utf8)
    private static let entrySize = 33

    private let store: SiteStore?

    private struct State {
        // What the file had the last time it was read, and which file that was.
        var file: [Entry] = []
        var seen: SiteStore.Identity?
        // What is not in the file yet, which goes before what it says: the files found the same, and those to let go of.
        var same: [Entry] = []
        var gone: Set<Hash> = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Creates a record kept in the folder of a store or, without one, only while it lives.
    public init(store: SiteStore?) {
        self.store = store
    }

    /// Returns every file kept, by what the file says now: another copy of the app may have let go of one.
    public func known() -> [Hash: Kind] {
        if let store {
            let file = store.path(Self.fileName)
            let now = SiteStore.identity(of: file)
            if state.withLock({ $0.seen != now }) {
                let read = now == nil ? [] : Self.read(file) ?? []
                state.withLock { ($0.file, $0.seen) = (read, now) }
            }
        }
        let state = state.withLock { $0 }
        return Dictionary(Self.changed(state.file, state.same, state.gone).map { ($0.hash, $0.kind) }, uniquingKeysWith: { $1 })
    }

    /// Keeps some files found the same and lets go of others.
    ///
    /// What cannot be written is known while the record lives; and if that is something to let go of, the file is removed:
    /// what it says would hide a file that is different the next time the app opens.
    public func keep(_ same: [Entry], forgetting others: [Hash]) {
        state.withLock {
            $0.same = Self.changed($0.same, same, Set(others))
            $0.gone = $0.gone.union(others).subtracting(same.map(\.hash))
        }
        guard let store else {
            return
        }
        let file = store.path(Self.fileName)
        do {
            try store.makeFolder()
            let lock = try store.takeLock()
            defer { close(lock) }
            let seen = SiteStore.identity(of: file)
            let pending = state.withLock { $0 }
            let now = Self.changed(Self.read(file) ?? [], pending.same, pending.gone)
            guard case .written = try store.write(Self.encode(now), to: file, ifStill: seen, settingAside: false) else {
                throw SiteStoreError.changedMeanwhile
            }
            let written = SiteStore.identity(of: file)
            state.withLock {
                ($0.file, $0.seen) = (now, written)
                // Another window may have added more meanwhile.
                let hashes = Set(pending.same.map(\.hash))
                $0.same.removeAll { hashes.contains($0.hash) }
                $0.gone.subtract(pending.gone)
            }
        } catch {
            if state.withLock({ !$0.gone.isEmpty }) {
                unlink(file)
            }
        }
    }

    private static func changed(_ entries: [Entry], _ same: [Entry], _ others: Set<Hash>) -> [Entry] {
        let gone = others.union(same.map(\.hash))
        return Array((entries.filter { !gone.contains($0.hash) } + same).suffix(mostFiles))
    }

    private static func read(_ file: String) -> [Entry]? {
        (try? RegularFile.read(file, upTo: mark.count + mostFiles * entrySize, onlyOwn: true)).flatMap(decode)
    }

    static func encode(_ entries: [Entry]) -> [UInt8] {
        var bytes = mark
        bytes.reserveCapacity(mark.count + entries.count * entrySize)
        for entry in entries {
            for index in 0..<4 {
                withUnsafeBytes(of: entry.hash[index].bigEndian) { bytes.append(contentsOf: $0) }
            }
            bytes.append(entry.kind.rawValue)
        }
        return bytes
    }

    // All or nothing: a file with something wrong in it was not written whole by this app.
    static func decode(_ bytes: [UInt8]) -> [Entry]? {
        guard bytes.starts(with: mark), (bytes.count - mark.count) % entrySize == 0 else {
            return nil
        }
        var entries: [Entry] = []
        entries.reserveCapacity((bytes.count - mark.count) / entrySize)
        for start in stride(from: mark.count, to: bytes.count, by: entrySize) {
            guard let kind = Kind(rawValue: bytes[start + 32]) else {
                return nil
            }
            entries.append(Entry(hash: hash(bytes[start..<start + 32]), kind: kind))
        }
        return entries
    }

    /// Makes a hash of its 32 bytes.
    public static func hash(_ bytes: some Collection<UInt8>) -> Hash {
        precondition(bytes.count == 32)
        var words = Hash()
        for (index, byte) in bytes.enumerated() {
            words[index / 8] = words[index / 8] << 8 | UInt64(byte)
        }
        return words
    }
}
