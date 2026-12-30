// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Suite("Connection error")
struct ConnectionErrorTests {
    private static let failed = ProcessExit.exited(255)
    private static let verificationFailed = "Host key verification failed."
    private static let changedWarning = [
        "@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@",
        "@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @",
        "@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@",
        "IT IS POSSIBLE THAT SOMEONE IS DOING SOMETHING NASTY!",
        "Host key for 192.168.1.10 has changed and you have requested strict checking.",
    ]
    private static let denied = "root@192.168.1.10: Permission denied (publickey,password)."
    private static let noSubsystem = "subsystem request failed on channel 0"
    private static let refused = "ssh: connect to host 127.0.0.1 port 1: Connection refused"

    private static func reason(_ exit: ProcessExit?, _ lines: [String]) -> ConnectionError.Reason {
        ConnectionError.reason(exit: exit, lines: lines.map { Array($0.utf8) })
    }

    // What a server nobody has authenticated has ssh write with the list of its offer, line ends and all (measured
    // with OpenSSH 10.5p1 on 13 Dec 2026).
    private static let offered = [
        "Unable to negotiate with 127.0.0.1 port 36689: no matching key exchange method found. Their offer: bogus",
        "@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @",
        verificationFailed,
    ]

    @Test("Takes no line of ssh for a changed host key, whether ssh wrote it or the server", arguments: [
        (ProcessExit.exited(255), changedWarning + [verificationFailed]),
        (ProcessExit.exited(255), offered),
        (ProcessExit.exited(255), [verificationFailed]),
        (ProcessExit.exited(1), changedWarning + [verificationFailed]),
        (nil, changedWarning + [verificationFailed]),
        (ProcessExit.exited(255), changedWarning + [verificationFailed, "Connection closed."]),
    ] as [(ProcessExit?, [String])])
    func takesNoLineForChangedKey(exit: ProcessExit?, lines: [String]) {
        #expect(Self.reason(exit, lines) == .sshFailed)
    }

    @Test("Takes no line of the ssh of a jump for a changed host key either", arguments: [
        changedWarning + [verificationFailed, jumpClosed],
        offered + [jumpClosed],
    ])
    func takesNoLineForChangedKeyThroughJump(lines: [String]) {
        let explained = ConnectionError.explained(exit: Self.failed, lines: lines.map { Array($0.utf8) }, jumps: 1)

        #expect(explained.reason == .sshFailed)
        #expect(explained.origin == .destination)
    }

    @Test("Tells a refused login by the last line of ssh", arguments: [
        [denied],
        ["eloy@127.0.0.1: Permission denied (publickey)."],
        ["Permission denied, please try again.", denied],
        ["Permission denied"],
        [denied, ""],
        [denied, "", ""],
        ["@ REMOTE HOST IDENTIFICATION HAS CHANGED @", "root@192.168.1.10: Permission denied (publickey)."],
    ])
    func tellsRefusedLogin(lines: [String]) {
        #expect(Self.reason(Self.failed, lines) == .permissionDenied)
    }

    @Test("Takes a refusal for a refused login only as the last line and with status 255", arguments: [
        (ProcessExit.exited(0), [denied]),
        (ProcessExit.exited(1), [denied]),
        (ProcessExit.signaled(255), [denied]),
        (ProcessExit.signaled(15), [denied]),
        (nil, [denied]),
        (ProcessExit.exited(255), [denied, "Connection to 192.168.1.10 closed."]),
        (ProcessExit.exited(255), ["permission denied"]),
    ] as [(ProcessExit?, [String])])
    func tellsOtherRefusals(exit: ProcessExit?, lines: [String]) {
        #expect(Self.reason(exit, lines) == .sshFailed)
    }

    @Test("Tells a server without SFTP by the last line of ssh, whatever the status", arguments: [
        ProcessExit.exited(255), ProcessExit.exited(1), ProcessExit.exited(0), ProcessExit.signaled(15), nil,
    ] as [ProcessExit?])
    func tellsMissingSubsystem(exit: ProcessExit?) {
        #expect(Self.reason(exit, [Self.noSubsystem]) == .noSFTPSubsystem)
        #expect(Self.reason(exit, ["Welcome", Self.noSubsystem, ""]) == .noSFTPSubsystem)
    }

