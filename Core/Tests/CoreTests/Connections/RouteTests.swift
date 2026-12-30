// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core

@Suite("Route")
struct RouteTests {
    // A configuration made of the jumps each place has, which notes what it is asked for.
    private final class Configuration {
        let jumps: [String: String]
        let users: [String: String]
        let commands: [String: ProxyCommand]
        var asked: [String] = []

        init(_ jumps: [String: String], users: [String: String] = [:], commands: [String: ProxyCommand] = [:]) {
            self.commands = commands
            self.jumps = jumps
            self.users = users
        }

        func read(_ request: ConnectionRequest) throws -> ResolvedHost {
            asked.append(request.target.text + (JumpList.text(of: request.jumps).map { " through " + $0 } ?? ""))
            let configured = try jumps[request.target.host].map { try JumpList.parse($0) } ?? []
            return ResolvedHost(
                account: try ServerAccount(user: users[request.target.host] ?? "root", host: request.target.host, port: request.target.port ?? 22),
                options: [], jumps: request.jumps.isEmpty ? configured : request.jumps, proxyCommand: commands[request.target.host], unapplied: [], configurationChoseAccount: false
            )
        }
    }

    private static func target(_ text: String) throws -> ConnectionTarget {
        try ConnectionTarget(parsing: text)
    }

    private static func error(_ configuration: Configuration, _ request: ConnectionRequest) -> ConnectionError? {
        do {
            _ = try Route.resolve(request, by: configuration.read)
            return nil
        } catch {
            return error as? ConnectionError
        }
    }

    private static func rejected(_ reason: ResolveError, at origin: PromptRequest.Origin, _ jump: String? = nil) throws -> ConnectionError {
        ConnectionError(reason: .configurationRejected(reason), exit: nil, lines: [], origin: origin, jump: try jump.map(target))
    }

    @Test("Goes straight to a server with no jumps")
    func goesStraight() throws {
        let configuration = Configuration([:])

        let route = try Route.resolve(ConnectionRequest(target: try Self.target("web")), by: configuration.read)

        #expect(route.jumps.isEmpty)
        #expect(route.destination.account.host == "web")
        #expect(route.origins == [.destination])
        #expect(configuration.asked == ["web"])
    }

    @Test("Goes through the jumps of the site or of the configuration in their order, and reads each after the first as reached through those before", arguments: [true, false])
    func goesInOrder(ofSite: Bool) throws {
        let configuration = Configuration(["web": ofSite ? "other" : "a,b:2,c", "b": "ignored", "c": "ignored"])
        let jumps = try ["a", "b:2", "c"].map(Self.target)

        let route = try Route.resolve(ConnectionRequest(target: try Self.target("web"), jumps: ofSite ? jumps : []), by: configuration.read)

        #expect(route.jumps.map(\.target) == jumps)
        #expect(route.jumps.map(\.host.account.host) == ["a", "b", "c"])
        #expect(route.jumps.map { $0.host.jumps.isEmpty } == [true, false, false])
        #expect(configuration.asked == [ofSite ? "web through a, b:2, c" : "web", "a", "b:2 through a", "c through a, b:2"])
        #expect(route.origins == [.jump(0), .jump(1), .jump(2), .destination])
        #expect((0..<3).map { route.account(after: $0).text } == ["root@b:2", "root@c:22", "root@web:22"])
        #expect(route.host(at: .jump(1))?.account.host == "b")
        #expect(route.host(at: .jump(3)) == nil)
        #expect(route.host(at: .destination)?.account.host == "web")
    }

    @Test("Puts before the first jump what that one goes through, and so on")
    func goesThroughJumpsOfFirst() throws {
        let configuration = Configuration(["web": "a,b", "a": "x,y", "x": "z", "y": "ignored"])

        let route = try Route.resolve(ConnectionRequest(target: try Self.target("web")), by: configuration.read)

        #expect(route.jumps.map(\.target.text) == ["z", "x", "y", "a", "b"])
        #expect(route.jumps.map { $0.host.jumps.isEmpty } == [true, false, false, false, false])
        #expect(configuration.asked == ["web", "a", "x", "z", "y through x", "b through a"])
    }

