// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

@Suite("Files known to be the same", .timeLimit(.minutes(10)))
struct KnownContentsTests {
    // What a hash is made of, to change one thing at a time.
    private struct Facts {
        var key = "A"
        var user = "u"
        var host = "h"
        var port: UInt16 = 22
        var alias: String?
        var jumps: [String] = []
        var resolved = "/r"
        var local = "/l"
        var folders: [(String, String)] = [("d", "d")]
        var names = ("a", "a")
        var sizes: (UInt64, UInt64) = (10, 11)
        var dates: (UInt32, UInt32) = (5, 6)
        var inode: ino_t = 1
        var size: off_t = 10
        var device: dev_t = 1
        var modified = (1, 2)
        var changed = (3, 4)

        func hash() throws -> ContentRecord.Hash? {
            let key = try PresentedHostKey(type: Array("ssh-ed25519".utf8), fingerprint: Array(("SHA256:" + String(repeating: key, count: 43)).utf8))
            let server = TransferQueue.Server(
                account: try ServerAccount(user: user, host: host, port: port, hostKeyAlias: alias),
                jumps: try jumps.map { try ServerAccount(user: "u", host: $0, port: 22) }
            )
            let place = SyncPlace(
                server: server, hostKey: .presented(key), remote: FilePath(absolute: Array("/shown".utf8))!,
                resolved: FilePath(absolute: Array(resolved.utf8))!, local: FilePath(absolute: Array(local.utf8))!, identity: nil
            )
            var all = [ComparedFolder(parent: nil, local: nil, remote: nil)]
            for folder in folders {
                all.append(ComparedFolder(parent: all.count - 1, local: Fixtures.name(folder.0), remote: Fixtures.name(folder.1)))
            }
            let file = FolderDifference(
                id: 0, parent: all.count - 1, local: ComparedFile(name: Fixtures.name(names.0), kind: .file, size: sizes.0, modified: dates.0),
                remote: ComparedFile(name: Fixtures.name(names.1), kind: .file, size: sizes.1, modified: dates.1), finding: .size, folder: nil
            )
            let comparison = FolderComparison(folders: all, differences: [file], sameFiles: 0, filesSeen: 1, foldersSeen: 1, excluded: 0)
            var info = stat()
            info.st_ino = inode
            info.st_dev = device
            info.st_size = size
            info.st_mtimespec = timespec(tv_sec: modified.0, tv_nsec: modified.1)
            info.st_ctimespec = timespec(tv_sec: changed.0, tv_nsec: changed.1)
            return ContentHashes(comparison, at: place).hash(of: file, LocalVersion(info))
        }
    }

    @Test("Gives a file another hash as soon as anything of it, of its folder or of its server is another one")
    func hashes() throws {
        let changes: [(inout Facts) -> Void] = [
            { _ in }, { $0.key = "B" }, { $0.user = "v" }, { $0.host = "i" }, { $0.port = 23 }, { $0.alias = "x" }, { $0.jumps = ["j"] },
            { $0.jumps = ["j", "k"] }, { $0.resolved = "/s" }, { $0.local = "/m" }, { $0.folders = [("d", "D")] }, { $0.folders = [("e", "d")] },
            { $0.folders = [("d", "d"), ("d", "d")] }, { $0.folders = [] }, { $0.names = ("b", "a") }, { $0.names = ("a", "b") }, { $0.sizes = (12, 11) },
            { $0.sizes = (10, 12) }, { $0.sizes = (11, 10) }, { $0.dates = (7, 6) }, { $0.dates = (5, 7) }, { $0.inode = 2 }, { $0.size = 11 }, { $0.modified = (2, 2) },
            { $0.modified = (1, 3) }, { $0.changed = (4, 4) }, { $0.changed = (3, 5) },
        ]
        var seen: [ContentRecord.Hash: Int] = [:]
        for (index, change) in changes.enumerated() {
            var facts = Facts()
            change(&facts)
            let hash = try #require(try facts.hash())
            #expect(seen[hash] == nil, "the change \(index) gives the hash of \(seen[hash] ?? -1)")
            #expect(try facts.hash() == hash)
            seen[hash] = index
        }
        // The number of a disk may be another one each time the Mac starts.
        var moved = Facts()
        moved.device = 2
        #expect(try moved.hash() == Facts().hash())
    }

