// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Browser
@testable import Core

@Suite("What the button of a comparison says and when it asks")
struct SyncQuestionTests {
    private static let old: ComparisonBuilder.Facts = (10, 1_000)
    private static let new: ComparisonBuilder.Facts = (20, 2_000)

    // To upload: two new files and an empty new folder; one to replace, one that is newer there; two extra files and an empty folder.
    private static let comparison: FolderComparison = {
        var builder = ComparisonBuilder()
        builder.add("changed", .size, here: new, there: old)
        builder.add("d/newer", .size, here: old, there: new)
        builder.add("empty/", .onlyLocal)
        builder.add("gone/", .onlyRemote)
        builder.add("gone/a\u{202E}", .onlyRemote, there: old)
        builder.add("gone/b", .onlyRemote, there: old)
        builder.add("hollow/", .onlyRemote)
        builder.add("in/", .onlyLocal)
        builder.add("in/a", .onlyLocal, here: old)
        builder.add("in/b", .onlyLocal, here: old)
        return builder.comparison
    }()

    struct Case: Sendable {
        var direction = SyncDirection.upload
        let marked: [Int]
        let actions: [SyncAction]
        var deleted: [String] = []
        var newer: [String] = []
        var confirmation: SyncQuestion.Confirmation?
    }

    @Test("Says each thing it does with how many, and asks only about what is deleted and what is newer there", arguments: [
        Case(marked: [], actions: []),
        Case(marked: [2, 7], actions: [.add(3)]),
        Case(marked: [2], actions: [.add(1)]),
        Case(marked: [0], actions: [.replace(1)]),
        Case(marked: [0, 7], actions: [.add(2), .replace(1)]),
        Case(marked: [0, 1], actions: [.replace(2)], newer: ["d/newer"], confirmation: .replace),
        Case(marked: [1, 2], actions: [.add(1), .replace(1)], newer: ["d/newer"], confirmation: .replace),
        Case(marked: [2, 5], actions: [.add(1), .delete(1)], deleted: ["gone/b"], confirmation: .copyAndDelete),
        Case(marked: [0, 5], actions: [.replace(1), .delete(1)], deleted: ["gone/b"], confirmation: .copyAndDelete),
        Case(marked: [5], actions: [.delete(1)], deleted: ["gone/b"], confirmation: .delete),
        Case(marked: [3, 6], actions: [.delete(3)], deleted: ["gone/a⟨202E⟩", "gone/b", "hollow"], confirmation: .delete),
        Case(marked: [0, 1, 2, 3, 6, 7], actions: [.add(3), .replace(2), .delete(3)], deleted: ["gone/a⟨202E⟩", "gone/b", "hollow"], newer: ["d/newer"], confirmation: .copyAndDelete),
        Case(direction: .download, marked: [3, 6], actions: [.add(2)]),
        Case(direction: .download, marked: [1], actions: [.replace(1)]),
        Case(direction: .download, marked: [0, 2], actions: [.replace(1), .delete(1)], deleted: ["empty"], newer: ["changed"], confirmation: .copyAndDelete),
        Case(direction: .download, marked: [2], actions: [.delete(1)], deleted: ["empty"], confirmation: .delete),
    ])
    func table(_ test: Case) {
        var marks = SyncMarks(Self.comparison, test.direction)
        marks.set(.all, false)
        test.marked.forEach { marks.set($0, true) }
        #expect(marks.totals.actions == test.actions)
        let question = SyncQuestion(marks)
        #expect((question == nil) == (test.deleted.isEmpty && test.newer.isEmpty))
        #expect(question?.confirmation == test.confirmation)
        #expect(question?.deleted.first ?? [] == test.deleted && question?.newer.first ?? [] == test.newer)
        #expect(question?.deleted.count ?? 0 == test.deleted.count && question?.newer.count ?? 0 == test.newer.count)
        #expect(question.map { $0.direction == test.direction && $0.deleted.more == 0 } != false)
    }

    @Test("Keeps five names of each kind, by path, and counts the rest")
    func keepsFewNames() throws {
        var builder = ComparisonBuilder()
        for index in 0..<8 {
            builder.add("a\(index)", .onlyRemote, there: Self.old)
        }
        for index in 0..<7 {
            builder.add("b\(index)", .date, here: Self.old, there: (10, 2_000))
        }
        var marks = SyncMarks(builder.comparison, .upload)
        marks.set(.all, true)
        let question = try #require(SyncQuestion(marks))
        #expect(question.deleted.first == ["a0", "a1", "a2", "a3", "a4"] && question.deleted.count == 8 && question.deleted.more == 3)
        #expect(question.newer.first == ["b0", "b1", "b2", "b3", "b4"] && question.newer.count == 7 && question.newer.more == 2)
    }

    @Test("Asks nothing with the marks a comparison starts with", arguments: SyncDirection.allCases)
    func asksNothingAtFirst(_ direction: SyncDirection) {
        #expect(SyncQuestion(SyncMarks(Self.comparison, direction)) == nil)
    }
}