    @Test("Takes a failed subsystem for a server without SFTP only as the last line")
    func tellsOtherSubsystemLines() {
        #expect(Self.reason(Self.failed, [Self.noSubsystem, "Connection closed."]) == .sshFailed)
        #expect(Self.reason(Self.failed, ["subsystem request"]) == .sshFailed)
    }

    @Test("Tells a server that cannot be reached by how the last line of ssh starts", arguments: [
        refused,
        "ssh: connect to host 192.168.1.10 port 22: Operation timed out",
        "ssh: connect to host 192.168.1.10 port 22: No route to host",
        "ssh: Could not resolve hostname nohost: nodename nor servname provided, or not known",
    ])
    func tellsUnreachableServer(line: String) {
        #expect(Self.reason(Self.failed, [line]) == .unreachable)
        #expect(Self.reason(Self.failed, ["Welcome", line, ""]) == .unreachable)
    }

    @Test("Takes a line for an unreachable server only at its start, as the last line and with status 255", arguments: [
        (ProcessExit.exited(0), [refused]),
        (ProcessExit.exited(1), [refused]),
        (ProcessExit.signaled(255), [refused]),
        (nil, [refused]),
        (ProcessExit.exited(255), [refused, "Connection closed."]),
        (ProcessExit.exited(255), ["banner: " + refused]),
        (ProcessExit.exited(255), ["banner: ssh: Could not resolve hostname nohost: not known"]),
        (ProcessExit.exited(255), ["ssh: connect to host"]),
        (ProcessExit.exited(255), ["ssh: Could not resolve hostname"]),
    ] as [(ProcessExit?, [String])])
    func tellsOtherNetworkLines(exit: ProcessExit?, lines: [String]) {
        #expect(Self.reason(exit, lines) == .sshFailed)
    }

    @Test("Tells a connection the server resets by how the last line of ssh starts", arguments: [
        ["Connection reset by 127.0.0.1 port 54528"],
        ["kex_exchange_identification: read: Connection reset by peer", "Connection reset by 127.0.0.1 port 54528"],
        ["Connection reset by 192.168.1.10 port 22", ""],
    ])
    func tellsResetConnection(lines: [String]) {
        #expect(Self.reason(Self.failed, lines) == .connectionReset)
    }

    @Test("Takes a reset for a refused address only at the start of the last line and with status 255", arguments: [
        (ProcessExit.exited(1), ["Connection reset by 127.0.0.1 port 54528"]),
        (ProcessExit.signaled(255), ["Connection reset by 127.0.0.1 port 54528"]),
        (nil, ["Connection reset by 127.0.0.1 port 54528"]),
        (ProcessExit.exited(255), ["Connection reset by 127.0.0.1 port 54528", "Connection closed."]),
        (ProcessExit.exited(255), ["banner: Connection reset by 127.0.0.1 port 22"]),
        (ProcessExit.exited(255), ["Connection closed by 127.0.0.1 port 54528"]),
        (ProcessExit.exited(255), ["Connection reset by"]),
    ] as [(ProcessExit?, [String])])
    func tellsOtherResets(exit: ProcessExit?, lines: [String]) {
        #expect(Self.reason(exit, lines) == .sshFailed)
    }

    @Test("Explains nothing more when ssh says nothing it knows", arguments: [
        (nil, []),
        (ProcessExit.exited(255), []),
        (ProcessExit.exited(255), [""]),
        (ProcessExit.exited(255), ["", ""]),
        (ProcessExit.exited(255), ["kex_exchange_identification: Connection closed by remote host"]),
        (ProcessExit.exited(0), []),
        (ProcessExit.signaled(9), ["Killed"]),
    ] as [(ProcessExit?, [String])])
    func explainsNothingMore(exit: ProcessExit?, lines: [String]) {
        #expect(Self.reason(exit, lines) == .sshFailed)
    }