    @Test("Keeps no file of the server that changed less than a minute ago or has a date to come, and none of whose version nothing is known")
    func waitsForIt() throws {
        let folder = try Fixtures.folder("known")
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data([1]).write(to: folder.appendingPathComponent("a"))
        let version = try #require(try LocalFolder(opening: Array(folder.path.utf8)).version(named: Fixtures.name("a")))
        let now: UInt32 = 1_600_000_000
        let cases: [(UInt32, Bool)] = [
            (now - 61, true), (now - 60, true), (now - 59, false), (now, false), (now + 1_000, false),
            // Packages are made with every file dated in 1970, 1980 or 1985, whatever changes in it.
            (631_152_000, true), (631_151_999, false), (499_162_500, false), (1, false),
        ]
        for (date, isKept) in cases {
            var builder = ComparisonBuilder()
            builder.add("a", .date, here: (1, 1), there: (1, date))
            let record = ContentRecord(store: nil)
            record.keep(
                .init(identical: [0], versions: [0: version]), of: ContentSelection(builder.comparison, includingSame: false), at: .somewhere,
                now: Date(timeIntervalSince1970: TimeInterval(now))
            )
            #expect(record.known().count == (isKept ? 1 : 0), "\(date)")
        }
    }

    @Test("Knows again the files of every folder, each looked at in its own, also with the same name")
    func knowsEveryFolder() throws {
        let folder = try Fixtures.folder("known")
        defer { try? FileManager.default.removeItem(at: folder) }
        var builder = ComparisonBuilder()
        var versions: [Int: LocalVersion] = [:]
        for (index, path) in ["a", "d/a", "d/e/a", "f/a"].enumerated() {
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url)
            builder.add(path, .date, here: (1, 1), there: (1, 1_600_000_000))
            versions[index] = try LocalFolder(opening: Array(url.deletingLastPathComponent().path.utf8)).version(named: Fixtures.name("a"))
        }
        let local = Array(folder.path.utf8)
        let place = SyncPlace(
            server: .named("h"), hostKey: .usual, remote: SyncBench.remote, resolved: SyncBench.remote, local: FilePath(absolute: local)!,
            identity: try LocalFolder(opening: local).identity
        )
        let selection = ContentSelection(builder.comparison, includingSame: false)
        let findings = ContentSelection.Findings(identical: Set(0..<4), versions: versions)
        let record = ContentRecord(store: nil)
        record.keep(findings, of: selection, at: place)
        #expect(record.known().count == 4)
        #expect(record.takenOut(of: builder.comparison, at: place) == selection.applying(findings))

        // Of a later reading, what was found different is let go of, and what could not be read stays.
        record.keep(.init(different: [1]), of: selection, at: place)
        #expect(record.known().count == 3)
        #expect(record.takenOut(of: builder.comparison, at: place).differences.map(\.parent) == [builder.comparison.differences[1].parent])

        // Nobody finds again what goes by a key that was not learnt.
        let unknown = SyncPlace(
            server: .named("h"), hostKey: .init(nil), remote: SyncBench.remote, resolved: SyncBench.remote, local: FilePath(absolute: local)!,
            identity: try LocalFolder(opening: local).identity
        )
        let other = ContentRecord(store: nil)
        other.keep(findings, of: selection, at: unknown)
        #expect(other.known().isEmpty)
    }

    @Test("Writes no name to the disk")
    func writesNoNames() throws {
        let folder = try Fixtures.folder("known")
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data([1]).write(to: folder.appendingPathComponent("secret-name"))
        let version = try #require(try LocalFolder(opening: Array(folder.path.utf8)).version(named: Fixtures.name("secret-name")))
        var builder = ComparisonBuilder()
        builder.add("secret-name", .date, here: (1, 1), there: (1, 1_600_000_000))
        let record = ContentRecord(store: SiteStore(folder: folder.appendingPathComponent("app")))
        record.keep(.init(identical: [0], versions: [0: version]), of: ContentSelection(builder.comparison, includingSame: false), at: .somewhere)
        let file = try Data(contentsOf: folder.appendingPathComponent("app/" + ContentRecord.fileName))
        #expect(file.count == ContentRecord.mark.count + 33)
        #expect(file.range(of: Data("secret".utf8)) == nil)
    }
}
