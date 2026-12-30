// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// An account on a server with all its parts known: `user@host:port`.
///
/// It is what a target turns into once nothing is left for `ssh` to choose, and what a saved
/// site and a recent entry remember of the connection they made.
public struct ServerAccount: Equatable, Hashable, Sendable {
    /// The user logged in as.
    public let user: String

    /// The host name or address, without brackets.
    public let host: String

    /// The port.
    public let port: UInt16

    /// The name the key of the server is known by, if the configuration gives one with `HostKeyAlias`: it tells apart
    /// servers with the same address, as those behind tunnels are.
    public private(set) var hostKeyAlias: String?

    /// Creates an account from its parts, with the rules of `ConnectionTarget`; the alias, those of `checkedAlias(_:)`.
    ///
    /// - Throws: `ConnectionTargetError` if a part is empty or is not safe.
    public init(user: String, host: String, port: UInt16, hostKeyAlias: String? = nil) throws {
        let target = try ConnectionTarget(user: user, host: host, port: port)
        self.user = user
        self.host = target.host
        self.port = port
        self.hostKeyAlias = try hostKeyAlias.map(Self.checkedAlias)
    }

    /// Returns a name the key of a server is known by if it has the shape of one `ssh` saves by itself: a host, or `[host]:port`.
    ///
    /// - Throws: `ConnectionTargetError` for any other.
    static func checkedAlias(_ alias: String) throws -> String {
        guard alias.hasPrefix("[") else {
            return try ConnectionTarget(user: nil, host: alias, port: nil).host
        }
        let target = try ConnectionTarget(parsing: alias)
        // Written as it is read, so that it is a name and not several ways to write one.
        guard let port = target.port, alias == "[\(target.host)]:\(port)" else {
            throw ConnectionTargetError.invalidHost
        }
        return alias
    }

    /// Reads what `identityText` writes, or returns `nil` if a part is missing or is not safe.
    public init?(text: String) {
        // No part of an account has a blank or a parenthesis.
        let parts = text.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
        guard let target = parts.first.flatMap({ try? ConnectionTarget(parsing: String($0)) }), let account = ServerAccount(target) else {
            return nil
        }
        guard parts.count > 1 else {
            self = account
            return
        }
        guard parts[1].hasPrefix("("), parts[1].hasSuffix(")"),
              let named = try? ServerAccount(
                  user: account.user, host: account.host, port: account.port, hostKeyAlias: String(parts[1].dropFirst().dropLast())
              )
        else {
            return nil
        }
        self = named
    }

    /// Takes the account of a target, or returns `nil` if the target leaves the user or the port to `ssh`.
    public init?(_ target: ConnectionTarget) {
        guard let user = target.user, let port = target.port else {
            return nil
        }
        self.user = user
        self.host = target.host
        self.port = port
        hostKeyAlias = nil
    }

    /// Writes the account as `user@host:port`, with an IPv6 address between brackets.
    public var text: String {
        ConnectionTarget.text(user: user, host: host, port: port)
    }

    /// Writes the account with all that tells it from another: `user@host:port`, and after it the alias in parentheses if it has one.
    public var identityText: String {
        text + (hostKeyAlias.map { " (\($0))" } ?? "")
    }

    /// The name `ssh` saves the key of this server under in `known_hosts`: its alias if it has one, or else the host
    /// alone on port 22, and `[host]:port` on any other.
    public var knownHostsName: String {
        hostKeyAlias ?? (port == 22 ? host : "[\(host)]:\(port)")
    }

    /// The same account of a server that is known by no alias.
    var withoutAlias: ServerAccount {
        var account = self
        account.hostKeyAlias = nil
        return account
    }

    /// The name `ssh` gives the server in its questions for a password: its alias if it has one, or else the host (measured).
    var nameInQuestions: String {
        hostKeyAlias ?? host
    }
}
