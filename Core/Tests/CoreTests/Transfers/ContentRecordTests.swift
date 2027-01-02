// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Suite("Record of the files found the same", .timeLimit(.minutes(10)))
struct ContentRecordTests {
    private static func entry(_ number: UInt64, _ kind: ContentRecord.Kind = .identical) -> ContentRecord.Entry {
        .init(hash: .init(number, 2, 3, number << 32), kind: kind)
    }

    // A folder that is not there yet, removed at the end.
    private static func inFolder(_ body: (URL) throws -> Void) throws {
        let folder = try Fixtures.folder("record")
        defer { try? FileManager.default.removeItem(at: folder) }
        try body(folder.appendingPathComponent("app"))
    }

    private static func numbers(_ record: ContentRecord) -> [UInt64] {
        record.known().keys.map { $0[0] }.sorted()
    }

    @Test("Keeps files between one record and the next, in a file only its owner reads, and lets go of those it is told to")
    func keeps() throws {
        try Self.inFolder { folder in
            let record = ContentRecord(store: SiteStore(folder: folder))
            #expect(record.known().isEmpty)
            record.keep([Self.entry(1), Self.entry(2, .sameText), Self.entry(3)], forgetting: [])
            record.keep([Self.entry(4), Self.entry(1, .sameText)], forgetting: [Self.entry(3).hash, Self.entry(9).hash])
            let expected: [ContentRecord.Hash: ContentRecord.Kind] = [
                Self.entry(1).hash: .sameText, Self.entry(2).hash: .sameText, Self.entry(4).hash: .identical,
            ]
            #expect(record.known() == expected)
            #expect(ContentRecord(store: SiteStore(folder: folder)).known() == expected)
            // One found the same again is there once.
            record.keep([Self.entry(1, .sameText), Self.entry(2, .sameText)], forgetting: [])
            #expect(record.known() == expected)
            var info = stat()
            #expect(stat(folder.appendingPathComponent(ContentRecord.fileName).path, &info) == 0 && info.st_mode & 0o777 == 0o600)
            #expect(info.st_size == ContentRecord.mark.count + 3 * 33)
        }
    }

    @Test("Adds to what another copy of the app wrote meanwhile")
    func addsToAnother() throws {
        try Self.inFolder { folder in
            let (one, other) = (ContentRecord(store: SiteStore(folder: folder)), ContentRecord(store: SiteStore(folder: folder)))
            #expect(one.known().isEmpty && other.known().isEmpty)
            one.keep([Self.entry(1)], forgetting: [])
            other.keep([Self.entry(2)], forgetting: [])
            #expect(Self.numbers(other) == [1, 2] && Self.numbers(ContentRecord(store: SiteStore(folder: folder))) == [1, 2])
        }
    }

    @Test("Does not take for known what another copy of the app let go of, and does not bring it back")
    func seesWhatAnotherLetGo() throws {
        try Self.inFolder { folder in
            let (one, other) = (ContentRecord(store: SiteStore(folder: folder)), ContentRecord(store: SiteStore(folder: folder)))
            one.keep([Self.entry(1), Self.entry(2)], forgetting: [])
            #expect(Self.numbers(other) == [1, 2])
            one.keep([], forgetting: [Self.entry(1).hash])
            #expect(Self.numbers(other) == [2])
            other.keep([Self.entry(3)], forgetting: [])
            #expect(Self.numbers(one) == [2, 3] && Self.numbers(other) == [2, 3])
        }
    }

