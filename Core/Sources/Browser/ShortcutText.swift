// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// Writes a keyboard shortcut as the menus of macOS show it, such as `⇧⌘N`.
public enum ShortcutText {
    /// The keys held down with another one.
    public struct Modifiers: OptionSet, Sendable {
        public let rawValue: Int

        public init(rawValue: Int) {
            self.rawValue = rawValue
        }

        public static let control = Modifiers(rawValue: 1)
        public static let option = Modifiers(rawValue: 2)
        public static let shift = Modifiers(rawValue: 4)
        public static let command = Modifiers(rawValue: 8)
    }

    /// Returns the text of a shortcut, from the key as a menu entry keeps it; `nil` without a key, or with one it cannot name.
    public static func of(_ key: String, _ modifiers: Modifiers) -> String? {
        guard key.count == 1, let character = key.first, let name = name(of: character) else {
            return nil
        }
        // A menu entry may ask for Shift with a capital letter alone.
        let shifted = character.isUppercase ? modifiers.union(.shift) : modifiers
        return signs.filter { shifted.contains($0.modifier) }.map(\.sign).joined() + name
    }

    // In the order macOS writes them.
    private static let signs: [(modifier: Modifiers, sign: String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]

    // The function keys: AppKit gives F1 to F35 characters in a row, of the private use of Unicode.
    private static let functionKeys: ClosedRange<UInt32> = 0xF704...0xF726

    private static func name(of key: Character) -> String? {
        switch key {
        case "\u{F700}": return "↑"
        case "\u{F701}": return "↓"
        case "\u{F702}": return "←"
        case "\u{F703}": return "→"
        case "\r": return "↩"
        case "\u{3}": return "⌤"
        case "\t", "\u{19}": return "⇥"
        case "\u{1B}": return "⎋"
        case "\u{8}", "\u{7F}": return "⌫"
        case "\u{F728}": return "⌦"
        default: break
        }
        guard let scalar = key.unicodeScalars.first else {
            return nil
        }
        if functionKeys.contains(scalar.value) {
            return "F\(scalar.value - functionKeys.lowerBound + 1)"
        }
        switch scalar.properties.generalCategory {
        case .control, .format, .privateUse, .surrogate, .unassigned, .spaceSeparator, .lineSeparator, .paragraphSeparator:
            return nil
        default:
            // The capital of a German ß is two letters: the menus keep the small one.
            let capital = key.uppercased()
            return capital.count == 1 ? capital : String(key)
        }
    }
}
