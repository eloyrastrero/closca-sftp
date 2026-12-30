// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// The server a copy belongs to: the accounts the configuration resolved, and the key the server presented.
///
/// Its `==` compares every part, a `nil` key with a `nil` key too: it is for tests and the log. Whether two are the
/// same server is told only by `sameServer(as:)`, where a key that is not known matches nothing.
public struct ServerIdentity: Equatable, Hashable, Sendable {
    /// The account of the server the files are on.
    public let account: ServerAccount

    /// The accounts of the servers the connection went through, the first one crossed first.
    public let jumps: [ServerAccount]

    /// `nil` when the connection did not learn it: then it matches no key, not even another `nil`.
    public let hostKey: PresentedHostKey?

    /// Creates an identity from its accounts and the key the server presented.
    public init(account: ServerAccount, jumps: [ServerAccount], hostKey: PresentedHostKey?) {
        self.account = account
        self.jumps = jumps
        self.hostKey = hostKey
    }

    /// Same account and same jumps, whatever the key.
    public func sameAccount(as other: ServerIdentity) -> Bool {
        account == other.account && jumps == other.jumps
    }

    /// Same account, same jumps and the same key, which must be known on both sides.
    public func sameServer(as other: ServerIdentity) -> Bool {
        guard let mine = hostKey, let theirs = other.hostKey else {
            return false
        }
        return sameAccount(as: other) && mine == theirs
    }

    /// Same server as one whose configuration gives aliases that this one, written down before the app followed them,
    /// does not have: all else is the same, the key too, which must be known on both sides.
    func sameServer(asWithoutAliasesOf other: ServerIdentity) -> Bool {
        sameServer(as: ServerIdentity(
            account: other.account.withoutAlias, jumps: other.jumps.map(\.withoutAlias), hostKey: other.hostKey
        ))
    }
}
