// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import CryptoKit
import Foundation

/// Works out the hash by which a `ContentRecord` knows the files of a comparison again.
///
/// It takes in the key and the account of the server, those of the servers on the way, the two folders compared, the path of
/// the file as each side writes it, its size and date on both, and what tells the file of this Mac from itself once touched.
struct ContentHashes {
    // For each folder of the comparison that is on both sides, a hash of where it is.
    private let folders: [[UInt8]?]

    /// Works out the folders of a comparison made in a place.
    init(_ comparison: FolderComparison, at place: SyncPlace) {
        var folders: [[UInt8]?] = []
        folders.reserveCapacity(comparison.folders.count)
        for folder in comparison.folders {
            guard let parent = folder.parent else {
                folders.append(Self.hash(of: place))
                continue
            }
            guard let above = folders[parent], let local = folder.local, let remote = folder.remote else {
                folders.append(nil)
                continue
            }
            var fields = Fields()
            fields.add(above)
            fields.add(local.bytes)
            fields.add(remote.bytes)
            folders.append(fields.hash)
        }
        self.folders = folders
    }

    /// Returns the hash of a file as the comparison saw it, with this version on this Mac; `nil` if something of it is not known.
    func hash(of file: FolderDifference, _ version: LocalVersion) -> ContentRecord.Hash? {
        guard let folder = folders[file.parent], let here = file.local, let there = file.remote,
              let sizes = (here.size.flatMap { here in there.size.map { (here, $0) } }),
              let dates = (here.modified.flatMap { here in there.modified.map { (here, $0) } }) else {
            return nil
        }
        var fields = Fields()
        fields.add(folder)
        fields.add(here.name.bytes)
        fields.add(there.name.bytes)
        for number in [sizes.0, sizes.1, UInt64(dates.0), UInt64(dates.1)] + version.fields {
            fields.add(number)
        }
        return ContentRecord.hash(fields.hash)
    }

    private static func hash(of place: SyncPlace) -> [UInt8] {
        var fields = Fields()
        switch place.hostKey {
        case .presented(let key):
            fields.add(Array(key.type.utf8))
            fields.add(Array(key.fingerprint.utf8))
        case .unknown(let id):
            // The key of no other connection: what is kept with it is never found again.
            fields.add(Array(id.uuidString.utf8))
        }
        for account in [place.server.account] + place.server.jumps {
            fields.add(Array(account.user.utf8))
            fields.add(Array(account.host.utf8))
            fields.add(UInt64(account.port))
            fields.add(Array((account.hostKeyAlias ?? "").utf8))
        }
        fields.add(place.resolved.bytes)
        fields.add(place.local.bytes)
        return fields.hash
    }

    // Hashes fields one after another, each with its length, so that no two lists of them are the same bytes.
    private struct Fields {
        private var sha = SHA256()

        mutating func add(_ bytes: [UInt8]) {
            add(UInt64(bytes.count))
            sha.update(data: bytes)
        }

        mutating func add(_ number: UInt64) {
            withUnsafeBytes(of: number.bigEndian) { sha.update(bufferPointer: $0) }
        }

        var hash: [UInt8] {
            Array(sha.finalize())
        }
    }
}

extension ContentRecord {
    /// How long ago, in seconds, a file of the server has to have changed to be kept: one that is being written may change
    /// again within the same second, and its date would not say so.
    static let settledAfter: TimeInterval = 60

    /// The oldest date a file of the server has to have to be kept, the start of 1990: packages are made with every file
    /// dated in 1970, 1980 or 1985, and with the same date after a change.
    static let oldest: TimeInterval = 631_152_000

    /// Returns a comparison with the files known to be the same taken out of its differences. It looks at each of them on
    /// this Mac: a file can be written and given back the date it had.
    func takenOut(of comparison: FolderComparison, at place: SyncPlace) -> FolderComparison {
        let known = known()
        let selection = ContentSelection(comparison, includingSame: false)
        guard !known.isEmpty, selection.count > 0 else {
            return comparison
        }
        var findings = ContentSelection.Findings()
        selection.forEachVersion(in: place, hashedBy: ContentHashes(comparison, at: place)) { position, version, hash in
            guard let kind = known[hash] else {
                return
            }
            switch kind {
            case .identical: findings.identical.insert(position)
            case .sameText: findings.sameText.insert(position)
            }
            findings.versions[position] = version
        }
        return findings.versions.isEmpty ? comparison : selection.applying(findings)
    }

    /// Keeps the files of a comparison found the same in a reading of it, and lets go of those found different.
    ///
    /// Only what was read counts: what this window took for known may have been let go of by another one since.
    func keep(_ findings: ContentSelection.Findings, of selection: ContentSelection, at place: SyncPlace, now: Date = Date()) {
        // Nobody finds again what goes by a key that is not known, and it would take the place of what can be found.
        guard case .presented = place.hostKey else {
            return
        }
        let hashes = ContentHashes(selection.comparison, at: place)
        let settled = Self.oldest...max(Self.oldest, now.timeIntervalSince1970 - Self.settledAfter)
        func entries(_ positions: Set<Int>, _ kind: Kind) -> [Entry] {
            positions.filter(selection.listedPositions.contains).sorted().compactMap { position in
                let file = selection[position]
                guard let version = findings.versions[position], let date = file.remote?.modified, settled.contains(TimeInterval(date)) else {
                    return nil
                }
                return hashes.hash(of: file, version).map { Entry(hash: $0, kind: kind) }
            }
        }
        let same = entries(findings.identical, .identical) + entries(findings.sameText, .sameText)
        var different: [Hash] = []
        if !findings.different.isEmpty {
            let known = known()
            selection.forEachVersion(in: place, hashedBy: hashes) { position, _, hash in
                if findings.different.contains(position), known[hash] != nil {
                    different.append(hash)
                }
            }
        }
        if !same.isEmpty || !different.isEmpty {
            keep(same, forgetting: different)
        }
    }
}