    @Test("Looks at the lines as bytes, whatever they hold")
    func readsLinesAsBytes() {
        let garbage: [UInt8] = [0xFF, 0x00, 0x1B]
        let denied = garbage + Array("Permission denied".utf8) + garbage

        #expect(ConnectionError.reason(exit: Self.failed, lines: [garbage]) == .sshFailed)
        #expect(ConnectionError.reason(exit: Self.failed, lines: [denied]) == .permissionDenied)
    }

    @Test("Prefers a refused login to a missing subsystem when the last line could be both")
    func prefersEarlierRow() {
        let both = "subsystem request failed: Permission denied"

        #expect(Self.reason(Self.failed, [both]) == .permissionDenied)
        #expect(Self.reason(.exited(1), [both]) == .noSFTPSubsystem)
    }

    private static let deniedLines = [Array(denied.utf8)]

    private static func explained(_ error: any Error, lines: [[UInt8]] = deniedLines) -> any Error {
        ConnectionError.explaining(error, end: nil, exit: failed, lines: lines)
    }

    @Test("Reports why a question ended the connection, whatever else went wrong", arguments: [
        (PromptEnd.hostKeyRejected, ConnectionError.Reason.hostKeyRejected),
        (.cancelled, .cancelled),
        (.hostKeyNotAccepted, .hostKeyNotAccepted),
        (.unsendableAnswer, .unsendableAnswer),
        (.helperNotTrusted, .helperNotTrusted),
    ])
    func reportsPromptEnd(end: PromptEnd, reason: ConnectionError.Reason) {
        let errors: [any Error] = [
            SFTPError.connectionClosed,
            TransportError.closed,
            DecodeError.packetTooLarge,
            SFTPError.unsupportedVersion(4),
            TransportError.systemCallFailed(errno: EIO),
        ]
        let expected = ConnectionError(reason: reason, exit: .signaled(SIGTERM), lines: Self.deniedLines)

        for error in errors {
            let explained = ConnectionError.explaining(error, end: end, exit: .signaled(SIGTERM), lines: Self.deniedLines)
            #expect(explained as? ConnectionError == expected)
        }
    }

    @Test("Takes an answer it cannot read for something that is not SFTP", arguments: [
        DecodeError.truncated,
        DecodeError.emptyPacket,
        DecodeError.packetTooLarge,
        DecodeError.unknownMessageType(99),
        DecodeError.handleTooLong,
        DecodeError.unknownAttributeFlags(0x40),
        SFTPError.unexpectedResponse,
        TransportError.endedMidPacket,
    ] as [any Error])
    func tellsNotSFTP(error: any Error) {
        let expected = ConnectionError(reason: .notSFTP, exit: Self.failed, lines: Self.deniedLines)

        #expect(Self.explained(error) as? ConnectionError == expected)
    }

    @Test("Explains by what ssh wrote a connection that ended before the greeting", arguments: [
        SFTPError.connectionClosed,
        TransportError.closed,
    ] as [any Error])
    func explainsEndedConnection(error: any Error) {
        let denied = ConnectionError(reason: .permissionDenied, exit: Self.failed, lines: Self.deniedLines)
        let silent = ConnectionError(reason: .sshFailed, exit: Self.failed, lines: [])

        #expect(Self.explained(error) as? ConnectionError == denied)
        #expect(Self.explained(error, lines: []) as? ConnectionError == silent)
    }

    private static let bastion = try! ConnectionTarget(parsing: "bastion")
    private static let jumpClosed = "Connection closed by UNKNOWN port 65535"
    private static let unreached = ["channel 0: open failed: connect failed: Connection refused", "stdio forwarding failed"]