    @Test("Lets go of something though it cannot be written: it does not come back, now or the next time", arguments: [true, false])
    func letsGoWithoutWriting(isBusy: Bool) throws {
        try Self.inFolder { folder in
            let store = SiteStore(folder: folder)
            let record = ContentRecord(store: store)
            record.keep([Self.entry(1), Self.entry(2)], forgetting: [])
            // The lock of the folder is taken, or nothing can be made in it.
            let lock = isBusy ? try store.takeLock() : -1
            chmod(folder.path, isBusy ? 0o700 : 0o500)
            record.keep([Self.entry(3)], forgetting: [Self.entry(1).hash])
            #expect(Self.numbers(record) == (isBusy ? [3] : [2, 3]))
            if isBusy {
                // What it cannot say right it does not say: it is read again.
                #expect(ContentRecord(store: store).known().isEmpty)
                close(lock)
            }
            chmod(folder.path, 0o700)
            record.keep([Self.entry(4)], forgetting: [])
            #expect(Self.numbers(record) == (isBusy ? [3, 4] : [2, 3, 4]))
            #expect(Self.numbers(ContentRecord(store: store)) == (isBusy ? [3, 4] : [2, 3, 4]))
            // Found the same again, it is known again.
            record.keep([Self.entry(1)], forgetting: [])
            #expect(Self.numbers(ContentRecord(store: store)).contains(1))
        }
    }

    @Test("Writes a hash as its 32 bytes and reads it back")
    func encodes() {
        let bytes = Array(UInt8(0)..<32)
        let hash = ContentRecord.hash(bytes)
        #expect(hash == .init(0x0001_0203_0405_0607, 0x0809_0A0B_0C0D_0E0F, 0x1011_1213_1415_1617, 0x1819_1A1B_1C1D_1E1F))
        let file = ContentRecord.encode([.init(hash: hash, kind: .sameText)])
        #expect(file == ContentRecord.mark + bytes + [1])
        #expect(ContentRecord.decode(file) == [.init(hash: hash, kind: .sameText)] && ContentRecord.decode(ContentRecord.mark) == [])
    }

    @Test("Counts for nothing a file that is not whole or is of something else, and writes over it")
    func ignoresBrokenFiles() throws {
        let good = ContentRecord.encode([Self.entry(1), Self.entry(2)])
        var kind = good
        kind[kind.count - 1] = 2
        var mark = good
        mark[0] ^= 1
        var broken: [[UInt8]] = [[], [0], kind, mark, good + [0], Array("{}".utf8), Fixtures.randomBytes(1_000)]
        broken += (1..<33).map { Array(good.dropLast($0)) }
        for bytes in broken {
            #expect(ContentRecord.decode(bytes) == nil)
        }
        try Self.inFolder { folder in
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let file = folder.appendingPathComponent(ContentRecord.fileName)
            for bytes in [kind, Array(good.dropLast(5))] {
                try Data(bytes).write(to: file)
                let record = ContentRecord(store: SiteStore(folder: folder))
                #expect(record.known().isEmpty)
                record.keep([Self.entry(7)], forgetting: [])
                #expect(Self.numbers(ContentRecord(store: SiteStore(folder: folder))) == [7])
            }
            // One that others may write says nothing either.
            chmod(file.path, 0o666)
            #expect(ContentRecord(store: SiteStore(folder: folder)).known().isEmpty)
        }
    }

    @Test("Keeps no more files than it can, and lets go first of those found the same longest ago")
    func keepsTheLast() throws {
        try Self.inFolder { folder in
            let record = ContentRecord(store: SiteStore(folder: folder))
            let most = UInt64(ContentRecord.mostFiles)
            record.keep((1...most).map { Self.entry($0) }, forgetting: [])
            #expect(record.known().count == ContentRecord.mostFiles)
            // The first one is found the same again, so the second is the oldest.
            record.keep([Self.entry(1), Self.entry(most + 1)], forgetting: [])
            let known = ContentRecord(store: SiteStore(folder: folder)).known()
            #expect(known.count == ContentRecord.mostFiles)
            #expect(known[Self.entry(1).hash] != nil && known[Self.entry(2).hash] == nil && known[Self.entry(3).hash] != nil)
        }
    }

    @Test("Remembers while it lives what it cannot write, or has nowhere to write")
    func remembersWithoutADisk() throws {
        let nowhere = ContentRecord(store: nil)
        nowhere.keep([Self.entry(1)], forgetting: [])
        #expect(Self.numbers(nowhere) == [1])
        let refused = ContentRecord(store: SiteStore(folder: URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)/app")))
        refused.keep([Self.entry(1), Self.entry(2)], forgetting: [])
        refused.keep([], forgetting: [Self.entry(1).hash])
        #expect(Self.numbers(refused) == [2])
    }
}
