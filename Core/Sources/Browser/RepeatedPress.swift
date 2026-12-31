// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Tells the second click of a double click, and a key held down, from a press of their own.
///
/// What a button does can change what is under the pointer before the second click arrives.
public enum RepeatedPress {
    /// How long after an event of the pointer or the keyboard a press can still be its doing, in seconds.
    static let window: TimeInterval = 0.5

    /// Tells whether a press repeats the one before, from the last event there was: whether it was a second click or a key
    /// held down, and how many seconds ago.
    ///
    /// The last event stays there once it is dealt with: a press VoiceOver makes later comes from none.
    public static func isOne(repeating: Bool, secondsAgo: TimeInterval) -> Bool {
        repeating && secondsAgo < window
    }
}
