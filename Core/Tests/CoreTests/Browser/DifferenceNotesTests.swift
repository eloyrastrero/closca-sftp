// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

@Suite("What a comparison says of a difference")
struct DifferenceNotesTests {
    private static let hidden = FileName(Array("a\u{202E}b".utf8))!
    private static let notText = FileName([0x66, 0xff])!

    private static func file(_ name: FileName, size: UInt64 = 1, date: UInt32 = 5, kind: FileItem.Kind = .file) -> ComparedFile {
        ComparedFile(name: name, kind: kind, size: size, modified: date)
    }

    private static func file(_ name: String, size: UInt64 = 1, date: UInt32 = 5) -> ComparedFile {
        file(FileName(Array(name.utf8))!, size: size, date: date)
    }

    private static func difference(
        _ finding: FolderDifference.Finding, _ local: ComparedFile?, _ remote: ComparedFile?, in parent: Int = 0
    ) -> FolderDifference {
        FolderDifference(id: 0, parent: parent, local: local, remote: remote, finding: finding, folder: nil)
    }

    @Test("Says that the size is the same when only the date is another")
    func saysTheSameSize() {
        #expect(Self.difference(.date, Self.file("a", date: 6), Self.file("a")).notes(.upload) == [.sameSize])
        #expect(Self.difference(.size, Self.file("a", size: 2, date: 6), Self.file("a")).notes(.upload) == [])
        #expect(Self.difference(.unknown, Self.file("a"), Self.file("a")).notes(.upload) == [])
    }

    @Test("Says which side has the later date when it is the one that would be written")
    func saysTheNewer() {
        let there = Self.difference(.date, Self.file("a"), Self.file("a", date: 6))
        #expect(there.notes(.upload) == [.newer(.remote), .sameSize])
        #expect(there.notes(.download) == [.sameSize])
        let here = Self.difference(.size, Self.file("a", date: 6), Self.file("a", size: 2))
        #expect(here.notes(.download) == [.newer(.local)])
        #expect(here.notes(.upload) == [])
    }

    @Test("Says why a name cannot be copied, only of what would be")
    func saysTheRefusal() {
        #expect(Self.difference(.onlyRemote, nil, Self.file(Self.notText)).notes(.download) == [.refused(.notAllowedOnMac)])
        #expect(Self.difference(.onlyRemote, nil, Self.file(Self.notText)).notes(.upload) == [])
        #expect(Self.difference(.onlyLocal, Self.file(Self.hidden), nil).notes(.upload) == [.refused(.suspiciousName)])
        #expect(Self.difference(.onlyLocal, Self.file(Self.hidden), nil).notes(.download) == [])
        #expect(Self.difference(.size, Self.file(Self.hidden), Self.file(Self.hidden, size: 2)).notes(.upload) == [.refused(.suspiciousName)])
        let link = Self.file(Self.hidden, kind: .link)
        #expect(Self.difference(.link, link, link).notes(.upload) == [])
        #expect(Self.difference(.link, link, link).notes(.download) == [])
    }

    @Test("Shows the path of a difference by its names on this Mac, or by those of the server if it is only there")
    func showsPaths() {
        let accent = (here: FileName(Array("cancio\u{301}n".utf8))!, there: FileName(Array("canci\u{F3}n".utf8))!)
        let comparison = FolderComparison(
            folders: [ComparedFolder(parent: nil, local: nil, remote: nil), ComparedFolder(parent: 0, local: accent.here, remote: accent.there)],
            differences: [], sameFiles: 0, filesSeen: 0, foldersSeen: 0, excluded: 0
        )
        let both = comparison.shownPath(of: Self.difference(.otherCase, Self.file("Readme"), Self.file("README"), in: 1))
        #expect(both.folders.map { Array($0.utf8) } == [accent.here.bytes])
        #expect(both.name == "Readme")
        let there = comparison.shownPath(of: Self.difference(.onlyRemote, nil, Self.file("README"), in: 1))
        #expect(there.folders.map { Array($0.utf8) } == [accent.there.bytes])
        #expect(there.name == "README")
        let top = comparison.shownPath(of: Self.difference(.onlyRemote, nil, Self.file(Self.hidden)))
        #expect(top.folders == [])
        #expect(top.name == "a⟨202E⟩b")
    }
}
