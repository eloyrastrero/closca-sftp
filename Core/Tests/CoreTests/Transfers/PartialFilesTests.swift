// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

private func name(_ text: String) -> FileName {
    FileName(Array(text.utf8))!
}

private func text(_ name: FileName) -> String {
    String(decoding: name.bytes, as: UTF8.self)
}

@Suite("Partial files: their names and the mark to resume them")
struct PartialFilesTests {
    @Test("Hashes bytes with FNV-1a of 64 bits, the same in every run")
    func hashesWithFNV() {
        #expect(StableHash.fnv1a64([]) == 0xcbf2_9ce4_8422_2325)
        #expect(StableHash.fnv1a64(Array("a".utf8)) == 0xaf63_dc4c_8601_ec8c)
    }

    @Test("Names a local partial file after its file, with .part at the end")
    func namesALocalPartialFile() {
        #expect(text(PartialName.local(for: name("x.zip"))) == "x.zip.part")
    }

    @Test("Gives a local partial file a short name when the long one would pass 255 bytes")
    func shortensALocalName() {
        let long = name(String(repeating: "a", count: 251))
        let short = text(PartialName.local(for: long))
        #expect(short.hasPrefix(".sftp-"))
        #expect(short.hasSuffix(".part"))
        #expect(short.count == 6 + 16 + 5)
        #expect(PartialName.local(for: long) == PartialName.local(for: long))
        #expect(text(PartialName.local(for: name(String(repeating: "a", count: 250)))) == String(repeating: "a", count: 250) + ".part")
    }

    @Test("Gives other names for a local partial file when the first one is taken by something else")
    func givesOtherLocalNames() {
        #expect(text(PartialName.local(for: name("x.zip"), attempt: 0)) == "x.zip.part")
        #expect(text(PartialName.local(for: name("x.zip"), attempt: 1)) == "x.zip.1.part")
        #expect(text(PartialName.local(for: name("x.zip"), attempt: 2)) == "x.zip.2.part")
        let long = name(String(repeating: "a", count: 249))
        let other = text(PartialName.local(for: long, attempt: 1))
        #expect(other.hasPrefix(".sftp-") && other.hasSuffix(".part"))
        #expect(PartialName.local(for: long, attempt: 1) != PartialName.local(for: long, attempt: 2))
    }

    @Test("Names a temporary file on the server hidden, with the mark of the original")
    func namesARemoteTemporaryFile() {
        #expect(text(PartialName.remote(for: name("c.php"), marker: 0xAB)) == ".c.php.00000000000000ab.part")
    }

    @Test("Tells a temporary file of an upload by its name, long or short, and nothing else")
    func tellsTemporaryNames() {
        for original in ["a", "c.php", String(repeating: "b", count: 232), String(repeating: "b", count: 233)] {
            for marker in [0, 0xAB, UInt64.max] {
                #expect(PartialName.isTemporary(PartialName.remote(for: name(original), marker: marker)))
            }
        }
        for other in [
            "x.zip.part", ".x.part", ".x.00000000000000ab", ".x.00000000000000AB.part", ".x.0000000000000ab.part", "x.00000000000000ab.part",
            "..00000000000000ab.part", ".x00000000000000ab.part", ".sftp-00000000000000zz.part", "a.sftp-00000000000000ab.part", ".part",
            ".x.00000000000000ab.parx", "xx.y.00000000000000ab.part", ".xyz00000000000000ab.part",
            ".00000000000000ab.part", "." + String(repeating: "b", count: 233) + ".00000000000000ab.part",
        ] {
            #expect(!PartialName.isTemporary(name(other)), "\(other)")
        }
    }

    @Test("Tells a partial file of a download by its mark, without following a link")
    func tellsMarkedPartials() throws {
        let folder = try Fixtures.folder("marked")
        defer { try? FileManager.default.removeItem(at: folder) }
        func path(_ name: String) -> [UInt8] { Array(folder.appendingPathComponent(name).path.utf8) }
        let mark = ResumeRecord(size: 10, modified: 5, safe: 2).bytes
        for (name, mark) in [("ours.part", mark), ("ours", mark), ("theirs.part", []), ("odd.part", [1, 2])] {
            try Data([1]).write(to: folder.appendingPathComponent(name))
            if !mark.isEmpty {
                #expect(setxattr(folder.appendingPathComponent(name).path, ResumeRecord.attributeName, mark, mark.count, 0, 0) == 0)
            }
        }
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("folder.part"), withIntermediateDirectories: false)
        #expect(setxattr(folder.appendingPathComponent("folder.part").path, ResumeRecord.attributeName, mark, mark.count, 0, 0) == 0)
        symlink("ours.part", folder.appendingPathComponent("link.part").path)
        #expect(PartialName.isMarkedPartial(at: path("ours.part")))
        for other in ["ours", "theirs.part", "odd.part", "folder.part", "link.part", "none.part"] {
            #expect(!PartialName.isMarkedPartial(at: path(other)), "\(other)")
        }
    }

    @Test("Gives a temporary file on the server a short name that still changes with the mark")
    func shortensARemoteName() {
        let long = name(String(repeating: "b", count: 233))
        let first = text(PartialName.remote(for: long, marker: 1))
        #expect(first.hasPrefix(".sftp-") && first.hasSuffix(".part") && first.count == 27)
        #expect(PartialName.remote(for: long, marker: 1) != PartialName.remote(for: long, marker: 2))
        #expect(text(PartialName.remote(for: name(String(repeating: "b", count: 232)), marker: 1)).count == 255)
    }

    @Test("Writes the mark of a partial file as 20 bytes, big-endian, and reads it back")
    func writesTheMark() {
        let record = ResumeRecord(size: 0x1112_1314_1516_1718, modified: 0x0A0B_0C0D, safe: 0x0102_0304_0506_0708)
        #expect(record.bytes == [0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x0A, 0x0B, 0x0C, 0x0D, 1, 2, 3, 4, 5, 6, 7, 8])
        #expect(ResumeRecord(bytes: record.bytes) == record)
    }

    @Test("Refuses a mark that says more is safe than the file has, or than an offset can tell")
    func refusesAnImpossibleMark() {
        #expect(ResumeRecord(bytes: ResumeRecord(size: 10, modified: 1, safe: 10).bytes) != nil)
        #expect(ResumeRecord(bytes: ResumeRecord(size: 10, modified: 1, safe: 11).bytes) == nil)
        #expect(ResumeRecord(bytes: ResumeRecord(size: .max, modified: 1, safe: 1 << 63 - 1).bytes) != nil)
        #expect(ResumeRecord(bytes: ResumeRecord(size: .max, modified: 1, safe: 1 << 63).bytes) == nil)
    }

    @Test("Refuses a mark of 19 or 21 bytes")
    func refusesAMarkOfTheWrongSize() {
        #expect(ResumeRecord(bytes: Array(repeating: 0, count: 19)) == nil)
        #expect(ResumeRecord(bytes: Array(repeating: 0, count: 21)) == nil)
    }
}
