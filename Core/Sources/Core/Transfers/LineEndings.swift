// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin

/// Makes every CR LF of a text that comes in pieces an LF, and changes nothing else: a CR by itself stays.
struct LineEndings {
    static let lineFeed: UInt8 = 0x0A
    static let carriageReturn: UInt8 = 0x0D

    // Whether the last piece ended in a CR, which is part of an ending only if the next one starts with an LF.
    private var holdsReturn = false

    /// Returns the next bytes of the text with its endings made LF; a CR at the end waits for the next piece.
    mutating func unified(_ piece: [UInt8]) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(piece.count + 1)
        for byte in piece {
            if holdsReturn, byte != Self.lineFeed {
                bytes.append(Self.carriageReturn)
            }
            holdsReturn = byte == Self.carriageReturn
            if !holdsReturn {
                bytes.append(byte)
            }
        }
        return bytes
    }

    /// Returns what waited for a piece that is not coming, once the text ends.
    mutating func rest() -> [UInt8] {
        defer { holdsReturn = false }
        return holdsReturn ? [Self.carriageReturn] : []
    }
}

/// What a file says of itself as a text, from its bytes, taken in order: whether it is one, and the sizes the same text can
/// have with other line endings.
struct TextShape {
    private var size: UInt64 = 0
    private var lines: UInt64 = 0
    private var returns: UInt64 = 0
    private var endsInReturn = false
    private var hasZero = false
    private var hasLoneReturn = false
    // The bytes a text has few of: controls but for the usual ones.
    private var controls: UInt64 = 0
    // The bytes past ASCII, and whether those so far are UTF-8.
    private var high: UInt64 = 0
    private var isUTF8 = true
    private var continuing = 0

    /// Whether it can be taken for a text.
    ///
    /// It follows git when it changes line endings by itself: no byte 0, no CR without its LF, and next to no controls. And
    /// what is not UTF-8 has to be mostly ASCII, as Latin text is and compressed data is not. A binary whose LF were made
    /// CR LF is broken: to say that only its line endings differ would hide it.
    var isText: Bool {
        !hasZero && !hasLoneReturn && !endsInReturn && controls <= size / 128 && (isUTF8 && continuing == 0 || high <= size / 4)
    }

    /// Whether what was taken says already that it is not one, whatever comes.
    var isHopeless: Bool {
        hasZero || hasLoneReturn
    }

    /// Takes the next bytes of the file.
    mutating func add(_ piece: [UInt8]) {
        size += UInt64(piece.count)
        for byte in piece {
            if byte == LineEndings.lineFeed {
                lines += 1
                returns += endsInReturn ? 1 : 0
            } else if endsInReturn {
                hasLoneReturn = true
            }
            endsInReturn = byte == LineEndings.carriageReturn
            hasZero = hasZero || byte == 0
            switch byte {
            // Backspace, tab, LF, form feed, CR and escape are of texts too.
            case 0x08, 0x09, 0x0A, 0x0C, 0x0D, 0x1B: break
            case ..<0x20, 0x7F: controls += 1
            default: break
            }
            takeUTF8(byte)
        }
    }

    private mutating func takeUTF8(_ byte: UInt8) {
        high += byte >= 0x80 ? 1 : 0
        switch byte {
        case 0x80...0xBF where continuing > 0: continuing -= 1
        case 0..<0x80 where continuing == 0: break
        case 0xC2...0xDF where continuing == 0: continuing = 1
        case 0xE0...0xEF where continuing == 0: continuing = 2
        case 0xF0...0xF4 where continuing == 0: continuing = 3
        default:
            isUTF8 = false
            continuing = 0
        }
    }

    /// The sizes the same text can have: from no line ended in CR LF to all of them.
    var sizes: ClosedRange<UInt64> {
        size - returns...size - returns + lines
    }
}

/// Compares a text of the server with one of this Mac, whatever their lines end in, as its pieces come.
///
/// The same byte is not at the same place on both sides, so they are compared in order: a piece that comes before its turn
/// waits. Whoever asks for the pieces says how far ahead they go, and so how much can be waiting.
struct TextComparison {
    /// The bytes of this Mac read at a time.
    static let piece = 64 * 1_024

    private let descriptor: Int32
    private var there = LineEndings()
    private var here = LineEndings()
    // The pieces that came before their turn, by where they start.
    private var waiting: [UInt64: [UInt8]] = [:]
    // Where the next piece to compare starts.
    private var next: UInt64 = 0
    // What was read of this Mac and is not compared yet, with its endings made LF, and where the rest starts.
    private var ahead: [UInt8] = []
    private var offset: UInt64 = 0
    private var hasEnded = false

    /// Creates a comparison with an open file of this Mac.
    init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    /// Takes a piece of the server, and tells whether everything compared up to now is the same.
    ///
    /// - Throws: `CopyError.local` if the file of this Mac cannot be read.
    mutating func take(_ data: [UInt8], at start: UInt64) throws(CopyError) -> Bool {
        waiting[start] = data
        while let piece = waiting.removeValue(forKey: next) {
            next += UInt64(piece.count)
            guard try compare(there.unified(piece)) else {
                return false
            }
        }
        return true
    }

    /// Tells whether both texts end here too, once every piece was taken.
    ///
    /// - Throws: `CopyError.local` if the file of this Mac cannot be read.
    mutating func ends() throws(CopyError) -> Bool {
        guard waiting.isEmpty, try compare(there.rest()) else {
            return false
        }
        try read(1)
        return ahead.isEmpty
    }

    private mutating func compare(_ bytes: [UInt8]) throws(CopyError) -> Bool {
        try read(bytes.count)
        guard ahead.count >= bytes.count, memcmp(ahead, bytes, bytes.count) == 0 else {
            return false
        }
        ahead.removeFirst(bytes.count)
        return true
    }

    // Reads on until there are as many bytes to compare, or the file ends.
    private mutating func read(_ count: Int) throws(CopyError) {
        while ahead.count < count, !hasEnded {
            var bytes = [UInt8](repeating: 0, count: Self.piece)
            let read = FileCopy.readFully(descriptor, &bytes, at: offset)
            guard read >= 0 else {
                throw .local(errno)
            }
            offset += UInt64(read)
            hasEnded = read < bytes.count
            ahead += here.unified(Array(bytes.prefix(read)))
            if hasEnded {
                ahead += here.rest()
            }
        }
    }
}
