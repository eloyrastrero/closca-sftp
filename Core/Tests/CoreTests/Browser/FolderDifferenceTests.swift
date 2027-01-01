// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

private func name(_ text: String) -> FileName {
    FileName(Array(text.utf8))!
}

@Suite("Differences between two folders")
struct FolderDifferenceTests {
    private static func file(_ size: UInt64?, _ modified: UInt32?, _ text: String = "a") -> ComparedFile {
        ComparedFile(name: name(text), kind: .file, size: size, modified: modified)
    }

    private static func difference(_ finding: FolderDifference.Finding, _ local: ComparedFile?, _ remote: ComparedFile?) -> FolderDifference {
        FolderDifference(id: 0, parent: 0, local: local, remote: remote, finding: finding, folder: nil)
    }

    @Test("Compares two files by size and then by date, and says when something is not known", arguments: [
        (1, 5, 1, 5, nil), (1, 5, 2, 5, .size), (1, 5, 2, 6, .size), (1, 5, 1, 6, .date), (1, nil, 2, 6, .size), (1, nil, 2, nil, .size),
        (1, nil, 1, 5, .unknown), (1, 5, 1, nil, .unknown), (nil, 5, 1, 5, .unknown), (1, 5, nil, 5, .unknown), (nil, nil, nil, nil, .unknown),
        (nil, 5, nil, 6, .unknown),
    ] as [(UInt64?, UInt32?, UInt64?, UInt32?, FolderDifference.Finding?)])
    func comparesFiles(size: UInt64?, date: UInt32?, otherSize: UInt64?, otherDate: UInt32?, finding: FolderDifference.Finding?) {
        #expect(FolderDifference.finding(local: Self.file(size, date), remote: Self.file(otherSize, otherDate)) == finding)
    }

    @Test("Tells what each difference means in each direction", arguments: [
        (.onlyLocal, .new, .extra), (.onlyRemote, .extra, .new), (.size, .changed, .changed), (.date, .changed, .changed),
        (.content, .changed, .changed), (.unchecked, .notCompared, .notCompared), (.unknown, .changed, .changed), (.otherKind, .notCompared, .notCompared), (.otherCase, .notCompared, .notCompared),
        (.clashes, .notCompared, .notCompared), (.link, .notCompared, .notCompared), (.special, .notCompared, .notCompared),
        (.unread(.local, .hidden), .notCompared, .notCompared), (.unread(.remote, .tooDeep), .notCompared, .notCompared),
    ] as [(FolderDifference.Finding, SyncMeaning, SyncMeaning)])
    func tellsMeanings(finding: FolderDifference.Finding, upload: SyncMeaning, download: SyncMeaning) {
        let difference = Self.difference(finding, Self.file(1, 1), Self.file(1, 2))
        #expect(difference.meaning(.upload) == upload)
        #expect(difference.meaning(.download) == download)
    }

    @Test("Says that the side that would be written is newer only when both dates are known")
    func tellsTheNewer() {
        let newerThere = Self.difference(.date, Self.file(1, 5), Self.file(1, 6))
        #expect(newerThere.isNewerAtDestination(.upload))
        #expect(!newerThere.isNewerAtDestination(.download))
        #expect(newerThere.newerSide == .remote)
        let newerHere = Self.difference(.size, Self.file(1, 6), Self.file(2, 5))
        #expect(!newerHere.isNewerAtDestination(.upload))
        #expect(newerHere.isNewerAtDestination(.download))
        #expect(newerHere.newerSide == .local)
        let sameDate = Self.difference(.size, Self.file(1, 5), Self.file(2, 5))
        let noDate = Self.difference(.size, Self.file(1, nil), Self.file(2, 5))
        let notKnown = Self.difference(.unknown, Self.file(nil, 5), Self.file(2, 6))
        for difference in [sameDate, noDate, notKnown] {
            #expect(!difference.isNewerAtDestination(.upload))
            #expect(!difference.isNewerAtDestination(.download))
            #expect(difference.newerSide == nil)
        }
    }

    @Test("Says why a name cannot be copied, by the side it would be copied from")
    func tellsRefusals() throws {
        let broken = ComparedFile(name: try #require(FileName([0x61, 0xFF])), kind: .file)
        let plain = Self.file(1, 1)
        let suspicious = Self.file(1, 1, "a\u{202E}b")
        #expect(Self.difference(.onlyRemote, nil, broken).refusal(.download) == .notAllowedOnMac)
        #expect(Self.difference(.onlyRemote, nil, broken).refusal(.upload) == nil)
        #expect(Self.difference(.onlyRemote, nil, Self.file(1, 1, String(repeating: "a", count: 256))).refusal(.download) == .notAllowedOnMac)
        #expect(Self.difference(.onlyRemote, nil, suspicious).refusal(.download) == .suspiciousName)
        #expect(Self.difference(.onlyLocal, suspicious, nil).refusal(.upload) == .suspiciousName)
        #expect(Self.difference(.onlyLocal, suspicious, nil).refusal(.download) == nil)
        #expect(Self.difference(.size, plain, plain).refusal(.upload) == nil)
        #expect(Self.difference(.size, plain, plain).refusal(.download) == nil)
    }

    @Test("Gives the path of a difference as each side writes it, and none where it is not")
    func givesPaths() {
        let folders = [
            ComparedFolder(parent: nil, local: nil, remote: nil),
            ComparedFolder(parent: 0, local: name("e\u{301}"), remote: name("\u{E9}")),
            ComparedFolder(parent: 1, local: name("new"), remote: nil),
        ]
        let differences = [
            FolderDifference(id: 0, parent: 1, local: Self.file(1, 1), remote: Self.file(2, 1), finding: .size, folder: nil),
            FolderDifference(id: 1, parent: 2, local: Self.file(1, 1), remote: Self.file(1, 1), finding: .onlyLocal, folder: nil),
            FolderDifference(id: 2, parent: 0, local: nil, remote: Self.file(1, 1), finding: .onlyRemote, folder: nil),
        ]
        let result = FolderComparison(folders: folders, differences: differences, sameFiles: 0, filesSeen: 0, foldersSeen: 0, excluded: 0)
        #expect(result.path(of: differences[0], on: .local) == RelativePath([name("e\u{301}"), name("a")]))
        #expect(result.path(of: differences[0], on: .remote) == RelativePath([name("\u{E9}"), name("a")]))
        #expect(result.path(of: differences[1], on: .local) == RelativePath([name("e\u{301}"), name("new"), name("a")]))
        #expect(result.path(of: differences[1], on: .remote) == nil)
        #expect(result.path(of: differences[2], on: .remote) == RelativePath([name("a")]))
        #expect(result.path(of: differences[2], on: .local) == nil)
    }
}
