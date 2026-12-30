// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core

struct ServerAccountTests {
    @Test("Reads an account written with its user, host and port")
    func readsText() throws {
        let account = try #require(ServerAccount(text: "eloy@host:22"))
        #expect(account.user == "eloy")
        #expect(account.host == "host")
        #expect(account.port == 22)
        #expect(account.text == "eloy@host:22")
    }

    @Test("Refuses text that lacks a part or that is not a safe target", arguments: [
        "host:22",
        "eloy@host",
        "eloy@host:0",
        "-x@host:22",
        "",
        "eloy@-host:22",
        "eloy@host:65536",
        "eloy@host:22 ",
        "eloy@host:22 web",
        "eloy@host:22 (web",
        "eloy@host:22 web)",
        "eloy@host:22 (",
        "eloy@host:22 ()",
        "eloy@host:22 (-web)",
        "eloy@host:22 (a b)",
        "eloy@host:22 (a) (b)",
        "eloy@host (web)",
        " eloy@host:22",
    ])
    func refusesText(text: String) {
        #expect(ServerAccount(text: text) == nil)
    }

    @Test("Reads and writes with the account the alias its key is known by, which tells it from the same address with none or another", arguments: [
        ("root@localhost:22", nil, "localhost"),
        ("root@localhost:2201 (web-01)", "web-01", "web-01"),
        ("root@[fe80::1%en0]:22 (::1)", "::1", "::1"),
        ("root@localhost:22 ([localhost]:2200)", "[localhost]:2200", "[localhost]:2200"),
        ("root@localhost:22 ([::1]:22)", "[::1]:22", "[::1]:22"),
    ])
    func readsAlias(text: String, alias: String?, known: String) throws {
        let account = try #require(ServerAccount(text: text))

        #expect(account.hostKeyAlias == alias)
        #expect(account.identityText == text)
        #expect(account.text == text.split(separator: " ").first.map(String.init))
        #expect(account.knownHostsName == known)
        #expect((account == ServerAccount(text: account.text)) == (alias == nil))
        #expect(account == (try ServerAccount(user: account.user, host: account.host, port: account.port, hostKeyAlias: alias)))
    }

    @Test("Writes an account with an alias as text an app that knows of none takes for no account", arguments: ["web-01", "::1", "[localhost]:2200"])
    func writesAliasForOldApps(alias: String) throws {
        let written = try ServerAccount(user: "root", host: "localhost", port: 22, hostKeyAlias: alias).identityText

        #expect((try? ConnectionTarget(parsing: written)) == nil)
    }

    @Test("Writes an IPv6 address between brackets")
    func writesIPv6() {
        #expect(ServerAccount(text: "eloy@[::1]:22")?.text == "eloy@[::1]:22")
        #expect(ServerAccount(text: "eloy@[::1]:22")?.host == "::1")
    }

    @Test("Names the account as known_hosts keeps the key of its server: the host on port 22, and between brackets with any other", arguments: [
        ("eloy@host:22", "host"),
        ("eloy@host:2222", "[host]:2222"),
        ("eloy@[::1]:22", "::1"),
        ("eloy@[::1]:2200", "[::1]:2200"),
        ("eloy@10.0.0.1:1", "[10.0.0.1]:1"),
    ])
    func namesForKnownHosts(text: String, name: String) throws {
        #expect(try #require(ServerAccount(text: text)).knownHostsName == name)
    }

    @Test("Takes the account of a target only when it has a user and a port")
    func takesTarget() throws {
        #expect(ServerAccount(try ConnectionTarget(parsing: "eloy@host:2222")) == ServerAccount(text: "eloy@host:2222"))
        #expect(ServerAccount(try ConnectionTarget(parsing: "eloy@host")) == nil)
        #expect(ServerAccount(try ConnectionTarget(parsing: "host:22")) == nil)
    }

    @Test("Applies the rules of a target to an account made from its parts")
    func checksParts() throws {
        #expect(try ServerAccount(user: "eloy", host: "::1", port: 22).text == "eloy@[::1]:22")
        #expect(throws: ConnectionTargetError.invalidUser) {
            try ServerAccount(user: "a b", host: "host", port: 22)
        }
        #expect(throws: ConnectionTargetError.emptyUser) {
            try ServerAccount(user: "", host: "host", port: 22)
        }
        #expect(throws: ConnectionTargetError.invalidHost) {
            try ServerAccount(user: "eloy", host: "-h", port: 22)
        }
        #expect(throws: ConnectionTargetError.invalidPort) {
            try ServerAccount(user: "eloy", host: "host", port: 0)
        }
        #expect(throws: ConnectionTargetError.invalidHost) {
            try ServerAccount(user: "eloy", host: "host", port: 22, hostKeyAlias: "a*")
        }
        #expect(throws: ConnectionTargetError.emptyHost) {
            try ServerAccount(user: "eloy", host: "host", port: 22, hostKeyAlias: "")
        }
    }
}