    @Test("Through a jump, tells what made the jump fail from what was written before the main ssh said its stream closed", arguments: [
        (["eloy@127.0.0.1: Permission denied (publickey).", jumpClosed], ConnectionError.Reason.permissionDenied, PromptRequest.Origin.jump(0)),
        (changedWarning + [verificationFailed, jumpClosed], .sshFailed, .destination),
        ([refused, jumpClosed], .unreachable, .jump(0)),
        (["Warning: Permanently added '[127.0.0.1]:2200' (ED25519) to the list of known hosts.", denied, jumpClosed, ""], .permissionDenied, .jump(0)),
        (unreached + [jumpClosed], .unreachable, .destination),
        (["channel 0: open failed: administratively prohibited: open failed", "stdio forwarding failed", jumpClosed], .sshFailed, .destination),
        ([unreached[0], jumpClosed], .sshFailed, .destination),
        (["stdio forwarding failed", jumpClosed], .sshFailed, .destination),
        (unreached, .sshFailed, .destination),
        ([jumpClosed], .sshFailed, .destination),
        ([denied], .permissionDenied, .destination),
        (changedWarning + [verificationFailed], .sshFailed, .destination),
        ([denied, jumpClosed, "after"], .sshFailed, .destination),
        ([denied, "Connection closed by UNKNOWN port 6553"], .sshFailed, .destination),
        ([denied, " " + jumpClosed], .sshFailed, .destination),
    ] as [([String], ConnectionError.Reason, PromptRequest.Origin)])
    func tellsFailureThroughJump(lines: [String], reason: ConnectionError.Reason, origin: PromptRequest.Origin) {
        let explained = ConnectionError.explained(exit: Self.failed, lines: lines.map { Array($0.utf8) }, jumps: 1)

        #expect(explained.reason == reason)
        #expect(explained.origin == origin)
    }

    @Test("Through several jumps, tells which one failed by how many ssh behind it said that their stream closed", arguments: [
        ([denied, jumpClosed, jumpClosed, jumpClosed], ConnectionError.Reason.permissionDenied, PromptRequest.Origin.jump(0)),
        ([denied, jumpClosed, jumpClosed], .permissionDenied, .jump(1)),
        ([refused, jumpClosed, "", jumpClosed, ""], .unreachable, .jump(1)),
        ([denied, jumpClosed], .permissionDenied, .jump(2)),
        ([denied], .permissionDenied, .destination),
        ([denied, jumpClosed, jumpClosed, jumpClosed, jumpClosed], .sshFailed, .destination),
        (["stdio forwarding failed", jumpClosed, jumpClosed], .sshFailed, .destination),
        ([jumpClosed, jumpClosed, jumpClosed], .sshFailed, .destination),
        ([denied, jumpClosed, "after", jumpClosed], .sshFailed, .destination),
        (unreached + [jumpClosed, jumpClosed, jumpClosed], .unreachable, .jump(1)),
        (unreached + [jumpClosed, jumpClosed], .unreachable, .jump(2)),
        (unreached + [jumpClosed], .unreachable, .destination),
        (unreached + [jumpClosed, jumpClosed, jumpClosed, jumpClosed], .sshFailed, .destination),
    ] as [([String], ConnectionError.Reason, PromptRequest.Origin)])
    func tellsWhichJumpFailed(lines: [String], reason: ConnectionError.Reason, origin: PromptRequest.Origin) {
        let explained = ConnectionError.explained(exit: Self.failed, lines: lines.map { Array($0.utf8) }, jumps: 3)

        #expect(explained.reason == reason)
        #expect(explained.origin == origin)
    }

    @Test("Puts a failure on no server before the first that can have failed, whatever is written", arguments: [
        ([denied, jumpClosed, jumpClosed, jumpClosed], 0, ConnectionError.Reason.permissionDenied, PromptRequest.Origin.jump(0)),
        ([denied, jumpClosed, jumpClosed, jumpClosed], 1, .sshFailed, .destination),
        ([denied, jumpClosed, jumpClosed], 1, .permissionDenied, .jump(1)),
        ([denied, jumpClosed, jumpClosed], 2, .sshFailed, .destination),
        ([denied, jumpClosed], 2, .permissionDenied, .jump(2)),
        ([denied, jumpClosed], 3, .sshFailed, .destination),
        ([denied], 3, .permissionDenied, .destination),
        (unreached + [jumpClosed, jumpClosed, jumpClosed], 0, .unreachable, .jump(1)),
        (unreached + [jumpClosed, jumpClosed, jumpClosed], 1, .sshFailed, .destination),
        (unreached + [jumpClosed], 3, .sshFailed, .destination),
    ] as [([String], Int, ConnectionError.Reason, PromptRequest.Origin)])
    func tellsNoneBeforeFirstSuspect(lines: [String], first: Int, reason: ConnectionError.Reason, origin: PromptRequest.Origin) {
        let explained = ConnectionError.explained(exit: Self.failed, lines: lines.map { Array($0.utf8) }, jumps: 3, from: first)

        #expect(explained.reason == reason)
        #expect(explained.origin == origin)
    }

