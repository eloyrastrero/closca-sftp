// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Suite("Line endings", .timeLimit(.minutes(10)))
struct LineEndingsTests {
    // The plain way to do it, over the whole text.
    private static func plain(_ text: [UInt8]) -> [UInt8] {
        text.indices.filter { !(text[$0] == 0x0D && $0 + 1 < text.count && text[$0 + 1] == 0x0A) }.map { text[$0] }
    }

    private static func pieces(_ text: [UInt8], of size: Int) -> [[UInt8]] {
        stride(from: 0, to: text.count, by: size).map { Array(text[$0..<min($0 + size, text.count)]) }
    }

    private static func unified(_ pieces: [[UInt8]]) -> [UInt8] {
        var endings = LineEndings()
        return pieces.flatMap { endings.unified($0) } + endings.rest()
    }

    // Every text of up to seven bytes that are a letter, a CR or an LF.
    private static let short: [[UInt8]] = (0...7).flatMap { length in
        (0..<Int(pow(3, Double(length)))).map { number in
            (0..<length).map { [0x61, 0x0D, 0x0A][number / Int(pow(3, Double($0))) % 3] }
        }
    }

    @Test("Makes LF of every CR LF and leaves any other CR, wherever the pieces are cut", arguments: 1...7)
    func unifies(size: Int) {
        for text in Self.short {
            #expect(Self.unified(Self.pieces(text, of: size)) == Self.plain(text))
        }
        #expect(Self.unified([[0x0D], [], [0x0A]]) == [0x0A])
    }

    @Test("Starts again after the end of a text")
    func startsAgain() {
        var endings = LineEndings()
        #expect(endings.unified([0x0D]) == [] && endings.rest() == [0x0D] && endings.rest() == [])
        #expect(endings.unified([0x0A]) == [0x0A])
    }

    @Test("Says the sizes the same text can have, wherever the pieces are cut", arguments: 1...7)
    func tellsSizes(size: Int) {
        for text in Self.short {
            var shape = TextShape()
            Self.pieces(text, of: size).forEach { shape.add($0) }
            let bare = UInt64(Self.plain(text).count)
            #expect(shape.sizes == bare...bare + UInt64(text.count { $0 == 0x0A }))
            // A CR without its LF is not of a text, and says so at once unless it may be the start of an ending.
            #expect(shape.isText == !Self.plain(text).contains(0x0D))
            #expect(!shape.isHopeless || !shape.isText)
        }
    }

    @Test("Takes for no text what has a byte 0, wherever it is", arguments: 0..<5)
    func findsBinaries(position: Int) {
        var bytes = Array("a\nb\r\n".utf8)
        bytes[position] = 0
        var shape = TextShape()
        bytes.forEach { shape.add([$0]) }
        #expect(!shape.isText && shape.isHopeless)
    }

    private static func isText(_ bytes: [UInt8], piece: Int = 3) -> Bool {
        var shape = TextShape()
        pieces(bytes, of: piece).forEach { shape.add($0) }
        return shape.isText
    }

    @Test("Takes for a text what people write, in UTF-8 wherever it is cut and in Latin, and not what is compressed", arguments: 1...5)
    func tellsTexts(piece: Int) {
        let words = "¿Qué año es? — 日本語 🎉\tñandú\n"
        #expect(Self.isText(Array(words.utf8), piece: piece))
        #expect(Self.isText([0x1B, 0x5B, 0x6D, 0x08, 0x09, 0x0C, 0x0A], piece: piece))
        // «El niño» in Latin, over and over, is not UTF-8 and is mostly ASCII.
        let latin = Array(repeating: [0x45, 0x6C, 0x20, 0x6E, 0x69, 0xF1, 0x6F, 0x0A] as [UInt8], count: 20).flatMap(\.self)
        #expect(Self.isText(latin, piece: piece))
        // A quarter of it past ASCII, and one byte more.
        #expect(Self.isText([0xF1, 0x61, 0x61, 0x61], piece: piece) && !Self.isText([0xF1, 0xF1, 0x61, 0x61], piece: piece))
        // UTF-8 cut short at its end is not UTF-8.
        #expect(!Self.isText([0x61, 0xE6, 0x97], piece: piece))
        // One control in each 128 bytes, and one more; the one of Delete too.
        let long = [UInt8](repeating: 0x61, count: 255)
        #expect(Self.isText(long + [1], piece: piece) && Self.isText(long.dropLast() + [1, 0x7F], piece: piece))
        #expect(!Self.isText(long.dropLast(2) + [1, 1, 1], piece: piece) && !Self.isText([0x61, 1], piece: piece) && !Self.isText([0x61, 0x7F], piece: piece))
    }

    @Test("Takes for no text the bytes of a compressed file that has no byte 0")
    func tellsCompressed() {
        var texts = 0
        for _ in 0..<2_000 {
            var bytes = Fixtures.randomBytes(200).filter { $0 != 0 && $0 != 0x0D }
            bytes[50] = 0x0A
            texts += Self.isText(bytes) ? 1 : 0
        }
        #expect(texts == 0)
    }

    @Test("Finds the same the texts that are once their endings are LF, and only those, with the pieces in any order")
    func compares() throws {
        let folder = try Fixtures.folder("endings")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("a")
        let texts = Self.short.filter { $0.count <= 4 }
        for here in texts {
            try Data(here).write(to: file)
            let descriptor = open(file.path, O_RDONLY)
            defer { close(descriptor) }
            for there in texts {
                var pieces = Array(stride(from: 0, to: there.count, by: 1)).map { (UInt64($0), [there[$0]]) }
                pieces.reverse()
                var comparison = TextComparison(descriptor: descriptor)
                let isSame = try pieces.allSatisfy { try comparison.take($1, at: $0) } && comparison.ends()
                #expect(isSame == (Self.plain(here) == Self.plain(there)), "\(here) \(there)")
            }
        }
    }

    @Test("Does not take for the same what never came")
    func missesAPiece() throws {
        let folder = try Fixtures.folder("endings")
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("a\nb\n".utf8).write(to: folder.appendingPathComponent("a"))
        let descriptor = open(folder.appendingPathComponent("a").path, O_RDONLY)
        defer { close(descriptor) }
        var comparison = TextComparison(descriptor: descriptor)
        #expect(try comparison.take(Array("b\r\n".utf8), at: 3))
        #expect(try !comparison.ends())

        // Nor when there is nothing left here to compare it with.
        try Data().write(to: folder.appendingPathComponent("empty"))
        let empty = open(folder.appendingPathComponent("empty").path, O_RDONLY)
        defer { close(empty) }
        var other = TextComparison(descriptor: empty)
        #expect(try other.take([0x61], at: 3))
        #expect(try !other.ends())
    }

    @Test("Fails when the file of this Mac cannot be read")
    func failsToRead() throws {
        var comparison = TextComparison(descriptor: -1)
        #expect(throws: CopyError.local(EBADF)) { try comparison.take([0x61], at: 0) }
        #expect(throws: CopyError.local(EBADF)) { try comparison.ends() }
    }
}
