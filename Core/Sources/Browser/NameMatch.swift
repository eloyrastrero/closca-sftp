// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core

/// Pairs the names of the two lists of one folder: those of this Mac with those of the server.
struct NameMatch {
    /// What becomes of a name, by its position in its list.
    enum Pair: Equatable {
        case both(local: Int, remote: Int)
        case onlyLocal(Int)
        case onlyRemote(Int)
        /// The same name for this Mac, which does not tell them apart, and another for the server.
        case otherCase(local: Int, remote: Int)
        /// A name of the server that this Mac would take for another one of the same folder.
        case clashes(remote: Int)
    }

    private enum Standing {
        case free
        case paired(Int)
        case other(Int)
        case clashing
    }

    private var ofLocal: [Standing]
    private var ofRemote: [Standing]

    /// Pairs two lists without repeated names, in the order of the names by their bytes.
    ///
    /// Names with the same bytes go together first; then those that are the same text in another Unicode form, one with one;
    /// and then, with `foldsCase`, those that differ in what a disk that does not tell capitals apart ignores. A name of this
    /// Mac that could be any of several of the server is never said to be only here, nor the other way round.
    static func pairs(local: [FileName], remote: [FileName], foldsCase: Bool) -> [Pair] {
        var match = NameMatch(ofLocal: Array(repeating: .free, count: local.count), ofRemote: Array(repeating: .free, count: remote.count))
        match.pairExactly(local, remote)
        let localTexts = local.map { NameForm.text(of: $0.bytes) }
        let remoteTexts = remote.map { NameForm.text(of: $0.bytes) }
        // A String is equal to, and hashes as, any other form of the same text.
        match.group(localTexts, remoteTexts, pairsOneWithOne: true)
        if foldsCase {
            match.group(localTexts.map { $0.map(NameForm.folded) }, remoteTexts.map { $0.map(NameForm.folded) }, pairsOneWithOne: false)
        }
        return match.result(local, remote)
    }

    private mutating func pairExactly(_ local: [FileName], _ remote: [FileName]) {
        var positions: [FileName: Int] = [:]
        for (index, name) in local.enumerated() {
            positions[name] = index
        }
        for (index, name) in remote.enumerated() {
            if let found = positions[name] {
                ofLocal[found] = .paired(index)
                ofRemote[index] = .paired(found)
            }
        }
    }

    // Decides about the names that share a key, a name that is not text having none.
    private mutating func group(_ local: [String?], _ remote: [String?], pairsOneWithOne: Bool) {
        var groups: [String: (local: [Int], remote: [Int])] = [:]
        for (index, key) in local.enumerated() {
            if let key {
                groups[key, default: ([], [])].local.append(index)
            }
        }
        for (index, key) in remote.enumerated() {
            if let key {
                groups[key, default: ([], [])].remote.append(index)
            }
        }
        for group in groups.values where group.local.count + group.remote.count > 1 {
            decide(group.local, group.remote, pairsOneWithOne: pairsOneWithOne)
        }
    }

    private mutating func decide(_ local: [Int], _ remote: [Int], pairsOneWithOne: Bool) {
        let freeLocal = local.filter { if case .free = ofLocal[$0] { true } else { false } }
        let open = remote.filter {
            switch ofRemote[$0] {
            case .free, .clashing: true
            case .paired, .other: false
            }
        }
        // One of the names is taken already, so what is left of the server would be a second one.
        guard open.count == remote.count, freeLocal.count == local.count else {
            for index in open {
                ofRemote[index] = .clashing
            }
            return
        }
        guard let first = open.first, let only = freeLocal.first else {
            if open.count > 1 {
                for index in open {
                    ofRemote[index] = .clashing
                }
            }
            return
        }
        if pairsOneWithOne, freeLocal.count == 1, open.count == 1 {
            ofLocal[only] = .paired(first)
            ofRemote[first] = .paired(only)
            return
        }
        for index in freeLocal {
            ofLocal[index] = .other(first)
        }
        ofRemote[first] = .other(only)
        for index in open.dropFirst() {
            ofRemote[index] = .clashing
        }
    }

    private func result(_ local: [FileName], _ remote: [FileName]) -> [Pair] {
        var named: [(name: FileName, pair: Pair)] = []
        named.reserveCapacity(local.count + remote.count)
        for (index, standing) in ofLocal.enumerated() {
            switch standing {
            case .paired(let other): named.append((local[index], .both(local: index, remote: other)))
            case .other(let other): named.append((local[index], .otherCase(local: index, remote: other)))
            case .free, .clashing: named.append((local[index], .onlyLocal(index)))
            }
        }
        for (index, standing) in ofRemote.enumerated() {
            switch standing {
            case .free: named.append((remote[index], .onlyRemote(index)))
            case .clashing: named.append((remote[index], .clashes(remote: index)))
            case .paired, .other: break
            }
        }
        return named.sorted { $0.name.bytes.lexicographicallyPrecedes($1.name.bytes) }.map(\.pair)
    }
}
