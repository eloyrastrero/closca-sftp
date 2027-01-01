// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

private func name(_ text: String) -> FileName {
    FileName(Array(text.utf8))!
}

@Suite("Exclusion list")
struct ExclusionListTests {
    @Test("Leaves out .git and node_modules until the person says otherwise")
    func startsWithGit() {
        #expect(ExclusionList.standard.text == ".git node_modules")
        #expect(ExclusionList.standard.excludes(name("node_modules"), foldsCase: false))
        #expect(ExclusionList.standard.excludes(name(".git"), foldsCase: false))
        #expect(!ExclusionList.standard.excludes(name(".gitignore"), foldsCase: false))
        #expect(!ExclusionList.standard.excludes(name("x.git"), foldsCase: false))
    }

    @Test("Reads names between spaces and line breaks, and drops what cannot be a name")
    func readsNames() {
        #expect(ExclusionList(typed: "  .git\n*.log\t node_modules  ").text == ".git *.log node_modules")
        #expect(ExclusionList(typed: "a/b . .. /x ok nul\0x").text == "ok")
        #expect(ExclusionList(typed: " \n ").text == "")
        #expect(!ExclusionList(typed: "").excludes(name("a"), foldsCase: true))
    }

    @Test("Takes a folder written with a slash at the end, as in a .gitignore, for its name")
    func takesASlashAtTheEnd() {
        #expect(ExclusionList(typed: "node_modules/ dist// *.log lib*/").text == "node_modules dist *.log lib*")
        #expect(ExclusionList(typed: "node_modules/").excludes(name("node_modules"), foldsCase: false))
        #expect(ExclusionList.problem(typed: "node_modules/ .git") == nil)
    }

    @Test("Takes commas for spaces")
    func takesCommas() {
        let list = ExclusionList(typed: "node_modules, .git,dist , ,*.log")
        #expect(list.text == "node_modules .git dist *.log")
        #expect(["node_modules", ".git", "dist", "a.log"].allSatisfy { list.excludes(name($0), foldsCase: false) })
    }

    @Test("Takes one more name as it is, and leaves out that one and no other", arguments: [
        ("node_modules", ".git node_modules", "node_modules2"), ("Mis fotos, 2026", ".git Mis\\ fotos\\,\\ 2026", "Mis fotos,  2026"),
        ("canci\u{F3}n", ".git canci\u{F3}n", "cancin"), ("Copia de 1.txt", ".git Copia\\ de\\ 1.txt", "Copia de 11.txt"),
        ("a\\", ".git a\\\\", "a"), ("a\\ b", ".git a\\\\\\ b", "a b"),
        (",", ".git \\,", "a,"),
    ])
    func addsAName(added: String, text: String, other: String) throws {
        let list = try #require(ExclusionList(typed: ".git").adding(name(added)))

        #expect(list.text == text)
        #expect(list.excludes(name(added), foldsCase: false) && !list.excludes(name(other), foldsCase: false))
        #expect(list.excludes(name(".git"), foldsCase: false))
        // Edited again, or read from where it was kept, it is the same.
        #expect(ExclusionList(typed: list.text) == list && ExclusionList.problem(typed: list.text) == nil)
        #expect(list.adding(name("x y"))?.excludes(name(added), foldsCase: false) == true)
    }

    @Test("Takes a backslash before a separator or another one for part of the name, and by itself for what it is", arguments: [
        ("My\\ files dist", "My\\ files dist", ["My files", "dist"]), ("a\\b", "a\\\\b", ["a\\b"]), ("a\\", "a\\\\", ["a\\"]),
        ("a\\\\ b", "a\\\\ b", ["a\\", "b"]), ("\\*.log", "\\\\*.log", ["\\x.log"]), ("My\\ *", "My\\ *", ["My files", "My "]),
    ])
    func readsBackslashes(typed: String, text: String, names: [String]) {
        let list = ExclusionList(typed: typed)
        #expect(list.text == text)
        #expect(names.allSatisfy { list.excludes(name($0), foldsCase: false) })
    }

    @Test("Says what cannot be left out as it was typed")
    func saysItAsTyped() {
        #expect(ExclusionList.problem(typed: "ok My\\ files/a") == .notName("My\\ files/a"))
    }

    @Test("Takes a name when it is empty, and none that it could not say or that does not fit")
    func refusesAName() throws {
        #expect(ExclusionList(typed: "").adding(name("dist"))?.text == "dist")
        #expect(ExclusionList.standard.adding(try #require(FileName([0x61, 0xFF]))) == nil)
        #expect(ExclusionList.standard.adding(name("a\u{200B}b")) == nil)
        #expect(ExclusionList.standard.adding(name("*.log")) == nil)
        // A space at either end does not show.
        #expect(["  ", " e ", "a "].allSatisfy { ExclusionList.standard.adding(name($0)) == nil })
        let full = ExclusionList(typed: (0..<100).map { "n\($0)" }.joined(separator: " "))
        #expect(full.adding(name("dist")) == nil)
    }

