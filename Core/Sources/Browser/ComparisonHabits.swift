// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// How the folders of each server were compared the last time, to start the next one the same way.
///
/// Each server has its own: one is uploaded to and another one backed up, and what is left out of one may matter in another.
public struct ComparisonHabits: Equatable, Sendable {
    /// The most servers it keeps, those compared last.
    public static let mostServers = 50

    /// The most bytes it reads: more than what that many servers can take.
    static let mostBytes = 4 << 20

    private struct Server: Codable, Equatable {
        let name: String
        var downloads = false
        var excluded: String?
    }

    // A server as it was kept, or nothing if it cannot be read: one that is broken does not take the others with it.
    private struct Kept: Decodable {
        let server: Server?

        init(from decoder: any Decoder) throws {
            server = try? Server(from: decoder)
        }
    }

    private var servers: [Server] = []

    /// Creates habits of no server.
    public init() {}

    /// Reads what `data` gives; anything else is taken for no habits.
    public init(_ data: Data?) {
        guard let data, data.count <= Self.mostBytes, let kept = try? JSONDecoder().decode([Kept].self, from: data) else {
            return
        }
        servers = Array(kept.compactMap(\.server).suffix(Self.mostServers))
    }

    /// What to keep, to read it again.
    public var data: Data? {
        try? JSONEncoder().encode(servers)
    }

    /// Which way the folders of a server went: to the server, unless the last time something was carried out it was to this Mac.
    public func direction(of server: String?) -> SyncDirection {
        self[server]?.downloads == true ? .download : .upload
    }

    /// The names left out of the folders of a server.
    public func exclusions(of server: String?) -> ExclusionList {
        self[server]?.excluded.map(ExclusionList.init(typed:)) ?? .standard
    }

    /// Keeps which way the folders of a server have gone.
    public mutating func keep(_ direction: SyncDirection, of server: String?) {
        change(server) { $0.downloads = direction == .download }
    }

    /// Keeps the names left out of the folders of a server.
    public mutating func keep(_ exclusions: ExclusionList, of server: String?) {
        change(server) { $0.excluded = exclusions.text }
    }

    private subscript(name: String?) -> Server? {
        servers.last { $0.name == name }
    }

    private mutating func change(_ name: String?, _ change: (inout Server) -> Void) {
        guard let name else {
            return
        }
        var server = self[name] ?? Server(name: name)
        change(&server)
        servers.removeAll { $0.name == name }
        servers = Array((servers + [server]).suffix(Self.mostServers))
    }
}

extension ServerEntry {
    /// What its habits are kept by: the site itself or what was typed, and never the name, which two sites can have.
    public var habitsKey: String {
        switch choice {
        case .site(let id): "site " + id.uuidString
        case .typed(let target): "typed " + target
        }
    }
}
