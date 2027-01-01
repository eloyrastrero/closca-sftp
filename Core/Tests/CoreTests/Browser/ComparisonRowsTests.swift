// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import os
import Testing
@testable import Browser
@testable import Core

@Suite("Rows of a comparison", .onOwnThreads)
struct ComparisonRowsTests {
    private static func file(_ name: String, _ size: UInt64? = 1, _ kind: FileItem.Kind = .file) -> ComparedFile {
        ComparedFile(name: Fixtures.name(name), kind: kind, size: size, modified: 1)
    }

    // 0 changed; 1 `new` with 2 a file, 3 a link and 4 a folder with 5 a file; 6 `old`, empty; 7 a folder not read; 8 only there.
    private static let comparison: FolderComparison = {
        func difference(
            _ id: Int, _ parent: Int, _ finding: FolderDifference.Finding, _ local: ComparedFile?, _ remote: ComparedFile?, _ folder: Int? = nil
        ) -> FolderDifference {
            FolderDifference(id: id, parent: parent, local: local, remote: remote, finding: finding, folder: folder)
        }
        return FolderComparison(
            folders: [
                ComparedFolder(parent: nil, local: nil, remote: nil),
                ComparedFolder(parent: 0, local: Fixtures.name("new"), remote: nil),
                ComparedFolder(parent: 1, local: Fixtures.name("in"), remote: nil),
                ComparedFolder(parent: 0, local: nil, remote: Fixtures.name("old")),
            ],
            differences: [
                difference(0, 0, .size, file("a", 1), file("a", 2)),
                difference(1, 0, .onlyLocal, file("new", 64, .directory), nil, 1),
                difference(2, 1, .onlyLocal, file("a", 10), nil),
                difference(3, 1, .link, file("b", 7, .link), nil),
                difference(4, 1, .onlyLocal, file("in", 64, .directory), nil, 2),
                difference(5, 2, .onlyLocal, file("c", .max), nil),
                difference(6, 0, .onlyRemote, nil, file("old", 64, .directory), 3),
                difference(7, 0, .unread(.remote, .hidden), nil, file("shut", 64, .directory)),
                difference(8, 0, .onlyRemote, nil, file("there", nil)),
            ],
            sameFiles: 0, filesSeen: 0, foldersSeen: 0, excluded: 0
        )
    }()

    // The rows as `id:files:bytes[children]`.
    private static func text(_ rows: [ComparisonRow]) -> String {
        rows.map { "\($0.id):\($0.files):\($0.bytes == .max ? "max" : String($0.bytes))" + ($0.children.isEmpty ? "" : "[\(text($0.children))]") }
            .joined(separator: " ")
    }

    @Test("Puts what is inside a folder of one side under it, and gives every other difference by itself")
    func makesATree() {
        let rows = ComparisonRows(Self.comparison)
        for direction in SyncDirection.allCases {
            #expect(Self.text(rows.rows(.all, direction)) == "0:0:0 1:2:max[2:1:10 3:0:0 4:1:max[5:1:max]] 6:0:0 7:0:0 8:1:0")
        }
    }

    @Test("Lets through only what a filter asks for, with a difference by itself when its folder is not let through")
    func filters() {
        let rows = ComparisonRows(Self.comparison)
        #expect(Self.text(rows.rows(.new, .upload)) == "1:2:max[2:1:10 4:1:max[5:1:max]]")
        #expect(Self.text(rows.rows(.extra, .upload)) == "6:0:0 8:1:0")
        #expect(Self.text(rows.rows(.new, .download)) == "6:0:0 8:1:0")
        #expect(Self.text(rows.rows(.extra, .download)) == "1:2:max[2:1:10 4:1:max[5:1:max]]")
        #expect(Self.text(rows.rows(.changed, .upload)) == "0:0:0")
        #expect(Self.text(rows.rows(.notCompared, .upload)) == "3:0:0 7:0:0")
    }

    @Test("Shows the same rows whichever way one side is made like the other")
    func showsTheSameBothWays() {
        let rows = ComparisonRows(Self.comparison)
        for scope in ComparisonScope.allCases {
            let up = rows.rows(scope.filter(.upload), .upload)
            #expect(Self.text(up) == Self.text(rows.rows(scope.filter(.download), .download)))
            #expect(rows.count(scope.filter(.upload), .upload) == rows.count(scope.filter(.download), .download))
        }
        // Each finding is where it says, and only there.
        #expect(Self.text(rows.rows(ComparisonScope.onlyLocal.filter(.upload), .upload)) == Self.text(rows.rows(.new, .upload)))
        #expect(Self.text(rows.rows(ComparisonScope.onlyRemote.filter(.upload), .upload)) == Self.text(rows.rows(.extra, .upload)))
        #expect(Self.text(rows.rows(ComparisonScope.different.filter(.upload), .upload)) == "0:0:0")
        #expect(Set(ComparisonScope.allCases.map { $0.filter(.download) }).count == ComparisonFilter.allCases.count)
    }

    @Test("Counts files, empty folders and what is not compared, and no folder with something inside")
    func counts() {
        let rows = ComparisonRows(Self.comparison)
        let counts = { direction in ComparisonFilter.allCases.map { rows.count($0, direction) } }
        // All, new, changed, extra and not compared.
        #expect(counts(.upload) == [7, 2, 1, 2, 2])
        #expect(counts(.download) == [7, 2, 1, 2, 2])
        let none = ComparisonRows(FolderComparison(
            folders: [ComparedFolder(parent: nil, local: nil, remote: nil)], differences: [], sameFiles: 1, filesSeen: 1, foldersSeen: 1, excluded: 0
        ))
        #expect(none.count(.all, .upload) == 0 && none.rows(.all, .upload).isEmpty)
    }
}