    @Test("Says what cannot be left out", arguments: [
        ("*/", .notName("*/")), ("**/", .notName("**/")), ("*", nil), ("**", nil), ("\u{200B}node_modules", .notName("\u{200B}node_modules")),
        ("", nil), (" \n ", nil), (".git *.log", nil), ("a build/out b/c", .notName("build/out")), ("/", .notName("/")), ("/x", .notName("/x")),
        ("..", .notName("..")), ("../", .notName("../")), ("ok .", .notName(".")),
        (String(repeating: "a", count: 255), nil), (String(repeating: "a", count: 256), .notName(String(repeating: "a", count: 256))),
        (String(repeating: "a", count: 255) + "/", nil),
        (Array(repeating: "n", count: 100).joined(separator: " "), nil), (Array(repeating: "n", count: 101).joined(separator: " "), .tooMany),
    ] as [(String, ExclusionList.Problem?)])
    func saysWhatIsWrong(text: String, problem: ExclusionList.Problem?) {
        #expect(ExclusionList.problem(typed: text) == problem)
    }

    @Test("Keeps a hundred names at most, of 255 bytes each")
    func boundsTheList() {
        let long = String(repeating: "a", count: 255)
        #expect(ExclusionList(typed: long + " " + long + "a").text == long)
        let many = ExclusionList(typed: (0..<101).map { "n\($0)" }.joined(separator: " "))
        #expect(many.excludes(name("n99"), foldsCase: false))
        #expect(!many.excludes(name("n100"), foldsCase: false))
    }

    @Test("Matches * with any bytes, none included", arguments: [
        ("*.log", "a.log", true), ("*.log", ".log", true), ("*.log", "a.logs", false), ("a*c", "ac", true), ("a*c", "abbc", true),
        ("a*c", "abcd", false), ("*", "anything", true), ("a*b*c", "a1b2b3c", true), ("a**b", "ab", true), ("a", "ab", false),
        ("ab", "a", false), ("a*", "a", true), ("a?", "ab", false), ("*ab", "aab", true),
    ])
    func matchesStars(pattern: String, text: String, matches: Bool) {
        #expect(ExclusionList(typed: pattern).excludes(name(text), foldsCase: false) == matches)
    }

    @Test("Looks at names whatever their Unicode form, and whatever their capitals only on a disk that does not tell them apart")
    func comparesAsText() {
        let list = ExclusionList(typed: "canci\u{F3}n* .git STRASSE")
        for folds in [false, true] {
            #expect(list.excludes(name("cancio\u{301}n.mp3"), foldsCase: folds))
            #expect(list.excludes(name(".GIT"), foldsCase: folds) == folds)
            #expect(list.excludes(name("stra\u{DF}e"), foldsCase: folds) == folds)
        }
        #expect(ExclusionList(typed: "cancio\u{301}n").excludes(name("canci\u{F3}n"), foldsCase: false))
        #expect(!ExclusionList(typed: "cancio*").excludes(name("cancio\u{301}n"), foldsCase: false))
    }

    @Test("Looks at a name that is not UTF-8 by its bytes")
    func comparesBytes() throws {
        let broken = try #require(FileName([0x61, 0xFF, 0x2E, 0x6C, 0x6F, 0x67]))
        #expect(ExclusionList(typed: "a*.log").excludes(broken, foldsCase: true))
        #expect(!ExclusionList(typed: "a\u{FFFD}.log").excludes(broken, foldsCase: true))
    }

    @Test("Never takes more steps than the length of the name by that of the pattern")
    func matchingIsBounded() {
        let long = [UInt8](repeating: 0x61, count: 255)
        let hostile = Array((String(repeating: "*a", count: 126) + "*b").utf8)
        var steps = 0
        #expect(!ExclusionList.matches(long, hostile, steps: &steps))
        #expect(steps <= long.count * hostile.count)
    }

    @Test("Always leaves out what the Mac scatters, and on the server the temporary files of an upload")
    func alwaysLeavesOut() {
        let temporary = PartialName.remote(for: name("a.php"), marker: 0xAB)
        for side in [FolderDifference.Side.local, .remote] {
            #expect(ExclusionList.isAlwaysLeftOut(name(".DS_Store"), side: side))
            #expect(ExclusionList.isAlwaysLeftOut(name("._a"), side: side))
            #expect(!ExclusionList.isAlwaysLeftOut(name("DS_Store"), side: side))
            #expect(!ExclusionList.isAlwaysLeftOut(name("a.part"), side: side))
            #expect(ExclusionList.isAlwaysLeftOut(temporary, side: side) == (side == .remote))
        }
    }
}
