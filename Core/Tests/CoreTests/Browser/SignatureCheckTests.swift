// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser

@Suite("Apps whose signature is checked apart", .timeLimit(.minutes(10)), .onOwnThreads)
struct SignatureCheckTests {
    @Test("Gives back only the apps signed as who they say, in their order")
    func onlySigned() async throws {
        let helpers = try SignedHelpers()
        defer { helpers.remove() }
        let textEdit = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        let calculator = URL(fileURLWithPath: "/System/Applications/Calculator.app")
        let copy = try helpers.copy(signedAs: "com.apple.TextEdit")

        let signed = await SignatureCheck().signed([
            .init(url: textEdit, identifier: "com.apple.TextEdit", team: nil),
            .init(url: copy, identifier: "com.apple.TextEdit", team: nil),
            .init(url: calculator, identifier: "com.apple.calculator", team: nil),
            .init(url: textEdit, identifier: "com.apple.TextEdit", team: "UBF8T346G9"),
        ])

        #expect(signed == [textEdit, calculator])
    }
}
