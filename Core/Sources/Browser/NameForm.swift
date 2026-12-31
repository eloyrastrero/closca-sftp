// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// The forms in which two names written with other bytes are the same name.
enum NameForm {
    /// Returns the text of a name, or `nil` if its bytes are not UTF-8; two texts are equal when only their Unicode form differs.
    static func text(of bytes: [UInt8]) -> String? {
        let text = String(decoding: bytes, as: UTF8.self)
        // Decoding changes only what is not UTF-8.
        return text.utf8.elementsEqual(bytes) ? text : nil
    }

    /// Returns the composed form of a text.
    static func composed(_ text: String) -> String {
        isASCII(text) ? text : text.precomposedStringWithCanonicalMapping
    }

    /// Returns what the texts a disk of this Mac takes for the same name share, when it does not tell capitals apart.
    ///
    /// It is the full folding of Unicode, as APFS does it: `lowercased()` would tell `straße` from `strasse`.
    static func folded(_ text: String) -> String {
        guard !isASCII(text) else {
            return text.lowercased()
        }
        return composed(composed(text).folding(options: .caseInsensitive, locale: nil))
    }

    private static func isASCII(_ text: String) -> Bool {
        text.utf8.allSatisfy { $0 < 0x80 }
    }
}
