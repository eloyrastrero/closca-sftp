// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

private let composed = "canci\u{F3}n"
private let decomposed = "cancio\u{301}n"

@Suite("Names of the two sides of a comparison")
struct NameMatchTests {
    private static func names(_ texts: [String]) -> [FileName] {
        texts.map { FileName(Array($0.utf8))! }
    }

    private static func pairs(_ local: [String], _ remote: [String], folds: Bool) -> [NameMatch.Pair] {
        NameMatch.pairs(local: names(local), remote: names(remote), foldsCase: folds)
    }

    @Test("Pairs names with the same bytes, and gives the rest by side, in the order of their bytes")
    func pairsBytes() {
        for folds in [false, true] {
            #expect(Self.pairs(["c", "a"], ["b", "a"], folds: folds) == [.both(local: 1, remote: 1), .onlyRemote(0), .onlyLocal(0)])
            #expect(Self.pairs([], [], folds: folds).isEmpty)
        }
    }

    @Test("Pairs the same text in two Unicode forms on any disk")
    func pairsForms() {
        for folds in [false, true] {
            #expect(Self.pairs([decomposed], [composed], folds: folds) == [.both(local: 0, remote: 0)])
        }
    }

    @Test("Tells names that differ in capitals as the disk of this Mac does")
    func pairsCapitals() {
        #expect(Self.pairs(["Readme"], ["README"], folds: true) == [.otherCase(local: 0, remote: 0)])
        #expect(Self.pairs(["Readme"], ["README"], folds: false) == [.onlyRemote(0), .onlyLocal(0)])
        #expect(Self.pairs(["CANCI\u{D3}N"], [decomposed], folds: true) == [.otherCase(local: 0, remote: 0)])
    }

    @Test("Says that two names of the server clash when this Mac takes them for one, with one of them here, none, or another form")
    func findsClashes() {
        let there = ["A.txt", "a.txt"]
        #expect(Self.pairs(["a.txt"], there, folds: true) == [.clashes(remote: 0), .both(local: 0, remote: 1)])
        #expect(Self.pairs([], there, folds: true) == [.clashes(remote: 0), .clashes(remote: 1)])
        #expect(Self.pairs(there, there, folds: true) == [.both(local: 0, remote: 0), .both(local: 1, remote: 1)])
        #expect(Self.pairs([], there, folds: false) == [.onlyRemote(0), .onlyRemote(1)])
        #expect(Self.pairs(["a.txt"], there, folds: false) == [.onlyRemote(0), .both(local: 0, remote: 1)])
        #expect(Self.pairs(["a.TXT"], there, folds: true) == [.otherCase(local: 0, remote: 0), .clashes(remote: 1)])
    }

    @Test("Says that two Unicode forms of a name of the server clash on any disk")
    func formsClash() {
        for folds in [false, true] {
            #expect(Self.pairs([], [composed, decomposed], folds: folds) == [.clashes(remote: 1), .clashes(remote: 0)])
            #expect(Self.pairs([composed], [composed, decomposed], folds: folds) == [.clashes(remote: 1), .both(local: 0, remote: 0)])
        }
    }

    @Test("Never says that a name is only on one side when it could be one of several on the other")
    func ambiguousNamesAreNotOnlyHere() {
        // Two accents have four forms.
        let forms = ["\u{E9}\u{E9}", "e\u{301}\u{E9}", "\u{E9}e\u{301}", "e\u{301}e\u{301}"]
        for folds in [false, true] {
            #expect(Self.pairs([forms[0]], [forms[1], forms[3]], folds: folds) == [.clashes(remote: 1), .otherCase(local: 0, remote: 0)])
            #expect(Self.pairs([forms[0], forms[1]], [forms[3]], folds: folds) == [.otherCase(local: 1, remote: 0), .otherCase(local: 0, remote: 0)])
        }
        // The two of the server clash by their form, and the one of this Mac differs from both in capitals.
        #expect(Self.pairs(["CANCI\u{D3}N"], [composed, decomposed], folds: true) == [.otherCase(local: 0, remote: 0), .clashes(remote: 1)])
    }

    @Test("Pairs a name that is not UTF-8 only by its bytes")
    func pairsBrokenNames() throws {
        let broken = try #require(FileName([0x61, 0xFF]))
        let other = try #require(FileName([0x41, 0xFF]))
        let replaced = try #require(FileName(Array("a\u{FFFD}".utf8)))
        #expect(NameMatch.pairs(local: [broken], remote: [broken], foldsCase: true) == [.both(local: 0, remote: 0)])
        #expect(NameMatch.pairs(local: [replaced], remote: [broken, other], foldsCase: true) == [.onlyRemote(1), .onlyLocal(0), .onlyRemote(0)])
    }

    @Test("Takes for one name what the disk of this Mac takes for one, and for two what it takes for two", arguments: [
        ("stra\u{DF}e", "strasse"), ("STRASSE", "stra\u{DF}e"), ("\u{3C3}", "\u{3C2}"), ("\u{FB01}", "fi"), ("Readme", "README"),
        (composed, decomposed), ("\u{D3}", "o\u{301}"), ("\u{212A}", "k"), ("\u{1E9E}", "\u{DF}"), ("\u{E0}", "a"), ("\u{FF21}", "A"),
        ("\u{130}", "i"), ("\u{131}", "i"), ("\u{390}", "\u{1FD3}"), ("\u{149}", "\u{2BC}n"), ("\u{1C4}", "\u{1C6}"), ("\u{2460}", "1"),
    ])
    func foldsAsTheDisk(first: String, second: String) throws {
        let folder = try Fixtures.folder("folding")
        defer { try? FileManager.default.removeItem(at: folder) }
        guard pathconf(folder.path, _PC_CASE_SENSITIVE) == 0 else {
            return
        }
        func make(_ name: String) -> Int32 {
            let path = Array((folder.path + "/" + name).utf8CString)
            let descriptor = open(path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
            defer { close(descriptor) }
            return descriptor < 0 ? errno : 0
        }
        #expect(make(first) == 0)
        let sameOnDisk = make(second) == EEXIST

        let pairs = Self.pairs([first], [second], folds: true)
        #expect((pairs.count == 1) == sameOnDisk, "\(first) and \(second): the disk says \(sameOnDisk)")
    }

    @Test("Pairs a hundred thousand names of each side by looking each one up, not by comparing them all")
    func pairsManyNames() {
        let local = (0..<100_000).map { FileName(Array("file \($0)".utf8))! }
        let remote = (0..<100_000).map { FileName(Array("FILE \($0)".utf8))! }
        var pairs: [NameMatch.Pair] = []
        let took = ContinuousClock().measure { pairs = NameMatch.pairs(local: local, remote: remote, foldsCase: true) }
        #expect(pairs.count == 100_000)
        // Comparing them all would be ten thousand million looks: minutes.
        #expect(took < .seconds(20))
    }
}
