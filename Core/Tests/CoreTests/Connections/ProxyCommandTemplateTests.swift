// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core

@Suite("Text of a ProxyCommand")
struct ProxyCommandTemplateTests {
    private static func bytes(_ text: String) -> [UInt8] {
        Array(text.utf8)
    }

    private static func values(
        host: String = "10.0.0.5", name: String = "web-01", port: UInt16 = 2222, user: String = "ana"
    ) -> ProxyCommandTemplate.Values {
        ProxyCommandTemplate.Values(host: host, name: name, port: port, user: user)
    }

    private static func command(_ text: String, _ values: ProxyCommandTemplate.Values = values()) throws -> String {
        String(decoding: try ProxyCommandTemplate(bytes(text)).command(with: values), as: UTF8.self)
    }

    @Test("Puts the values of the server in their places, and leaves the rest byte for byte", arguments: [
        ("nc %h %p", "nc 10.0.0.5 2222"),
        ("cloudflared access ssh --hostname %n", "cloudflared access ssh --hostname web-01"),
        ("x %r@%h:%p%%h", "x ana@10.0.0.5:2222%h"),
        ("nc\t-X 5  'a b' \"$HOME\" | cat; ls # %%", "nc\t-X 5  'a b' \"$HOME\" | cat; ls # %"),
        ("ssh gate", "ssh gate"),
    ])
    func putsValues(text: String, expected: String) throws {
        #expect(try Self.command(text) == expected)
    }

    @Test("Keeps bytes that are not text as they are")
    func keepsBytes() throws {
        let text: [UInt8] = [0x61, 0x20, 0xFF, 0xC3, 0x28, 0x01, 0x0D, 0x25, 0x70]

        #expect(try ProxyCommandTemplate(text).command(with: Self.values(port: 7)) == [0x61, 0x20, 0xFF, 0xC3, 0x28, 0x01, 0x0D, 0x37])
    }

