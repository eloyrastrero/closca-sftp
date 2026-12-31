// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Browser

struct ShortcutTextTests {
    @Test("Writes a shortcut as the menus show it", arguments: [
        ("n", .command, "⌘N"),
        ("n", [.command, .shift], "⇧⌘N"),
        ("t", [.command, .option], "⌥⌘T"),
        ("a", [.command, .shift, .option, .control], "⌃⌥⇧⌘A"),
        ("ñ", .command, "⌘Ñ"),
        ("´", .command, "⌘´"),
        ("ß", .command, "⌘ß"),
        ("[", .command, "⌘["),
        (".", [.command, .shift], "⇧⌘."),
        ("?", .command, "⌘?"),
        ("5", .command, "⌘5"),
    ] as [(String, ShortcutText.Modifiers, String)])
    func writes(key: String, modifiers: ShortcutText.Modifiers, text: String) {
        #expect(ShortcutText.of(key, modifiers) == text)
    }

    @Test("Shows Shift for a capital letter, which asks for it alone, and only once")
    func showsShiftForCapitals() {
        #expect(ShortcutText.of("N", .command) == "⇧⌘N")
        #expect(ShortcutText.of("N", [.command, .shift]) == "⇧⌘N")
    }

    @Test("Names the keys that type nothing", arguments: [
        ("\u{F700}", "↑"), ("\u{F701}", "↓"), ("\u{F702}", "←"), ("\u{F703}", "→"),
        ("\r", "↩"), ("\u{3}", "⌤"), ("\t", "⇥"), ("\u{19}", "⇥"), ("\u{1B}", "⎋"),
        ("\u{8}", "⌫"), ("\u{7F}", "⌫"), ("\u{F728}", "⌦"),
        ("\u{F704}", "F1"), ("\u{F705}", "F2"), ("\u{F708}", "F5"), ("\u{F726}", "F35"),
    ])
    func namesKeys(key: String, name: String) {
        #expect(ShortcutText.of(key, []) == name)
        #expect(ShortcutText.of(key, .command) == "⌘" + name)
    }

    @Test("Says nothing of an entry without a key, or with one it cannot name", arguments: [
        "", " ", "\u{A0}", "\u{F727}", "\u{F729}", "\u{F703}\u{F703}", "ab", "\u{0}", "\u{200B}",
    ])
    func refuses(key: String) {
        #expect(ShortcutText.of(key, .command) == nil)
    }
}
