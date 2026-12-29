// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing

@Suite("Fixtures of the tests that copy files")
struct TransferFixturesTests {
    @Test("Makes random bytes with no zero among them")
    func makesRandomBytes() {
        let bytes = Fixtures.randomBytes(20 << 20)
        #expect(bytes.count == 20 << 20)
        #expect(bytes.withUnsafeBufferPointer { memchr($0.baseAddress, 0, $0.count) } == nil)
        #expect(Set(bytes.prefix(100_000)).count == 255)
        #expect(Fixtures.randomBytes(0).isEmpty)
        #expect(Fixtures.randomBytes(1).count == 1)
    }
}
