// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

@Suite("Files of a comparison whose contents are read", .timeLimit(.minutes(10)), .onOwnThreads)
struct ContentSelectionTests {
    private static func files(_ name: String, _ size: UInt64, _ parent: Int, _ finding: FolderDifference.Finding, id: Int) -> FolderDifference {
        let file = { ComparedFile(name: Fixtures.name(name), kind: .file, size: size, modified: $0) }
        return FolderDifference(id: id, parent: parent, local: file(1), remote: file(finding == .date ? 2 : 1), finding: finding, folder: nil)
    }

    // By path: a? b(date) c? d(size) e? f? g(date) h?, where ? looks the same.
    private static let comparison = FolderComparison(
        folders: [ComparedFolder(parent: nil, local: nil, remote: nil)],
        differences: [files("b", 10, 0, .date, id: 0), files("d", 1_000, 0, .size, id: 1), files("g", 20, 0, .date, id: 2)],
        sameFiles: 9, filesSeen: 12, foldersSeen: 1, excluded: 2,
        unchecked: [
            files("a", 1, 0, .unchecked, id: 0), files("c", 2, 0, .unchecked, id: 1), files("e", 3, 0, .unchecked, id: 2),
            files("f", 4, 0, .unchecked, id: 2), files("h", .max, 0, .unchecked, id: 3),
        ]
    )

    private static func names(_ files: [FolderDifference]) -> String {
        files.map { "\($0.id)\(String(decoding: $0.local!.name.bytes, as: UTF8.self)):\($0.finding)" }.joined(separator: " ")
    }

    @Test("Chooses the files with another date, and those that look the same only if asked for")
    func chooses() {
        let dates = ContentSelection(Self.comparison, includingSame: false)
        #expect(dates.count == 2 && dates.total.files == 2 && dates.total.bytes == 30)
        #expect((0..<2).map { dates[$0].id } == [0, 2])
        let all = ContentSelection(Self.comparison, includingSame: true)
        #expect(all.count == 7 && all.total.bytes == .max)
        #expect(Self.names((2..<7).map { all[$0] }) == "0a:unchecked 1c:unchecked 2e:unchecked 2f:unchecked 3h:unchecked")
        let rows = ComparisonRows(Self.comparison)
        #expect(rows.dates == dates.total)
        #expect(rows.same.files == 5 && rows.same.bytes == .max)
        #expect(rows.count(.all, .upload) == 3)
    }

    @Test("Takes out the identical files, puts those that only looked the same where their path goes, and leaves the rest as they were")
    func applies() {
        let selection = ContentSelection(Self.comparison, includingSame: true)
        // b and e identical, g different, a, f and h different; nothing is known of c.
        let result = selection.applying(.init(identical: [0, 4], different: [1, 2, 5, 6]))
        #expect(Self.names(result.differences) == "0a:content 1d:size 2f:content 3g:date 4h:content")
        #expect(Self.names(result.identical) == "0b:date")
        #expect(result.identicalSame == 1)
        #expect(Self.names(result.unchecked) == "1c:unchecked")
        #expect(result.sameFiles == 5)
        #expect(result.filesSeen == 12 && result.foldersSeen == 1 && result.excluded == 2 && result.folders == Self.comparison.folders)

        // Read again: g is identical now, and so is c.
        let again = ContentSelection(result, includingSame: true)
        #expect(Self.names((0..<again.count).map { again[$0] }) == "3g:date 1c:unchecked")
        let last = again.applying(.init(identical: [0, 1]))
        #expect(Self.names(last.differences) == "0a:content 1d:size 2f:content 3h:content")
        #expect(Self.names(last.identical) == "0b:date 1g:date")
        #expect(last.identicalSame == 2 && last.unchecked.isEmpty && last.sameFiles == 4)
    }

    @Test("Puts a file read the second time where its path goes, after the first one took out what went before it")
    func appliesTwice() {
        // b identical: what is left without reading has one difference fewer before it.
        let result = ContentSelection(Self.comparison, includingSame: true).applying(.init(identical: [0]))
        #expect(Self.names(result.differences) == "0d:size 1g:date")
        #expect(Self.names(result.unchecked) == "0a:unchecked 0c:unchecked 1e:unchecked 1f:unchecked 2h:unchecked")
        // Now g, a, c, e, f and h: c is different.
        let last = ContentSelection(result, includingSame: true).applying(.init(different: [2]))
        #expect(Self.names(last.differences) == "0c:content 1d:size 2g:date")
    }

    @Test("Changes nothing when nothing was found")
    func appliesNothing() {
        #expect(ContentSelection(Self.comparison, includingSame: true).applying(.init()) == Self.comparison)
        #expect(ContentSelection(Self.comparison, includingSame: false).applying(.init()) == Self.comparison)
    }