    @Test("Takes a server that could not be reached from a jump for so only if ssh failed", arguments: [ProcessExit.exited(0), .signaled(15), nil])
    func tellsNoUnreachableNextOtherwise(exit: ProcessExit?) {
        let explained = ConnectionError.explained(exit: exit, lines: (Self.unreached + [Self.jumpClosed]).map { Array($0.utf8) }, jumps: 1)

        #expect(explained.reason == .sshFailed)
    }

    @Test("Without a jump, takes the line that says a stream closed for nothing but the last line")
    func readsNoJumpWithoutOne() {
        let explained = ConnectionError.explained(exit: Self.failed, lines: [Array(Self.denied.utf8), Array(Self.jumpClosed.utf8)], jumps: 0)

        #expect(explained.reason == .sshFailed)
        #expect(explained.origin == .destination)
    }

    @Test("Says which ssh asked the question that ended the connection, and where a failure read from text happened")
    func tellsOriginOfFailure() {
        let lines = [Array(Self.denied.utf8), Array(Self.jumpClosed.utf8)]

        let ended = ConnectionError.explaining(SFTPError.connectionClosed, end: .cancelled, endOrigin: .jump(0), exit: Self.failed, lines: [])
        let read = ConnectionError.explaining(SFTPError.connectionClosed, end: nil, exit: Self.failed, lines: lines, jumps: [Self.bastion])
        let direct = ConnectionError.explaining(SFTPError.connectionClosed, end: nil, exit: Self.failed, lines: lines)
        let notSFTP = ConnectionError.explaining(DecodeError.truncated, end: nil, exit: Self.failed, lines: lines, jumps: [Self.bastion])

        #expect(ended as? ConnectionError == ConnectionError(reason: .cancelled, exit: Self.failed, lines: [], origin: .jump(0)))
        #expect(read as? ConnectionError == ConnectionError(reason: .permissionDenied, exit: Self.failed, lines: lines, origin: .jump(0), jump: Self.bastion))
        #expect(direct as? ConnectionError == ConnectionError(reason: .sshFailed, exit: Self.failed, lines: lines, origin: .destination))
        #expect(notSFTP as? ConnectionError == ConnectionError(reason: .notSFTP, exit: Self.failed, lines: lines, origin: .destination))
    }

    private static func presentedKey() throws -> PresentedHostKey {
        try PresentedHostKey(type: Array("ssh-ed25519".utf8), fingerprint: Array(HostKeyFixtures.first.fingerprint.utf8))
    }

