// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

@Suite("Browse failure")
struct BrowseFailureTests {
    private struct Odd: Error, CustomStringConvertible {
        var description: String { "a dump of what is inside" }
    }

    private static let message: [UInt8] = Array("No such file".utf8)

    @Test("Explains the refusals of the server", arguments: [
        (SFTPError.status(code: .noSuchFile, message: message), BrowseFailure.notFound),
        (SFTPError.status(code: .permissionDenied, message: message), .accessDenied),
        (SFTPError.status(code: .noConnection, message: message), .refused(message: "No such file")),
        (SFTPError.status(code: .connectionLost, message: message), .refused(message: "No such file")),
        (SFTPError.status(code: .failure, message: [0x61, 0x1B, 0x62]), .refused(message: "a\u{241B}b")),
        (SFTPError.status(code: .failure, message: Array("a\u{202E}b\u{200B}".utf8)), .refused(message: "a\u{27E8}202E\u{27E9}b\u{27E8}200B\u{27E9}")),
        (SFTPError.status(code: StatusCode(rawValue: 99), message: []), .refused(message: "")),
        (SFTPError.invalidFileName([0x2E, 0x2E]), .invalidName),
        (SFTPError.invalidPath([0x61]), .invalidPath),
    ])
    func explainsServerRefusals(error: SFTPError, failure: BrowseFailure) {
        #expect(BrowseFailure(error) == failure)
    }

    @Test("Keeps of a long message of the server only what fits in sight, on one line")
    func clipsServerMessage() {
        let long = [UInt8](repeating: 0x61, count: 250_000)
        let lines = Array((0..<30).map { "line \($0)" }.joined(separator: "\n").utf8)

        #expect(BrowseFailure(SFTPError.status(code: .failure, message: long))
            == .refused(message: String(repeating: "a", count: 200) + "…"))
        #expect(BrowseFailure(SFTPError.status(code: .failure, message: Array(String(repeating: "\u{202E}", count: 200).utf8)))
            == .refused(message: String(String(repeating: "\u{27E8}202E\u{27E9}", count: 40).prefix(200)) + "…"))
        #expect(BrowseFailure(SFTPError.status(code: .failure, message: lines))
            == .refused(message: ((0..<18).map { "line \($0)" } + ["line 29"]).joined(separator: " ")))
    }

    @Test("Takes whatever breaks the conversation, or a worker shut down with it, as a lost connection", arguments: [
        SFTPError.connectionClosed as any Error,
        SFTPError.unexpectedResponse,
        SFTPError.unknownID(2),
        SFTPError.unsupportedVersion(4),
        TransportError.closed,
        TransportError.endedMidPacket,
        TransportError.systemCallFailed(errno: EIO),
        DecodeError.truncated,
        DecodeError.unknownMessageType(200),
        WorkerError.shutDown,
    ])
    func explainsBrokenConversation(error: any Error) {
        #expect(BrowseFailure(error) == .connectionLost)
    }

    @Test("Explains the errors of this Mac", arguments: [
        (POSIXErrorCode.ENOENT, BrowseFailure.notFound),
        (.EACCES, .accessDenied),
        (.EPERM, .privacyDenied),
        (.ENOTDIR, .notADirectory),
        (.EROFS, .readOnlyDisk),
        (.ENOSPC, .noSpace),
        (.EDQUOT, .noSpace),
        (.ETIMEDOUT, .timedOut),
        (.EIO, .diskError),
        (.ELOOP, .system(domain: "POSIX", code: 62)),
    ])
    func explainsLocalErrors(code: POSIXErrorCode, failure: BrowseFailure) {
        #expect(BrowseFailure(POSIXError(code)) == failure)
    }

    @Test("Passes on a failure that is one already")
    func passesOnFailure() {
        #expect(BrowseFailure(BrowseFailure.invalidPath) == .invalidPath)
        #expect(BrowseFailure(BrowseFailure.refused(message: "x")) == .refused(message: "x"))
    }

    // An error of Cocoa with another under it, or with none.
    private static func cocoa(_ code: Int, under: NSError? = nil) -> NSError {
        NSError(domain: NSCocoaErrorDomain, code: code, userInfo: under.map { [NSUnderlyingErrorKey: $0] } ?? [:])
    }

    private static func posix(_ code: Int32) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }

    @Test("Explains an error of Cocoa by the one of POSIX under it, or else by its own code", arguments: [
        (cocoa(513, under: posix(EROFS)), BrowseFailure.readOnlyDisk),
        (cocoa(513, under: posix(EPERM)), .privacyDenied),
        (cocoa(512, under: cocoa(512, under: posix(ENOSPC))), .noSpace),
        (cocoa(513, under: NSError(domain: NSOSStatusErrorDomain, code: -5_000)), .accessDenied),
        (cocoa(513), .accessDenied),
        (cocoa(257), .accessDenied),
        (cocoa(512), .system(domain: "NSCocoaErrorDomain", code: 512)),
    ])
    func explainsCocoaErrors(error: NSError, failure: BrowseFailure) {
        #expect(BrowseFailure(error) == failure)
    }

    @Test("Explains any other error by its domain, safe to show, and its code, never by its description")
    func explainsOtherErrors() {
        #expect(BrowseFailure(NSError(domain: "odd\u{1B}[31m\u{202E}", code: 7))
            == .system(domain: "odd\u{241B}[31m\u{27E8}202E\u{27E9}", code: 7))
        #expect(BrowseFailure(NSError(domain: String(repeating: "w", count: 250_000), code: -1))
            == .system(domain: String(repeating: "w", count: 200) + "…", code: -1))
        guard case .system(let domain, _) = BrowseFailure(Odd()) else {
            Issue.record("explained as \(BrowseFailure(Odd()))")
            return
        }
        #expect(!domain.contains("dump"))
    }
}