    @Test("Reads each file from its folder on each side as that side writes it, and goes through no link of this Mac")
    func reads() throws {
        let folder = try Fixtures.folder("selection")
        defer { try? FileManager.default.removeItem(at: folder) }
        let server = MemorySFTPServer()
        for name in ["real", "real/in", "linked"] {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(name), withIntermediateDirectories: false)
        }
        for path in ["/r", "/r/REAL", "/r/REAL/in", "/r/linked", "/r/gone"] {
            server.put(.folder, at: path)
        }
        func put(_ name: String, there: String, _ here: [UInt8]? = [1, 2]) throws {
            server.put(.file(.init(data: [1, 2], modified: 2)), at: "/r/" + there)
            if let here {
                try Data(here).write(to: folder.appendingPathComponent(name))
                try Fixtures.setModified(folder.appendingPathComponent(name), 1)
            }
        }
        try put("top", there: "top")
        try put("real/in/a", there: "REAL/in/a")
        try put("real/in/b", there: "REAL/in/b", [1, 3])
        try put("linked/a", there: "linked/a")
        try put("gone/a", there: "gone/a", nil)
        // The folder it was gives its place to a link to it.
        try FileManager.default.moveItem(at: folder.appendingPathComponent("linked"), to: folder.appendingPathComponent("moved"))
        symlink("moved", folder.appendingPathComponent("linked").path)
        let name = Fixtures.name
        let comparison = FolderComparison(
            folders: [
                ComparedFolder(parent: nil, local: nil, remote: nil), ComparedFolder(parent: 0, local: name("real"), remote: name("REAL")),
                ComparedFolder(parent: 1, local: name("in"), remote: name("in")), ComparedFolder(parent: 0, local: name("linked"), remote: name("linked")),
                ComparedFolder(parent: 0, local: name("gone"), remote: name("gone")),
            ],
            differences: [
                Self.files("a", 2, 2, .date, id: 0), Self.files("b", 2, 2, .date, id: 1), Self.files("a", 2, 3, .date, id: 2),
                Self.files("a", 2, 4, .date, id: 3), Self.files("top", 2, 0, .date, id: 4),
            ],
            sameFiles: 0, filesSeen: 5, foldersSeen: 5, excluded: 0
        )
        let session = try SFTPSession(transport: server.transport())
        defer { session.close() }
        let place = try SyncPlace(server: .named("server"), hostKey: .usual, remote: SyncBench.remote, local: SyncBench.path(folder), session: session, giveUp: { false })
        let resolving = server.requestsNotOfReading.count
        var files = 0
        var bytes: UInt64 = 0
        let (findings, outcome) = try ContentSelection(comparison, includingSame: false).read(at: place, session: session, stop: StopFlag()) {
            files += $0
            bytes += $1
        }
        #expect(findings.identical == [0, 4] && findings.different == [1])
        #expect(outcome == .init(identical: 2, different: 1, changed: 2))
        #expect(files == 5 && bytes == 10)
        #expect(server.requestsNotOfReading.count == resolving)
    }

    @Test("Counts what could not be read, with why the first one failed, and says nothing of it")
    func countsFailures() throws {
        let folder = try Fixtures.folder("selection")
        defer { try? FileManager.default.removeItem(at: folder) }
        let server = MemorySFTPServer()
        server.put(.folder, at: "/r")
        for name in ["b", "g"] {
            try Data([1]).write(to: folder.appendingPathComponent(name))
            try Fixtures.setModified(folder.appendingPathComponent(name), 1)
        }
        server.answers = { request, _ in if case .linkStat(_, let path) = request { .status(path.last == 0x62 ? 3 : 4) } else { nil } }
        let session = try SFTPSession(transport: server.transport())
        defer { session.close() }
        let comparison = FolderComparison(
            folders: Self.comparison.folders, differences: [Self.files("b", 1, 0, .date, id: 0), Self.files("g", 1, 0, .date, id: 1)],
            sameFiles: 0, filesSeen: 2, foldersSeen: 1, excluded: 0
        )
        let (findings, outcome) = try ContentSelection(comparison, includingSame: false).read(
            at: SyncPlace(server: .named("server"), hostKey: .usual, remote: SyncBench.remote, local: SyncBench.path(folder), session: session, giveUp: { false }), session: session, stop: StopFlag()
        ) { _, _ in }
        #expect(findings.identical.isEmpty && findings.different.isEmpty)
        #expect(outcome == .init(failed: 2, failure: .failed(.browse(.accessDenied))))
    }
}
