// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation

/// The names a comparison leaves out, wherever they are in the tree.
public struct ExclusionList: Equatable, Sendable {
    /// What is left out until the person says otherwise.
    public static let standard = ExclusionList(typed: ".git node_modules")

    /// The most names it keeps.
    public static let mostNames = 100

    /// The most bytes of each name.
    public static let mostNameBytes = 255

    // A name as it is compared, in each of the ways a name of a folder is looked at.
    private struct Pattern: Equatable, Sendable {
        let typed: [UInt8]
        let composed: [UInt8]
        let folded: [UInt8]
    }

    /// Why something typed cannot be left out.
    public enum Problem: Equatable, Sendable {
        /// It cannot be the name of a file or a folder: it is a path, `.` or `..`, hides something, or is too long.
        case notName(String)
        /// There are more than `mostNames`.
        case tooMany
    }

    /// The names as the person can edit them again.
    public let text: String

    private let patterns: [Pattern]

    /// Reads names separated by spaces, commas or line breaks; `*` stands for any bytes. Drops what cannot be a name.
    ///
    /// A `\\` before a space, a comma or another `\\` makes it part of the name, as in a shell.
    /// A `/` at the end, as folders are written in a `.gitignore`, is taken away.
    public init(typed text: String) {
        let names = Self.words(of: text).compactMap(Self.name).prefix(Self.mostNames)
        self.text = names.map(Self.typed).joined(separator: " ")
        patterns = names.map {
            Pattern(typed: Array($0.utf8), composed: Array(NameForm.composed($0).utf8), folded: Array(NameForm.folded($0).utf8))
        }
    }

    /// Says what is wrong with a typed list, or returns `nil` if all of it can be left out.
    public static func problem(typed text: String) -> Problem? {
        let words = words(of: text)
        if let wrong = words.first(where: { name($0) == nil }) {
            return .notName(typed(wrong))
        }
        return words.count > mostNames ? .tooMany : nil
    }

    /// Returns the list with one more name, or `nil` if it cannot take it: there are too many, or the name cannot be typed, or has a `*`, which would leave out others.
    ///
    /// It leaves out that name and no other.
    public func adding(_ name: FileName) -> ExclusionList? {
        guard let added = NameForm.text(of: name.bytes), !added.contains("*") else {
            return nil
        }
        let longer = text.isEmpty ? Self.typed(added) : text + " " + Self.typed(added)
        guard Self.problem(typed: longer) == nil else {
            return nil
        }
        return ExclusionList(typed: longer)
    }

    // Tells whether a character ends a name, unless a `\` goes before it.
    private static func isSeparator(_ character: Character) -> Bool {
        character.isWhitespace || character == ","
    }

    // Writes a name as it is typed.
    private static func typed(_ name: String) -> String {
        name.reduce(into: "") { typed, character in
            if isSeparator(character) || character == "\\" {
                typed.append("\\")
            }
            typed.append(character)
        }
    }

    // The names typed, without what makes a separator part of one.
    private static func words(of text: String) -> [String] {
        var words: [String] = []
        var word = ""
        var isEscaped = false
        for character in text {
            if isEscaped {
                isEscaped = false
                // Before anything else, it is a character like the others.
                word.append(contentsOf: isSeparator(character) || character == "\\" ? "" : "\\")
                word.append(character)
            } else if character == "\\" {
                isEscaped = true
            } else if !isSeparator(character) {
                word.append(character)
            } else if !word.isEmpty {
                words.append(word)
                word = ""
            }
        }
        word.append(contentsOf: isEscaped ? "\\" : "")
        return word.isEmpty ? words : words + [word]
    }

    // Returns the name a word stands for, or `nil` if it cannot be one: also if it hides something, since what is typed would not be what is left out.
    private static func name(_ word: String) -> String? {
        var bytes = Array(word.utf8)
        while bytes.last == UInt8(ascii: "/") {
            bytes.removeLast()
        }
        guard bytes.count <= mostNameBytes, FileName(bytes) != nil, !DisplayName.text(for: bytes).isSuspicious else {
            return nil
        }
        // `*/` is every folder in a `.gitignore`: here it would leave out everything.
        guard bytes.count == word.utf8.count || bytes.contains(where: { $0 != UInt8(ascii: "*") }) else {
            return nil
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Tells whether a name is left out: as text, whatever its Unicode form and, with `foldsCase`, its capitals; by its bytes if it is not UTF-8.
    public func excludes(_ name: FileName, foldsCase: Bool) -> Bool {
        guard !patterns.isEmpty else {
            return false
        }
        guard let text = NameForm.text(of: name.bytes) else {
            return patterns.contains { Self.matches(name.bytes, $0.typed) }
        }
        let bytes = Array((foldsCase ? NameForm.folded(text) : NameForm.composed(text)).utf8)
        return patterns.contains { Self.matches(bytes, foldsCase ? $0.folded : $0.composed) }
    }

    /// Tells whether a name is never compared, whatever the list says: what the Mac leaves on disks that are not its own
    /// and, on the server, the temporary files of the uploads of this app.
    ///
    /// The partial files of downloads are told by their mark, which `PartialName.isMarkedPartial(at:)` looks at.
    public static func isAlwaysLeftOut(_ name: FileName, side: FolderDifference.Side) -> Bool {
        name.bytes == Array(".DS_Store".utf8) || name.bytes.starts(with: Array("._".utf8))
            || side == .remote && PartialName.isTemporary(name)
    }

    private static func matches(_ name: [UInt8], _ pattern: [UInt8]) -> Bool {
        var steps = 0
        return matches(name, pattern, steps: &steps)
    }

    /// Matches a name with a pattern, going back only to the last `*`, so that it never takes more steps than the length of one by that of the other.
    static func matches(_ name: [UInt8], _ pattern: [UInt8], steps: inout Int) -> Bool {
        let star = UInt8(ascii: "*")
        var position = 0
        var place = 0
        // Where the last `*` is, and how much of the name it has taken.
        var last: (star: Int, taken: Int)?
        while position < name.count {
            steps += 1
            if place < pattern.count, pattern[place] == star {
                last = (place, position)
                place += 1
            } else if place < pattern.count, pattern[place] == name[position] {
                place += 1
                position += 1
            } else if let before = last {
                last = (before.star, before.taken + 1)
                position = before.taken + 1
                place = before.star + 1
            } else {
                return false
            }
        }
        return pattern[place...].allSatisfy { $0 == star }
    }
}
