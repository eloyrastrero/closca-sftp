// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// The error thrown when a connection through `ssh` could not be established.
public struct ConnectionError: Error, Equatable, Sendable {
    /// Why the connection could not be established.
    public enum Reason: Equatable, Sendable {
        /// The askpass helper is not where it was said to be, so `ssh` could not ask anything.
        case helperMissing

        /// The person did not trust the key of the server.
        case hostKeyRejected

        /// The person gave up at a question.
        case cancelled

        /// `ssh` did not take the fingerprint the person accepted: the key is not the one shown.
        case hostKeyNotAccepted

        /// An answer could not reach `ssh` whole, so it was not sent.
        case unsendableAnswer

        /// The program that asked is not the helper of this app, the app changed on disk while it was connecting, or
        /// the code hash of the helper could not be read, so nothing was launched.
        case helperNotTrusted

        /// The server presented a key the known hosts do not hold for it, while they hold another: `ssh` refused it.
        ///
        /// Known by comparing the key `ssh` was shown with the known hosts, never from what `ssh` wrote.
        case hostKeyChanged

        /// The server refused the login.
        case permissionDenied

        /// The server does not offer SFTP.
        case noSFTPSubsystem

        /// The server could not be reached over the network.
        case unreachable

        /// What came through the connection is not SFTP.
        case notSFTP

        /// The server dropped the connection as it began. It is what a server does for a while
        /// to an address with many failed attempts, though it can have other causes.
        case connectionReset

        /// The command of the configuration that opens the way ended, or never brought a server: none is known to have answered through it.
        case commandFailed

        /// `ssh` failed for a reason this program does not tell apart.
        case sshFailed

        /// The configuration of `ssh` gives nothing to connect with, so the connection was not tried.
        case configurationRejected(ResolveError)

        /// Turns the reason a question ended the connection into the reason the connection failed.
        init(_ end: PromptEnd) {
            switch end {
            case .hostKeyRejected:
                self = .hostKeyRejected
            case .cancelled:
                self = .cancelled
            case .hostKeyNotAccepted:
                self = .hostKeyNotAccepted
            case .unsendableAnswer:
                self = .unsendableAnswer
            case .helperNotTrusted:
                self = .helperNotTrusted
            }
        }
    }

    /// Why the connection could not be established.
    public let reason: Reason

    /// How `ssh` ended, or `nil` if it was never launched or had not ended two seconds later.
    public let exit: ProcessExit?

    /// The last lines `ssh` wrote to its error output, as bytes. Part of them may come
    /// from the server: they go through `String(displaying:)` before a person sees them.
    public let lines: [[UInt8]]

    /// Which server of a connection the reason is about: the destination, or a jump on the way.
    ///
    /// While the way is not known whole, a jump counts from the first known so far.
    public let origin: PromptRequest.Origin

    /// The jump the reason is about, as the site or the configuration names it; `nil` for the destination.
    public let jump: ConnectionTarget?

    /// The key the server presented, when the reason is that it is not the one the known hosts hold; `nil` otherwise.
    public let presentedKey: PresentedHostKey?

    /// Creates the error of a connection, about the destination unless it says otherwise.
    init(
        reason: Reason,
        exit: ProcessExit?,
        lines: [[UInt8]],
        origin: PromptRequest.Origin = .destination,
        jump: ConnectionTarget? = nil,
        presentedKey: PresentedHostKey? = nil
    ) {
        self.reason = reason
        self.exit = exit
        self.lines = lines
        self.origin = origin
        self.jump = jump
        self.presentedKey = presentedKey
    }

    /// Tells why `ssh` failed, by how it ended and the last thing it wrote.
    ///
    /// It only serves to explain a failure that has already happened. All of the text
    /// may come from the server, so nothing is ever allowed or refused because of it, and
    /// no reason that would have the person do something is read from it.
    static func reason(exit: ProcessExit?, lines: [[UInt8]]) -> Reason {
        // The last line is usually written by the ssh on this Mac as it ends, but not always.
        // Any server can fake these reasons before anyone has logged in: ssh writes the list
        // of algorithms a server offers as it came, line ends and all, and the text of its
        // disconnect message (measured with OpenSSH 10.5p1). A server that lets the person in
        // can also write any line last and have ssh end with 255 in silence. That the key of
        // the server changed is therefore never read from here.
        guard let last = lines.last(where: { !$0.isEmpty }) else {
            return .sshFailed
        }
        let failed = exit == .exited(failureStatus)
        if failed, last.firstRange(of: denied) != nil {
            return .permissionDenied
        }
        if last.firstRange(of: subsystemFailed) != nil {
            return .noSFTPSubsystem
        }
        if failed, last.starts(with: cannotConnect) || last.starts(with: cannotResolve) {
            return .unreachable
        }
        if failed, last.starts(with: connectionReset) {
            return .connectionReset
        }
        return .sshFailed
    }

