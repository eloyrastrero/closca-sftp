// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Darwin

/// The text of a `ProxyCommand` as the configuration of `ssh` has it, before the values of a server are put in it.
///
/// It is kept and compared as bytes: two texts that Swift takes for equal may be two commands for a shell.
public struct ProxyCommandTemplate: Equatable, Sendable {
    /// The most bytes of the text, and of the command it makes.
    static let maxLength = 4096

    /// Why a command cannot be run. None of them carries what it refused.
    public enum Problem: Error, Equatable, Sendable {
        /// It is `-`, which has `ssh` talk through its own input and output.
        case standardStreams
        /// The configuration says `ProxyUseFdpass yes`: the command hands `ssh` a connection instead of carrying it.
        case passesDescriptor
        /// It has more than `maxLength` bytes, with the values put in or without them.
        case tooLong
        /// It is empty, or has a line break or a zero byte.
        case notOneLine
        /// It has a `%` that starts none of `%h`, `%n`, `%p`, `%r` and `%%`.
        case unknownToken
        /// The value of this token has a character a shell may take for something else, or starts with a dash.
        case unsafeValue(token: String)
        /// It has the user, who has a `\`: a shell takes it for something else.
        case domainUser
        /// Whoever connects has no way to ask the person.
        case nobodyToAsk
    }

    /// The text, byte for byte.
    let bytes: [UInt8]

    /// Takes the text of a `ProxyCommand`.
    ///
    /// - Throws: `Problem` for one that is never run, whatever the server.
    init(_ bytes: [UInt8]) throws {
        guard bytes != [UInt8(ascii: "-")] else {
            throw Problem.standardStreams
        }
        guard bytes.count <= Self.maxLength else {
            throw Problem.tooLong
        }
        guard !bytes.isEmpty, !bytes.contains(0), !bytes.contains(UInt8(ascii: "\n")) else {
            throw Problem.notOneLine
        }
        self.bytes = bytes
    }

    /// The server on the way when the text is a `ProxyJump` written by hand, `ssh -W %h:%p [user@]host`, or `nil` for any other text.
    ///
    /// Only that shape is taken, with `ssh` or `/usr/bin/ssh` and perhaps a `-q`: another option may change where it goes.
    var jump: ConnectionTarget? {
        var words = bytes.split { $0 == UInt8(ascii: " ") || $0 == UInt8(ascii: "\t") }.map { Array($0) }
        guard words.count >= 4, Self.programs.contains(words[0]) else {
            return nil
        }
        words.removeFirst()
        // Before `-W` or after what it takes, never between the two: there it would be the place to forward to.
        if let quiet = [0, 2].first(where: { words[$0] == Self.quiet }) {
            words.remove(at: quiet)
        }
        guard words.count == 3, words[0] == Self.forwards, Self.destinations.contains(words[1]) else {
            return nil
        }
        // For ssh a colon here is part of the name, and the shell would take a backslash out.
        guard !words[2].contains(where: Self.notInJump.contains) else {
            return nil
        }
        return try? ConnectionTarget(parsing: String(decoding: words[2], as: UTF8.self))
    }

    /// What the tokens of the text stand for.
    struct Values {
        /// `%h`: the host `ssh` connects to.
        let host: String
        /// `%n`: the host as it was asked for.
        let name: String
        /// `%p`: the port.
        let port: UInt16
        /// `%r`: the user logged in as.
        let user: String
    }

    /// Returns the command with the values of a server put in.
    ///
    /// - Throws: `Problem` if a token is unknown, a value it needs is not safe in a shell or the command is too long.
    func command(with values: Values) throws -> [UInt8] {
        var command: [UInt8] = []
        var rest = bytes[...]
        while let byte = rest.popFirst() {
            guard byte == UInt8(ascii: "%") else {
                command.append(byte)
                continue
            }
            switch rest.popFirst() {
            case UInt8(ascii: "%"):
                command.append(byte)
            case UInt8(ascii: "h"):
                command += try Self.checkedHost(values.host, token: "%h")
            case UInt8(ascii: "n"):
                command += try Self.checkedHost(values.name, token: "%n")
            case UInt8(ascii: "p"):
                command += Array(String(values.port).utf8)
            case UInt8(ascii: "r"):
                guard !values.user.utf8.contains(ConnectionTarget.domainSeparator) else {
                    throw Problem.domainUser
                }
                command += try Self.checked(values.user, token: "%r")
            default:
                throw Problem.unknownToken
            }
        }
        guard command.count <= Self.maxLength else {
            throw Problem.tooLong
        }
        return command
    }

    // A value a shell takes as it is, wherever the text puts it.
    private static func checked(_ value: String, token: String) throws -> [UInt8] {
        let bytes = Array(value.utf8)
        guard !bytes.isEmpty, bytes.first != UInt8(ascii: "-"), bytes.allSatisfy(isPlain) else {
            throw Problem.unsafeValue(token: token)
        }
        return bytes
    }

    // A colon is only taken as part of an address that is one.
    private static func checkedHost(_ value: String, token: String) throws -> [UInt8] {
        var address = in6_addr()
        let isAddress = value.utf8.allSatisfy { isPlain($0) || $0 == UInt8(ascii: ":") } && inet_pton(AF_INET6, value, &address) == 1
        return isAddress ? Array(value.utf8) : try checked(value, token: token)
    }

    private static func isPlain(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"):
            true
        default:
            symbols.contains(byte)
        }
    }

    private static let symbols = Array("._-@+".utf8)
    private static let programs = [Array("ssh".utf8), Array("/usr/bin/ssh".utf8)]
    private static let quiet = Array("-q".utf8)
    private static let forwards = Array("-W".utf8)
    private static let destinations = ["%h:%p", "[%h]:%p", "'[%h]:%p'"].map { Array($0.utf8) }
    private static let notInJump = Array(":[]%\\".utf8)
}

/// A command of the person's configuration that opens the way to a server: what the configuration says, and what would be run.
public struct ProxyCommand: Equatable, Sendable {
    /// The text of the configuration, with its `%` tokens: what a permission is given for.
    public let template: [UInt8]

    /// The command with the values of the server in it, which is run byte for byte.
    public let command: [UInt8]

    init(template: [UInt8], command: [UInt8]) {
        self.template = template
        self.command = command
    }
}

/// What the person is asked before a command of the configuration is run.
public struct ProxyCommandRequest: Equatable, Sendable {
    /// The command.
    public let command: ProxyCommand

    /// Which server it opens the way to: the destination, or the jump crossed first.
    public let origin: PromptRequest.Origin

    /// Creates a request.
    public init(command: ProxyCommand, origin: PromptRequest.Origin) {
        self.command = command
        self.origin = origin
    }
}
