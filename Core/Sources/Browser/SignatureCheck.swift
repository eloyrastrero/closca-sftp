// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation

/// Checks the signatures of apps on a thread of its own: it reads the disk, which must not hold up the main thread.
public final class SignatureCheck: Sendable {
    /// An app and who it has to be signed as.
    public struct Claim: Sendable {
        let url: URL
        let identifier: String
        let team: String?

        /// Creates the claim that an app has this identifier and, unless it is `nil`, is of this team of Apple.
        public init(url: URL, identifier: String, team: String?) {
            self.url = url
            self.identifier = identifier
            self.team = team
        }
    }

    private let worker = Worker(name: "signature check")

    /// Creates a check and starts its thread.
    public init() {}

    /// Returns the apps that are signed through Apple as claimed, in the order given.
    public func signed(_ claims: [Claim]) async -> [URL] {
        let signed = try? await worker.run {
            claims.filter { SignedApp.isSignedThroughApple($0.url, identifier: $0.identifier, team: $0.team) }.map(\.url)
        }
        return signed ?? []
    }
}
