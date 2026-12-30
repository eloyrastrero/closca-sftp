// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// The way to a server, once the configuration of `ssh` has been read for each server of it.
public struct Route: Equatable, Sendable {
    /// A server on the way.
    public struct Jump: Equatable, Sendable {
        /// The server as the site or the configuration names it.
        public let target: ConnectionTarget

        /// What the configuration resolved it to.
        public let host: ResolvedHost
    }

    /// What the configuration resolved the destination to.
    public let destination: ResolvedHost

    /// The servers on the way, the first one crossed first.
    public let jumps: [Jump]

    /// Returns what the configuration resolved the server of an `ssh` to, or `nil` if the route has no such jump.
    public func host(at origin: PromptRequest.Origin) -> ResolvedHost? {
        switch origin {
        case .destination:
            destination
        case .jump(let index):
            jumps.indices.contains(index) ? jumps[index].host : nil
        }
    }

    /// The `ssh` of the route, in the order their servers are reached.
    var origins: [PromptRequest.Origin] {
        jumps.indices.map { .jump($0) } + [.destination]
    }

    /// The command of the configuration that opens the way to the server reached first, and which one that is, or `nil` for none.
    ///
    /// Whatever the configuration of the others says, they are reached through the one before.
    public var command: ProxyCommandRequest? {
        let first = origins[0]
        return host(at: first)?.proxyCommand.map { ProxyCommandRequest(command: $0, origin: first) }
    }

    /// Returns the account the `ssh` of a jump forwards to: that of the next jump, or that of the destination.
    package func account(after index: Int) -> ServerAccount {
        (index + 1 < jumps.count ? jumps[index + 1].host : destination).account
    }

    /// Reads the configuration for a destination and for each server on the way to it.
    ///
    /// It goes as `ssh` does: of a list, the first server is reached as its own configuration says, so what that one
    /// goes through comes before it, and the others are reached through the one before, whatever theirs says.
    /// The names of each list are checked before anything is read for them, so that a configuration whose servers go
    /// through each other ends.
    ///
    /// - Parameter read: Reads the configuration for one place; the jumps of its request go in place of those configured.
    /// - Throws: A `ConnectionError` that says at which server, if what `read` throws is a `ResolveError`, if the way has
    ///   more than `JumpList.maxCount` servers or asks for one twice, or if a jump has a user of a domain; or what `read` throws.
    static func resolve(_ request: ConnectionRequest, by read: (ConnectionRequest) throws -> ResolvedHost) throws -> Route {
        let destination = try resolving(at: .destination, nil) { try read(request) }

        // The lists still to go through, the last one crossed first, and the first server of each, already read.
        var lists: [(first: ResolvedHost, targets: [ConnectionTarget])] = []
        var asked = [request.target]
        var next = destination.jumps
        // Whose list comes next. No jump is known before the one at hand, so far: it is the first of the way.
        var owner: (origin: PromptRequest.Origin, target: ConnectionTarget?) = (.destination, nil)
        while let first = next.first {
            for target in next {
                guard !asked.contains(where: target.isSamePlace) else {
                    throw rejected(.jumpLoop, at: owner.origin, owner.target)
                }
                asked.append(target)
            }
            // All but the destination.
            guard asked.count - 1 <= JumpList.maxCount else {
                throw rejected(.tooManyJumps, at: owner.origin, owner.target)
            }
            let host = try jump(first, jumps: [], at: 0, by: read)
            lists.append((host, next))
            owner = (.jump(0), first)
            next = host.jumps
        }

        var jumps: [Jump] = []
        for list in lists.reversed() {
            jumps.append(Jump(target: list.targets[0], host: list.first))
            for index in list.targets.indices.dropFirst() {
                let target = list.targets[index]
                let host = try jump(target, jumps: Array(list.targets[..<index]), at: jumps.count, by: read)
                jumps.append(Jump(target: target, host: host))
            }
        }
        return Route(destination: destination, jumps: jumps)
    }

    private static func jump(
        _ target: ConnectionTarget, jumps: [ConnectionTarget], at index: Int, by read: (ConnectionRequest) throws -> ResolvedHost
    ) throws -> ResolvedHost {
        let host = try resolving(at: .jump(index), target) { try read(ConnectionRequest(target: target, jumps: jumps)) }
        // The ssh of a jump shares the errors of the main one: there is no channel to give it a user in.
        guard !SSHCommand.needsConfiguration(forUser: host.account.user) else {
            throw rejected(.domainUserAtJump, at: .jump(index), target)
        }
        return host
    }

    // Turns what went wrong reading the configuration into why there is no connection, at the server it was read for.
    private static func resolving(at origin: PromptRequest.Origin, _ target: ConnectionTarget?, _ read: () throws -> ResolvedHost) throws -> ResolvedHost {
        do {
            return try read()
        } catch ResolveError.cancelled {
            throw ConnectionError(reason: .cancelled, exit: nil, lines: [])
        } catch let error as ResolveError {
            throw rejected(error, at: origin, target)
        }
    }

    private static func rejected(_ error: ResolveError, at origin: PromptRequest.Origin, _ target: ConnectionTarget?) -> ConnectionError {
        ConnectionError(reason: .configurationRejected(error), exit: nil, lines: [], origin: origin, jump: target)
    }
}
