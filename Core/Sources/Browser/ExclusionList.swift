// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation

/// The names a comparison leaves out, wherever they are in the tree.
public struct ExclusionList: Equatable, Sendable {
    /// What is left out until the person says otherwise.
    public static let standard = ExclusionList(typed: ".git")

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

    /// The names as the person can edit them again.
    public let text: String

    private let patterns: [Pattern]

    /// Reads names separated by spaces or line breaks; `*` stands for any bytes. Drops what cannot be a name.
    public init(typed text: String) {
        let names = text.split(whereSeparator: \.isWhitespace)
            .filter { $0.utf8.count <= Self.mostNameBytes && FileName(Array($0.utf8)) != nil }
            .prefix(Self.mostNames)
            .map(String.init)
        self.text = names.joined(separator: " ")
        patterns = names.map {
            Pattern(typed: Array($0.utf8), composed: Array(NameForm.composed($0).utf8), folded: Array(NameForm.folded($0).utf8))
        }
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
