// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation

/// Why a directory could not be shown, in terms a pane can explain.
public enum BrowseFailure: Error, Equatable, Sendable {
    case notFound
    case accessDenied

    /// macOS did not let the app into the folder: the person said no, or it needs Full Disk Access.
    case privacyDenied

    case notADirectory

    /// The server refused, with its message as text that is safe to show and no longer than fits in sight.
    case refused(message: String)

    /// The server listed a name that is not safe to use.
    case invalidName

    /// The path is not one: typed relative on this Mac, with a NUL byte, or resolved badly by the server.
    case invalidPath

    /// The conversation with the server broke, and the connection with it.
    case connectionLost

    /// The disk of this Mac is read-only.
    case readOnlyDisk

    /// The disk of this Mac is full, or the person has no more room on it.
    case noSpace

    /// The disk did not answer in time, as one on the network may not.
    case timedOut

    /// The disk could not be read or written.
    case diskError

    /// Any other error of this Mac, by its domain, safe to show, and its code.
    case system(domain: String, code: Int)

    /// Anything else, as text that is safe to show.
    case other(String)

    /// What a download ends with when the server sends its file a few bytes at a time, again and again.
    public static let serverStalls = BrowseFailure.other(TransferRun.stallText)

    /// Creates the failure that explains an error of a directory source.
    public init(_ error: any Error) {
        switch error {
        case let failure as BrowseFailure:
            self = failure
        case SFTPError.status(let code, let message):
            switch code {
            case .noSuchFile:
                self = .notFound
            case .permissionDenied:
                self = .accessDenied
            default:
                // Also the codes that say "connection lost": sent by the server they are one more
                // refusal, since the session and its ssh are still there.
                self = .refused(message: Self.clipped(message))
            }
        case SFTPError.invalidFileName:
            self = .invalidName
        case SFTPError.invalidPath:
            self = .invalidPath
        case is SFTPError, is TransportError, is DecodeError:
            // Whatever else breaks the conversation also ends the connection: the session closes it.
            self = .connectionLost
        case WorkerError.shutDown:
            // A worker is shut down with the connection whose source it runs.
            self = .connectionLost
        default:
            self.init(system: error)
        }
    }

    /// The error of POSIX an error is, or the one under an error of Cocoa; `nil` without one.
    static func posixCode(of error: any Error) -> POSIXErrorCode? {
        if let error = error as? POSIXError {
            return error.code
        }
        var under: NSError? = error as? CocoaError as NSError?
        // A few levels are more than Cocoa nests; the limit is only against a loop.
        for _ in 0..<8 {
            under = under?.userInfo[NSUnderlyingErrorKey] as? NSError
            if let found = under as? POSIXError {
                return found.code
            }
        }
        return nil
    }

    // Explains an error of this Mac: by its code of POSIX when it has one, or else by that of Cocoa.
    private init(system error: any Error) {
        if let code = Self.posixCode(of: error) {
            switch code {
            case .ENOENT:
                self = .notFound
            case .EACCES:
                self = .accessDenied
            case .EPERM:
                self = .privacyDenied
            case .ENOTDIR:
                self = .notADirectory
            case .EROFS:
                self = .readOnlyDisk
            case .ENOSPC, .EDQUOT:
                self = .noSpace
            case .ETIMEDOUT:
                self = .timedOut
            case .EIO:
                self = .diskError
            default:
                self = .system(domain: "POSIX", code: Int(code.rawValue))
            }
            return
        }
        switch (error as? CocoaError)?.code {
        case .fileReadNoPermission?, .fileWriteNoPermission?:
            self = .accessDenied
        default:
            // Never its description: that of an NSError is a dump of what it holds inside.
            let error = error as NSError
            self = .system(domain: Self.clipped(Array(error.domain.utf8)), code: error.code)
        }
    }

    // As much of a text as fits in sight, on one line: the server chooses how long its messages are.
    private static func clipped(_ bytes: [UInt8]) -> String {
        DisplayName.lines(of: bytes).joined(separator: " ")
    }
}
