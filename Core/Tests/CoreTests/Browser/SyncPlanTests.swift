// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Browser
@testable import Core

@Suite("Plan of a synchronization")
struct SyncPlanTests {
    private static let old: ComparisonBuilder.Facts = (10, 1_000)
    private static let new: ComparisonBuilder.Facts = (20, 2_000)

    private static func text(_ path: RelativePath) -> String {
        path.components.map { String(decoding: $0.bytes, as: UTF8.self) }.joined(separator: "/")
    }

    // A plan with everything that can be marked, but for some rows.
    private static func plan(_ comparison: FolderComparison, _ direction: SyncDirection, without: [Int] = []) -> SyncPlan {
        var marks = SyncMarks(comparison, direction)
        for id in comparison.differences.indices {
            marks.set(id, true)
        }
        for id in without {
            marks.set(id, false)
        }
        return SyncPlan(marks, at: .somewhere)
    }

    @Test("Writes with the names the destination has in the folders that are there, and those of the source in what is new")
    func usesTheNamesOfEachSide() {
        var builder = ComparisonBuilder()
        builder.add("cancio\u{301}n|canci\u{F3}n/a\u{301}|\u{E1}", .size, here: Self.new, there: Self.old)
        builder.add("cancio\u{301}n|canci\u{F3}n/new/", .onlyLocal)
        builder.add("cancio\u{301}n|canci\u{F3}n/new/o\u{301}", .onlyLocal, here: Self.new)
        builder.add("cancio\u{301}n|canci\u{F3}n/old", .onlyRemote, there: Self.old)
        let comparison = builder.comparison

        let up = Self.plan(comparison, .upload)
        #expect(up.direction == .upload)
        #expect(up.folders.map { [$0.source, $0.destination].map(Self.text) } == [["cancio\u{301}n/new", "canci\u{F3}n/new"]])
        #expect(up.folders[0].destination.components[0].bytes == Array("canci\u{F3}n".utf8))
        #expect(up.copies == [
            .init(
                source: Self.path("cancio\u{301}n", "a\u{301}"), destination: Self.path("canci\u{F3}n", "\u{E1}"),
                from: .init(kind: .file, size: 20, modified: 2_000), replacing: .init(kind: .file, size: 10, modified: 1_000)
            ),
            .init(
                source: Self.path("cancio\u{301}n", "new", "o\u{301}"), destination: Self.path("canci\u{F3}n", "new", "o\u{301}"),
                from: .init(kind: .file, size: 20, modified: 2_000), replacing: nil
            ),
        ])
        #expect(up.deletions == [
            .init(
                destination: Self.path("canci\u{F3}n", "old"), absentInSource: Self.path("cancio\u{301}n", "old"), shared: 1,
                facts: .init(kind: .file, size: 10, modified: 1_000), isFolder: false, inside: 0
            ),
        ])

        let down = Self.plan(comparison, .download)
        #expect(down.copies.map(\.destination) == [Self.path("cancio\u{301}n", "a\u{301}"), Self.path("cancio\u{301}n", "old")])
        #expect(down.copies.map(\.source) == [Self.path("canci\u{F3}n", "\u{E1}"), Self.path("canci\u{F3}n", "old")])
        #expect(down.deletions.map(\.destination) == [Self.path("cancio\u{301}n", "new", "o\u{301}"), Self.path("cancio\u{301}n", "new")])
        #expect(down.deletions.map(\.absentInSource) == [Self.path("canci\u{F3}n", "new", "o\u{301}"), Self.path("canci\u{F3}n", "new")])
        #expect(down.deletions.map(\.shared) == [1, 1])
        #expect(down.deletions.map(\.inside) == [0, 1])
    }

    private static func path(_ names: String...) -> RelativePath {
        RelativePath(names.map { FileName(Array($0.utf8))! })
    }

    @Test("Makes only the folders that lead to something marked, the outer ones first, and the empty ones that are marked")
    func makesOnlyWhatIsNeeded() {
        var builder = ComparisonBuilder()
        builder.add("a/", .onlyLocal)
        builder.add("a/b/", .onlyLocal)
        builder.add("a/b/file", .onlyLocal, here: Self.new)
        builder.add("a/c/", .onlyLocal)
        builder.add("a/c/file", .onlyLocal, here: Self.new)
        builder.add("a/empty/", .onlyLocal)
        builder.add("a/other/", .onlyLocal)
        builder.add("a/other/link", .link, here: Self.new, kind: .link)
        builder.add("empty/", .onlyLocal)
        let comparison = builder.comparison

        #expect(Self.plan(comparison, .upload).folders.map { Self.text($0.destination) } == ["a", "a/b", "a/c", "a/empty", "empty"])
        let some = Self.plan(comparison, .upload, without: [4, 5, 8])
        #expect(some.folders.map { Self.text($0.destination) } == ["a", "a/b"])
        #expect(some.copies.map { Self.text($0.destination) } == ["a/b/file"])
        #expect(Self.plan(comparison, .upload, without: Array(0..<9)).isEmpty)
    }

    @Test("Deletes what is inside a folder before it, and counts it")
    func deletesInsideOut() {
        var builder = ComparisonBuilder()
        builder.add("old/", .onlyRemote)
        builder.add("old/a", .onlyRemote, there: Self.old)
        builder.add("old/in/", .onlyRemote)
        builder.add("old/in/b", .onlyRemote, there: Self.old)
        builder.add("old/z", .onlyRemote, there: Self.old)
        let deletions = Self.plan(builder.comparison, .upload).deletions
        #expect(deletions.map { Self.text($0.destination) } == ["old/z", "old/in/b", "old/in", "old/a", "old"])
        #expect(deletions.map(\.inside) == [0, 0, 1, 0, 4])
        #expect(deletions.map(\.isFolder) == [false, false, true, false, true])
        #expect(deletions.allSatisfy { $0.shared == 0 })
    }

    @Test("Never deletes a folder with something inside that is not marked, was not read, is a link or cannot be told apart", arguments: [
        "unmarked", "unread", "link", "unknown",
    ])
    func keepsFoldersWithSomethingElse(_ what: String) {
        var builder = ComparisonBuilder()
        builder.add("old/", .onlyRemote)
        builder.add("old/a", .onlyRemote, there: Self.old)
        builder.add("old/in/", .onlyRemote)
        builder.add("old/in/b", .onlyRemote, there: Self.old)
        builder.add("old/in/whole/", .onlyRemote)
        switch what {
        case "unmarked": builder.add("old/in/x", .onlyRemote, there: Self.old)
        case "unread": builder.add("old/in/x", .unread(.remote, .hidden), there: Self.old, kind: .directory)
        case "link": builder.add("old/in/x", .link, there: Self.old, kind: .link)
        default: builder.add("old/in/x", .onlyRemote, there: (nil, 5))
        }
        let deletions = Self.plan(builder.comparison, .upload, without: what == "unmarked" ? [5] : []).deletions
        #expect(deletions.map { Self.text($0.destination) } == ["old/in/whole", "old/in/b", "old/a"])
    }

    @Test("Has nothing of what is not marked")
    func leavesTheRest() {
        var builder = ComparisonBuilder()
        builder.add("changed", .size, here: Self.old, there: Self.new)
        builder.add("new", .onlyLocal, here: Self.old)
        builder.add("old", .onlyRemote, there: Self.old)
        let comparison = builder.comparison
        let plan = SyncPlan(SyncMarks(comparison, .upload), at: .somewhere)
        #expect(plan.copies.map { Self.text($0.destination) } == ["new"])
        #expect(plan.folders.isEmpty && plan.deletions.isEmpty && plan.dates.isEmpty)
        #expect(!plan.isEmpty)
    }

    @Test("Sets the date of the source on the files that differ only in it, and on nothing else")
    func setsDates() {
        var builder = ComparisonBuilder()
        builder.add("d|D/a|A", .date, here: (10, 2_000), there: Self.old)
        builder.add("size", .size, here: Self.new, there: Self.old)
        builder.add("new", .onlyLocal, here: Self.old)
        builder.add("unknown", .unknown, here: (10, nil), there: Self.old)
        let comparison = builder.comparison
        let up = SyncPlan(settingDatesOf: comparison.differences, in: comparison, at: .somewhere, .upload)
        #expect(up.dates == [.init(destination: Self.path("D", "A"), facts: .init(kind: .file, size: 10, modified: 1_000), modified: 2_000)])
        #expect(up.folders.isEmpty && up.copies.isEmpty && up.deletions.isEmpty)
        #expect(!up.isEmpty)
        let down = SyncPlan(settingDatesOf: comparison.differences, in: comparison, at: .somewhere, .download)
        #expect(down.dates == [.init(destination: Self.path("d", "a"), facts: .init(kind: .file, size: 10, modified: 2_000), modified: 1_000)])
    }
}