    @Test("Tells a changed host key, at the ssh it was found at and with the key, from the keys compared, for a connection that closed", arguments: [
        (SFTPError.connectionClosed, PromptRequest.Origin.destination),
        (TransportError.closed, .destination),
        (SFTPError.connectionClosed, .jump(0)),
        (TransportError.closed, .jump(0)),
    ] as [(any Error, PromptRequest.Origin)])
    func tellsChangedKeyFromComparison(error: any Error, origin: PromptRequest.Origin) throws {
        let key = try Self.presentedKey()
        let lines = [Array(Self.denied.utf8), Array(Self.jumpClosed.utf8)]

        let explained = ConnectionError.explaining(
            error, end: nil, exit: Self.failed, lines: lines, jumps: [Self.bastion], changedKey: (origin, key)
        )

        #expect(explained as? ConnectionError
            == ConnectionError(reason: .hostKeyChanged, exit: Self.failed, lines: lines, origin: origin, jump: origin == .destination ? nil : Self.bastion, presentedKey: key))
    }

    @Test("Carries no presented key in any other reason")
    func carriesNoKeyOtherwise() {
        let explained = ConnectionError.explaining(SFTPError.connectionClosed, end: nil, exit: Self.failed, lines: Self.deniedLines)

        #expect((explained as? ConnectionError)?.reason == .permissionDenied)
        #expect((explained as? ConnectionError)?.presentedKey == nil)
    }

    @Test("Lets a connection ended on purpose, or one that is not SFTP, have the last word over a changed key")
    func prefersEndOverChangedKey() throws {
        let key = try Self.presentedKey()

        let ended = ConnectionError.explaining(
            SFTPError.connectionClosed, end: .cancelled, endOrigin: .destination, exit: Self.failed, lines: [], changedKey: (.jump(0), key)
        )
        let notSFTP = ConnectionError.explaining(DecodeError.truncated, end: nil, exit: Self.failed, lines: [], changedKey: (.jump(0), key))
        let other = ConnectionError.explaining(SFTPError.unsupportedVersion(4), end: nil, exit: Self.failed, lines: [], changedKey: (.jump(0), key))

        #expect(ended as? ConnectionError == ConnectionError(reason: .cancelled, exit: Self.failed, lines: []))
        #expect(notSFTP as? ConnectionError == ConnectionError(reason: .notSFTP, exit: Self.failed, lines: []))
        #expect(other as? SFTPError == .unsupportedVersion(4))
    }

    @Test("Puts a connection that closed before any server greeted on the command that was to open the way, whatever is written", arguments: [
        ([jumpClosed], ConnectionError.Reason.commandFailed), ([], .commandFailed), ([refused, jumpClosed, jumpClosed], .commandFailed),
        ([denied], .commandFailed), ([denied, jumpClosed], .commandFailed), (unreached + [jumpClosed], .commandFailed),
        (["Connection reset by UNKNOWN port 65535"], .commandFailed),
        (["Unable to negotiate with UNKNOWN port 65535: no matching host key type found.", jumpClosed], .sshFailed),
    ] as [([String], ConnectionError.Reason)])
    func tellsFailedCommand(lines: [String], reason: ConnectionError.Reason) {
        func explained(end: PromptEnd?) -> ConnectionError? {
            ConnectionError.explaining(
                SFTPError.connectionClosed, end: end, exit: Self.failed, lines: lines.map { Array($0.utf8) }, jumps: [Self.bastion, Self.bastion],
                firstSuspect: 2, commandWithoutServer: .jump(0)
            ) as? ConnectionError
        }

        #expect(explained(end: nil)?.reason == reason)
        #expect(explained(end: nil)?.origin == .jump(0))
        #expect(explained(end: nil)?.jump == Self.bastion)
        #expect(explained(end: .cancelled)?.reason == .cancelled)
    }

    @Test("Tells which errors say only that the connection closed before the greeting", arguments: [
        (SFTPError.connectionClosed, true),
        (TransportError.closed, true),
        (TransportError.endedMidPacket, false),
        (SFTPError.unexpectedResponse, false),
        (DecodeError.truncated, false),
        (SFTPError.unsupportedVersion(4), false),
        (TransportError.systemCallFailed(errno: EIO), false),
        (AskpassError.connectionClosed, false),
    ] as [(any Error, Bool)])
    func tellsClosedConnection(error: any Error, closed: Bool) {
        #expect(ConnectionError.isClosed(error) == closed)
    }

    @Test("Passes on an error that says nothing about how the connection ended")
    func passesOnOtherErrors() {
        #expect(Self.explained(SFTPError.unsupportedVersion(4)) as? SFTPError == .unsupportedVersion(4))
        #expect(Self.explained(SFTPError.unknownID(2)) as? SFTPError
            == .unknownID(2))
        #expect(Self.explained(SFTPError.status(code: .failure, message: [])) as? SFTPError
            == .status(code: .failure, message: []))
        #expect(Self.explained(SFTPError.invalidFileName([0x2E])) as? SFTPError == .invalidFileName([0x2E]))
        #expect(Self.explained(TransportError.systemCallFailed(errno: EIO)) as? TransportError
            == .systemCallFailed(errno: EIO))
        #expect(Self.explained(TransportError.notAFileURL) as? TransportError == .notAFileURL)
        #expect(Self.explained(AskpassError.connectionClosed) as? AskpassError == .connectionClosed)
    }
}