    @Test("Refuses a way that asks for one place twice, whatever goes through it, at the server that asks, and reads nothing after", arguments: [
        (["web": "a", "a": "b", "b": "a"], PromptRequest.Origin.jump(0), "b", ["web", "a", "b"]),
        (["web": "a", "a": "WEB"], .jump(0), "a", ["web", "a"]),
        (["web": "a,b", "a": "b"], .jump(0), "a", ["web", "a"]),
        (["web": "web"], .destination, nil, ["web"]),
    ] as [([String: String], PromptRequest.Origin, String?, [String])])
    func refusesLoop(jumps: [String: String], origin: PromptRequest.Origin, jump: String?, asked: [String]) throws {
        let configuration = Configuration(jumps)

        let error = Self.error(configuration, ConnectionRequest(target: try Self.target("web")))

        #expect(error == (try Self.rejected(.jumpLoop, at: origin, jump)))
        #expect(configuration.asked == asked)
    }

    @Test("Takes one address with another user or port for another place")
    func takesOtherPortForOtherPlace() throws {
        let configuration = Configuration(["web": "u@gate:1,u@gate:2,v@gate:2"])

        let route = try Route.resolve(ConnectionRequest(target: try Self.target("web")), by: configuration.read)

        #expect(route.jumps.count == 3)
    }

    @Test("Goes through eight servers and not nine, counting those each one goes through")
    func limitsJumps() throws {
        let eight = Configuration(["web": "a,b,c,d,e", "a": "x,y,z"])
        let nine = Configuration(["web": "a,b,c,d,e", "a": "w,x,y,z"])

        let route = try Route.resolve(ConnectionRequest(target: try Self.target("web")), by: eight.read)

        #expect(route.jumps.count == JumpList.maxCount)
        #expect(Self.error(nine, ConnectionRequest(target: try Self.target("web"))) == (try Self.rejected(.tooManyJumps, at: .jump(0), "a")))
        #expect(nine.asked == ["web", "a"])
    }

    @Test("Refuses a jump with a user of a domain, by its place on the way", arguments: [
        (["web": "a,b,c"], "b", 1), (["web": "a,b", "a": "x"], "b", 2), (["web": "a"], "a", 0),
    ])
    func refusesDomainUser(jumps: [String: String], host: String, index: Int) throws {
        let configuration = Configuration(jumps, users: [host: #"EMPRESA\ana"#])

        let error = Self.error(configuration, ConnectionRequest(target: try Self.target("web")))

        #expect(error == (try Self.rejected(.domainUserAtJump, at: .jump(index), host)))
    }

    @Test("Needs the command of the server reached first and of no other, and says whose it is", arguments: [
        (["web": "a,b"], "a", PromptRequest.Origin.jump(0)), (["web": "a,b"], "b", nil), (["web": "a,b"], "web", nil),
        (["web": "b", "b": "a"], "a", .jump(0)), ([:], "web", .destination),
    ])
    func needsCommandOfFirst(jumps: [String: String], host: String, origin: PromptRequest.Origin?) throws {
        let command = ProxyCommand(template: [0x61], command: [0x62])

        let route = try Route.resolve(
            ConnectionRequest(target: try Self.target("web")), by: Configuration(jumps, commands: [host: command]).read
        )

        #expect(route.command == origin.map { ProxyCommandRequest(command: command, origin: $0) })
    }

    @Test("Says at which server the configuration was refused, and gives any other error as it is")
    func saysWhereItWasRefused() throws {
        struct Other: Error {}
        func reading(_ host: String, _ error: any Error) throws -> any Error {
            let configuration = Configuration(["web": "a,b"])
            let request = ConnectionRequest(target: try Self.target("web"))
            let result = Result {
                try Route.resolve(request) { request in
                    guard request.target.host != host else {
                        throw error
                    }
                    return try configuration.read(request)
                }
            }
            guard case .failure(let thrown) = result else {
                return Other()
            }
            return thrown
        }

        #expect(try reading("web", ResolveError.proxyCommand(.tooLong)) as? ConnectionError == (try Self.rejected(.proxyCommand(.tooLong), at: .destination)))
        #expect(try reading("a", ResolveError.proxyCommand(.tooLong)) as? ConnectionError == (try Self.rejected(.proxyCommand(.tooLong), at: .jump(0), "a")))
        #expect(try reading("b", ResolveError.outputTooLarge) as? ConnectionError == (try Self.rejected(.outputTooLarge, at: .jump(1), "b")))
        #expect(try reading("b", ResolveError.cancelled) as? ConnectionError == ConnectionError(reason: .cancelled, exit: nil, lines: []))
        #expect(try reading("b", TransportError.closed) as? TransportError == .closed)
    }
}
