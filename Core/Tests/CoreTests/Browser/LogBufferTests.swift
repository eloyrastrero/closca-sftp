// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser

@Suite("Log buffer")
struct LogBufferTests {
    @Test("Keeps the last 5,000 lines")
    func keepsLastLines() {
        var log = LogBuffer()

        for number in 0..<6_000 {
            log.append("line \(number)", from: .ssh)
        }

        #expect(log.lines.count == 5_000)
        #expect(log.lines.first?.text == "line 1000")
        #expect(log.lines.last?.text == "line 5999")
    }

    @Test("Keeps as many lines and bytes as it is told to")
    func keepsWhatItIsTold() {
        var log = LogBuffer(maxLines: 3, maxBytes: 10)

        for number in 0..<5 {
            log.append("l\(number)", from: .ssh)
        }
        #expect(log.lines.map(\.text) == ["l2", "l3", "l4"])

        log.append("123456789", from: .ssh)
        #expect(log.lines.map(\.text) == ["123456789"])

        log.append("abcdefghijkl", from: .ssh)
        #expect(log.lines.map(\.text) == ["cdefghijkl"])
    }

    @Test("Keeps 1 MiB of text at most, the last of it")
    func keepsLastMebibyte() {
        var log = LogBuffer()
        let long = String(repeating: "x", count: 64 * 1024)

        for number in 0..<20 {
            log.append("\(number % 10)" + long, from: .ssh)
        }

        #expect(log.lines.reduce(0) { $0 + $1.text.utf8.count } <= LogBuffer.maxBytes)
        #expect(log.lines.count == 15)
        #expect(log.lines.last?.text.first == "9")
    }

    @Test("Keeps the end of a line longer than 1 MiB, whole characters only")
    func keepsEndOfHugeLine() {
        var log = LogBuffer()
        log.append("old", from: .event)

        log.append("ñ" + String(repeating: "é", count: 1 << 20) + "end", from: .ssh)

        #expect(log.lines.count == 1)
        let text = log.lines[0].text
        #expect(text.utf8.count <= LogBuffer.maxBytes)
        #expect(text.utf8.count > LogBuffer.maxBytes - 4)
        #expect(text.hasSuffix("end"))
        #expect(!text.contains("\u{FFFD}"))
    }

    @Test("Counts an empty line as one byte, so that empty lines without end cannot grow it without end")
    func countsEmptyLines() {
        var log = LogBuffer()

        for _ in 0..<LogBuffer.maxLines {
            log.append("", from: .ssh)
        }
        log.append(String(repeating: "y", count: LogBuffer.maxBytes - 4_000), from: .ssh)

        #expect(log.lines.count == 4_001)
    }

    @Test("Leaves out the oldest lines when the lines of another log no longer fit")
    func trimsWhenAddingLog() {
        var log = LogBuffer()
        for number in 0..<LogBuffer.maxLines {
            log.append("line \(number)", from: .ssh)
        }
        var more = LogBuffer()
        for number in 0..<10 {
            more.append("more \(number)", from: .ssh)
        }

        log.append(contentsOf: more)

        #expect(log.lines.count == LogBuffer.maxLines)
        #expect(log.lines.first?.text == "line 10")
        #expect(log.lines.last?.text == "more 9")
    }

    @Test("Never gives two lines the same number, also after leaving lines out")
    func numbersLinesOnce() {
        var log = LogBuffer()

        for number in 0..<6_000 {
            log.append("\(number)", from: number.isMultiple(of: 2) ? .ssh : .event)
        }
        var more = LogBuffer()
        more.append("a", from: .command)
        more.append("b", from: .ssh)
        log.append(contentsOf: more)

        let numbers = log.lines.map(\.id)
        #expect(Set(numbers).count == numbers.count)
        #expect(numbers == numbers.sorted())
        #expect(log.lines.suffix(2).map(\.text) == ["a", "b"])
        #expect(log.lines.suffix(2).map(\.source) == [.command, .ssh])
    }

    @Test("Is copied with the time and who wrote each line, what hides written as its number, and nothing of what may be a secret")
    func isCopied() throws {
        var log = LogBuffer()
        let date = Date(timeIntervalSince1970: 3_723)
        log.append("/usr/bin/ssh -F none", from: .command, at: date)
        log.append("ncat --proxy-auth ana:secreto", from: .command, at: date, isPrivate: true)
        // A server can write what this program would, and turn the order of the letters round.
        log.append("Resolved web to ana@good\u{202E}moc\u{200B}\n", from: .ssh, at: date)
        log.append("Connected, ma\u{F1}ana \u{1F41A}", from: .event, at: date)
        var joined = LogBuffer()
        joined.append(contentsOf: log)

        let zone = try #require(TimeZone(secondsFromGMT: 3_600))
        let text = """
            02:02:03  command  /usr/bin/ssh -F none
            02:02:03  command  (not copied: it may hold a password)
            02:02:03  ssh      Resolved web to ana@good\\u{202E}moc\\u{200B}\\u{A}
            02:02:03  closca   Connected, ma\u{F1}ana \u{1F41A}

            """
        #expect(log.copied(in: zone) == text && joined.copied(in: zone) == text)
        #expect(LogBuffer().copied(in: zone).isEmpty)
    }

    @Test("Keeps when each line was written, also in the log it is added to, and now unless told otherwise")
    func keepsTheTime() throws {
        let (first, second) = (Date(timeIntervalSince1970: 1_000), Date(timeIntervalSince1970: 2_000))
        var connection = LogBuffer()
        connection.append("b", from: .ssh, at: second)
        var log = LogBuffer()
        log.append("a", from: .command, at: first)
        log.append(contentsOf: connection)
        let before = Date()
        log.append("c", from: .event)

        #expect(log.lines.prefix(2).map(\.date) == [first, second])
        #expect(try #require(log.lines.last).date >= before)
    }
}
