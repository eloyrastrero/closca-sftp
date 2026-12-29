// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
@testable import Core

extension Latch {
    /// Waits for the value these seconds at most, unless told to stop waiting first.
    ///
    /// - Throws: `SFTPError.gaveUp` once told to stop waiting.
    func wait(for seconds: TimeInterval, unless giveUp: GiveUp?) throws -> Value? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let value = wait(until: min(deadline, Date().addingTimeInterval(0.01))) {
                return value
            }
            if giveUp?() == true {
                throw SFTPError.gaveUp
            }
        }
        return nil
    }
}
