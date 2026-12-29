// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation

/// An absolute path, on this Mac or on the server, as bytes.
///
/// It starts with a slash, has no NUL byte, and has neither repeated slashes nor one at the
/// end, but for the root. A `.` or `..` inside it is kept: whoever lists it resolves it.
/// The only ways to make a longer path are `appending(_:)`, with a name already checked,
/// and resolving what a person typed.
public struct FilePath: Equatable, Hashable, Sendable {
    private static let slash: UInt8 = 0x2F

    public let bytes: [UInt8]

    /// The root directory, `/`.
    public static let root = FilePath(checked: [slash])

    /// Creates a path from absolute bytes, without repeated or trailing slashes, or returns `nil` if they are not an absolute path or have a NUL byte.
    public init?(absolute bytes: [UInt8]) {
        guard bytes.first == Self.slash, !bytes.contains(0x00) else {
            return nil
        }
        var normalized: [UInt8] = []
        normalized.reserveCapacity(bytes.count)
        for byte in bytes where !(byte == Self.slash && normalized.last == Self.slash) {
            normalized.append(byte)
        }
        if normalized.count > 1, normalized.last == Self.slash {
            normalized.removeLast()
        }
        self.bytes = normalized
    }

    /// Creates the path a file URL names, with the bytes of its names as they are, or returns `nil` if it is not a file URL or names no path.
    ///
    /// The bytes come from the escapes of the URL. `withUnsafeFileSystemRepresentation` would take accents apart:
    /// macOS finds the same file, but on a server that is another name.
    public init?(fileURL url: URL) {
        guard url.isFileURL else {
            return nil
        }
        var escaped = url.path(percentEncoded: true)
        // A reference names a file by its number, which only this Mac understands.
        if escaped.hasPrefix("/.file/id=") {
            guard let found = (url as NSURL).filePathURL else {
                return nil
            }
            escaped = found.path(percentEncoded: true)
        }
        guard let bytes = Self.unescaped(escaped) else {
            return nil
        }
        self.init(absolute: bytes)
    }

    /// Returns the bytes percent-escaped text stands for, or `nil` if a `%` is not followed by two hexadecimal digits.
    static func unescaped(_ text: String) -> [UInt8]? {
        var bytes: [UInt8] = []
        var left = text.utf8[...]
        while let byte = left.popFirst() {
            guard byte == UInt8(ascii: "%") else {
                bytes.append(byte)
                continue
            }
            guard let high = left.popFirst().flatMap(hexValue), let low = left.popFirst().flatMap(hexValue) else {
                return nil
            }
            bytes.append(high << 4 | low)
        }
        return bytes
    }

    private static func hexValue(_ digit: UInt8) -> UInt8? {
        switch digit {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): digit - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): digit - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): digit - UInt8(ascii: "A") + 10
        default: nil
        }
    }

    private init(checked bytes: [UInt8]) {
        self.bytes = bytes
    }

    /// Tells whether this is the root directory.
    public var isRoot: Bool {
        bytes == [Self.slash]
    }

    /// The directory that holds this one; the root is its own parent.
    public var parent: FilePath {
        guard let last = bytes.lastIndex(of: Self.slash), last > 0 else {
            return .root
        }
        return FilePath(checked: Array(bytes[..<last]))
    }

    /// The name of the last component, or `nil` for the root and for a last component that is `.` or `..`.
    public var lastComponent: FileName? {
        guard !isRoot, let last = bytes.lastIndex(of: Self.slash) else {
            return nil
        }
        return FileName(Array(bytes[(last + 1)...]))
    }

    /// Returns the path of a name inside this directory.
    public func appending(_ name: FileName) -> FilePath {
        FilePath(checked: isRoot ? bytes + name.bytes : bytes + [Self.slash] + name.bytes)
    }

    /// The path as it is shown, with controls and invisible characters made visible.
    public var displayText: String {
        DisplayName.text(for: bytes).text
    }
}
