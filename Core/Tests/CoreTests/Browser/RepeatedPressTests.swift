// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Browser

@Suite("Presses that repeat the one before")
struct RepeatedPressTests {
    @Test("Takes for repeated only a second click or a key held down of just now")
    func tellsThemApart() {
        #expect(RepeatedPress.isOne(repeating: true, secondsAgo: 0))
        #expect(RepeatedPress.isOne(repeating: true, secondsAgo: 0.49))
        #expect(!RepeatedPress.isOne(repeating: true, secondsAgo: 0.5))
        #expect(!RepeatedPress.isOne(repeating: true, secondsAgo: 60))
        #expect(!RepeatedPress.isOne(repeating: false, secondsAgo: 0))
    }
}