    /// Tells why `ssh` failed and at which server, by how it ended and the last thing it wrote.
    ///
    /// When a jump fails, whatever the reason, each `ssh` behind it, the main one the last, says that its stream closed
    /// (measured, also with three jumps): the reason is in what was written before, and how many said so tells which
    /// `ssh` wrote it. Only a reason found there is put on the server of that `ssh`, or on the next one if what it wrote
    /// is that it could not reach it. A server can write those lines too, and so seem to be one before it: none before
    /// `first` is ever told. Like `reason(exit:lines:)`, it only explains.
    ///
    /// - Parameters:
    ///   - jumps: How many servers the connection goes through.
    ///   - first: The first of them that can be the one that failed; `jumps` for the destination.
    static func explained(
        exit: ProcessExit?, lines: [[UInt8]], jumps: Int, from first: Int = 0
    ) -> (reason: Reason, origin: PromptRequest.Origin) {
        let written = lines.filter { !$0.isEmpty }
        let closed = min(written.reversed().prefix { $0 == jumpClosed }.count, jumps - first)
        if closed > 0 {
            let writer = jumps - closed
            let before = written.dropLast(closed)
            if exit == .exited(failureStatus), saysNextIsUnreachable(before) {
                return (.unreachable, writer + 1 < jumps ? .jump(writer + 1) : .destination)
            }
            let reason = Self.reason(exit: exit, lines: Array(before))
            if reason != .sshFailed {
                return (reason, .jump(writer))
            }
        }
        return (Self.reason(exit: exit, lines: lines), .destination)
    }

    // Tells whether the last an ssh wrote is that its server could not connect to the next one. One that did not want
    // to says so otherwise, and then it is not known which of the two is to blame.
    private static func saysNextIsUnreachable(_ lines: ArraySlice<[UInt8]>) -> Bool {
        lines.last == forwardingFailed && lines.dropLast().last?.firstRange(of: cannotForward) != nil
    }

    /// Tells whether the error says only that the connection closed before the SFTP greeting: what `ssh` failing does.
    static func isClosed(_ error: any Error) -> Bool {
        (error as? SFTPError) == .connectionClosed || (error as? TransportError) == .closed
    }

    /// Returns the error to report when the SFTP greeting fails: the given one, or what explains it.
    ///
    /// - Parameters:
    ///   - end: Why a question ended the connection, if one did.
    ///   - endOrigin: Which `ssh` asked that question.
    ///   - exit: How `ssh` ended.
    ///   - lines: The last lines `ssh` wrote to its error output.
    ///   - jumps: The servers the connection goes through, the first one crossed first.
    ///   - firstSuspect: The first server on the way that can be the one that failed, counting the destination last.
    ///   - changedKey: Which `ssh` was presented a key the known hosts do not hold for its server, while they hold
    ///     another, and that key: it explains a connection that closed, unless it was ended on purpose.
    ///   - commandWithoutServer: Which `ssh` was to reach its server through a command, when it is not known to have greeted one.
    static func explaining(
        _ error: any Error,
        end: PromptEnd?,
        endOrigin: PromptRequest.Origin = .destination,
        exit: ProcessExit?,
        lines: [[UInt8]],
        jumps: [ConnectionTarget] = [],
        firstSuspect: Int = 0,
        changedKey: (origin: PromptRequest.Origin, key: PresentedHostKey)? = nil,
        commandWithoutServer: PromptRequest.Origin? = nil
    ) -> any Error {
        let reason: Reason
        var origin = PromptRequest.Origin.destination
        var presentedKey: PresentedHostKey?
        if let end {
            // What was decided at a question is known for sure. The rest is read from text, but a changed key.
            reason = Reason(end)
            origin = endOrigin
        } else {
            switch error {
            case is DecodeError, SFTPError.unexpectedResponse, TransportError.endedMidPacket:
                reason = .notSFTP
            case SFTPError.connectionClosed, TransportError.closed:
                if let changedKey {
                    // Known by comparing keys: what ssh wrote about the key may come from any server.
                    (reason, origin, presentedKey) = (.hostKeyChanged, changedKey.origin, changedKey.key)
                } else if let commandWithoutServer {
                    // No server behind the command ever took part, so whatever is written, by the command too, is about no
                    // other. One given a whole list of algorithms may have answered, with none it takes, and not be known to.
                    let answered = lines.contains { $0.starts(with: noAgreement) }
                    (reason, origin) = (answered ? .sshFailed : .commandFailed, commandWithoutServer)
                } else {
                    (reason, origin) = Self.explained(exit: exit, lines: lines, jumps: jumps.count, from: firstSuspect)
                }
            default:
                return error
            }
        }
        return ConnectionError(
            reason: reason, exit: exit, lines: lines, origin: origin, jump: origin.target(among: jumps), presentedKey: presentedKey
        )
    }

    // The status ssh ends with when the failure is its own and not of a command on the server.
    private static let failureStatus: Int32 = 255
    private static let denied = Array("Permission denied".utf8)
    private static let subsystemFailed = Array("subsystem request failed".utf8)
    private static let cannotConnect = Array("ssh: connect to host ".utf8)
    private static let cannotResolve = Array("ssh: Could not resolve hostname ".utf8)
    // What OpenSSH 10.5p1 writes last when sshd drops the connection of an address it is
    // penalising, measured on 4 Dec 2026 (11 times in 12; the 12th said "Connection closed by").
    private static let connectionReset = Array("Connection reset by ".utf8)
    // What the ssh of a jump writes when its server could not connect to the next one, measured with OpenSSH 10.6p1.
    private static let cannotForward = Array(": open failed: connect failed: ".utf8)
    private static let forwardingFailed = Array("stdio forwarding failed".utf8)
    private static let noAgreement = Array("Unable to negotiate with ".utf8)
    // What an ssh writes last when the stream of its jump closes, measured with OpenSSH 10.5p1 on 10 Dec 2026 and with
    // 10.6p1 on 30 Dec 2026: with a jump it has no address of its server to name.
    private static let jumpClosed = Array("Connection closed by UNKNOWN port 65535".utf8)
}
