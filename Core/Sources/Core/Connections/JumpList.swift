// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// The servers to go through on the way to another, written as `ssh` takes them: separated by commas, the first one crossed first.
public enum JumpList {
    /// The most servers a connection goes through.
    public static let maxCount = 8

    /// Why a list cannot be used.
    public enum Problem: Error, Equatable, Sendable {
        /// This server of the list, as written, is not a place to connect to.
        case target(String, ConnectionTargetError)
        /// It has more than `maxCount` servers.
        case tooMany
        /// It names this server twice.
        case repeated(String)
    }

    /// Reads a list of one server or more, with blanks allowed around each.
    ///
    /// - Throws: `Problem`.
    public static func parse(_ text: String) throws(Problem) -> [ConnectionTarget] {
        let parts = text.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count <= maxCount else {
            throw .tooMany
        }
        var jumps: [ConnectionTarget] = []
        for part in parts {
            let jump: ConnectionTarget
            do {
                jump = try ConnectionTarget(parsing: String(part))
            } catch {
                // `ConnectionTarget` throws only its own errors.
                throw .target(String(part), error as? ConnectionTargetError ?? .invalidHost)
            }
            guard !jumps.contains(where: jump.isSamePlace) else {
                throw .repeated(jump.text)
            }
            jumps.append(jump)
        }
        return jumps
    }

    /// Writes a list as `parse(_:)` reads it, or returns `nil` for one of no servers.
    public static func text(of jumps: [ConnectionTarget]) -> String? {
        jumps.isEmpty ? nil : jumps.map(\.text).joined(separator: ", ")
    }
}

extension ConnectionTarget {
    /// Tells whether two targets ask for the same: the user and the port as written, and the host whatever its case.
    func isSamePlace(as other: ConnectionTarget) -> Bool {
        user == other.user && port == other.port && host.lowercased() == other.host.lowercased()
    }
}