    @Test("Refuses a text that is never run", arguments: [
        ("-", .standardStreams), ("", .notOneLine), ("a\nb", .notOneLine), ("a\u{0}b", .notOneLine),
        (String(repeating: "a", count: 4_097), .tooLong),
    ] as [(String, ProxyCommandTemplate.Problem)])
    func refusesText(text: String, problem: ProxyCommandTemplate.Problem) {
        #expect(throws: problem) {
            try ProxyCommandTemplate(Self.bytes(text))
        }
    }

    @Test("Takes a text of the longest length, and refuses one that the values make longer")
    func boundsCommand() throws {
        let longest = String(repeating: "a", count: 4_096)
        let grows = String(repeating: "a", count: 4_094) + "%n"

        #expect(try Self.command(longest) == longest)
        #expect(throws: ProxyCommandTemplate.Problem.tooLong) {
            try Self.command(grows)
        }
    }

    @Test("Refuses a percent sign that starts no token it knows", arguments: ["nc %k", "nc %", "nc %H", "%d x", "%%%", "%C", "%{h}"])
    func refusesUnknownToken(text: String) {
        #expect(throws: ProxyCommandTemplate.Problem.unknownToken) {
            try Self.command(text)
        }
    }

    // Every byte of ASCII that is not a letter, a digit or one of `._-@+`.
    private static let unsafe: [String] = (0..<128).map { String(Unicode.Scalar(UInt8($0))) }.filter {
        !"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-@+".contains($0)
    } + ["é", "\u{202E}", "\u{A0}"]

    @Test("Refuses a host, a name or a user with any character that may mean something to a shell, wherever it is", arguments: unsafe)
    func refusesUnsafeValue(character: String) {
        for value in ["a\(character)b", "\(character)a", "a\(character)"] {
            #expect(throws: ProxyCommandTemplate.Problem.unsafeValue(token: "%h")) {
                try Self.command("nc %h", Self.values(host: value))
            }
            #expect(throws: ProxyCommandTemplate.Problem.unsafeValue(token: "%n")) {
                try Self.command("nc %n", Self.values(name: value))
            }
            #expect(throws: character == "\\" ? ProxyCommandTemplate.Problem.domainUser : .unsafeValue(token: "%r")) {
                try Self.command("nc %r", Self.values(user: value))
            }
        }
    }

    @Test("Refuses a value that is empty or starts with a dash, which a program would take for an option", arguments: ["", "-oProxyCommand=x", "-"])
    func refusesDash(value: String) {
        #expect(throws: ProxyCommandTemplate.Problem.unsafeValue(token: "%h")) {
            try Self.command("nc %h", Self.values(host: value))
        }
        #expect(throws: ProxyCommandTemplate.Problem.unsafeValue(token: "%n")) {
            try Self.command("nc %n", Self.values(name: value))
        }
        #expect(throws: ProxyCommandTemplate.Problem.unsafeValue(token: "%r")) {
            try Self.command("nc %r", Self.values(user: value))
        }
    }

    @Test("Takes colons only in an IPv6 address that is one, and never in a user")
    func takesColonsInAddresses() throws {
        #expect(try Self.command("nc %h %n", Self.values(host: "fe80::1", name: "::ffff:10.0.0.5")) == "nc fe80::1 ::ffff:10.0.0.5")
        for value in ["a:b", "::1::", "1:2", ":", "fe80::1%en0", "::1 "] {
            #expect(throws: ProxyCommandTemplate.Problem.unsafeValue(token: "%h")) {
                try Self.command("nc %h", Self.values(host: value))
            }
        }
        #expect(throws: ProxyCommandTemplate.Problem.unsafeValue(token: "%r")) {
            try Self.command("nc %r", Self.values(user: "::1"))
        }
    }

    @Test("Minds only the values the text asks for")
    func mindsOnlyWhatItUses() throws {
        #expect(try Self.command("nc gate %p", Self.values(host: "$(x)", name: ";", user: #"EMPRESA\ana"#)) == "nc gate 2222")
        #expect(throws: ProxyCommandTemplate.Problem.domainUser) {
            try Self.command("nc -u %r", Self.values(user: #"EMPRESA\ana"#))
        }
    }

    @Test("Takes a jump written by hand for a jump", arguments: [
        "ssh -W %h:%p gate", "/usr/bin/ssh -W %h:%p gate", "ssh -q -W %h:%p gate", "ssh -W %h:%p -q gate",
        "ssh -W [%h]:%p gate", "ssh -W '[%h]:%p' gate", "  ssh\t-W  %h:%p\tgate ",
    ])
    func takesJump(text: String) throws {
        #expect(try ProxyCommandTemplate(Self.bytes(text)).jump == (try ConnectionTarget(parsing: "gate")))
    }

    @Test("Takes the user of a jump written by hand")
    func takesUserOfJump() throws {
        #expect(try ProxyCommandTemplate(Self.bytes("ssh -W %h:%p a+b@c.d@gate-1.x")).jump
            == (try ConnectionTarget(user: "a+b@c.d", host: "gate-1.x", port: nil)))
    }

    @Test("Takes any other text for a command, however close to a jump", arguments: [
        "ssh -W %h:%p", "ssh -W %h:%p gate extra", "ssh -W %h:%p gate -q", "ssh -q -W %h:%p -q gate", "ssh -W -q %h:%p gate",
        "ssh -W %h:22 gate", "ssh -W %n:%p gate", "ssh -W \"[%h]:%p\" gate", "ssh -w %h:%p gate", "ssh -vW %h:%p gate", "ssh -W%h:%p gate",
        "ssh -p 22 -W %h:%p gate", "ssh -F x -W %h:%p gate", "ssh -W %h:%p -v gate",
        "ssh -W %h:%p gate:22", "ssh -W %h:%p [gate]", "ssh -W %h:%p [::1]:22", "ssh -W %h:%p %r@gate", "ssh -W %h:%p %h",
        "ssh -W %h:%p EMPRESA\\ana@gate", "ssh -W %h:%p 'gate'", "ssh -W %h:%p $gate", "ssh -W %h:%p -gate", "ssh -W %h:%p @gate",
        "ssh -W %h:%p ssh://gate", "ssh -W %h:%p gate;x", "ssh -W %h:%p gate #",
        "exec ssh -W %h:%p gate", "/opt/homebrew/bin/ssh -W %h:%p gate", "SSH -W %h:%p gate", "ssh gate nc %h %p",
    ])
    func takesNoOtherForJump(text: String) throws {
        #expect(try ProxyCommandTemplate(Self.bytes(text)).jump == nil)
    }

    @Test("Tells two texts apart by their bytes, though Swift takes them for equal")
    func comparesBytes() throws {
        #expect("caf\u{E9}" == "cafe\u{301}")
        #expect(try ProxyCommandTemplate(Self.bytes("caf\u{E9}")) != ProxyCommandTemplate(Self.bytes("cafe\u{301}")))
    }
}
