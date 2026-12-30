// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core

@Suite("Options bound from the ssh configuration")
struct BoundOptionsTests {
    private typealias Dump = [(key: String, value: [UInt8])]

    // As `ssh -F none -G -- 192.168.1.10` writes it on this Mac, shortened.
    private static let baselineLines: [(String, String)] = [
        ("host", "192.168.1.10"),
        ("user", "eloy"),
        ("hostname", "192.168.1.10"),
        ("port", "22"),
        ("addressfamily", "any"),
        ("compression", "no"),
        ("identitiesonly", "no"),
        ("kbdinteractiveauthentication", "yes"),
        ("passwordauthentication", "yes"),
        ("pubkeyauthentication", "true"),
        ("connectionattempts", "1"),
        ("numberofpasswordprompts", "3"),
        ("ciphers", "chacha20-poly1305@openssh.com,aes128-gcm@openssh.com,aes256-ctr"),
        ("hostkeyalgorithms", "ssh-ed25519,ecdsa-sha2-nistp256,rsa-sha2-512"),
        ("kexalgorithms", "mlkem768x25519-sha256,curve25519-sha256"),
        ("casignaturealgorithms", "ssh-ed25519,rsa-sha2-512"),
        ("macs", "umac-64-etm@openssh.com,hmac-sha2-256"),
        ("pubkeyacceptedalgorithms", "ssh-ed25519,rsa-sha2-512"),
        ("identityfile", "~/.ssh/id_rsa"),
        ("identityfile", "~/.ssh/id_ed25519"),
        ("globalknownhostsfile", "/etc/ssh/ssh_known_hosts /etc/ssh/ssh_known_hosts2"),
        ("userknownhostsfile", "/Users/someone/.ssh/known_hosts /Users/someone/.ssh/known_hosts2"),
        ("addkeystoagent", "false"),
        ("connecttimeout", "none"),
        ("stricthostkeychecking", "ask"),
        ("hashknownhosts", "no"),
        ("revokedhostkeys", "none"),
    ]

    private static func dump(_ lines: [(String, String)]) -> Dump {
        lines.map { (key: $0.0, value: Array($0.1.utf8)) }
    }

    private static var baseline: Dump {
        dump(baselineLines)
    }

    // The baseline with the lines of each key given in place of its own, and those of new keys at the end.
    private static func configured(_ changes: [(String, [String])]) -> Dump {
        var lines = baselineLines
        for (key, values) in changes {
            let at = lines.firstIndex { $0.0 == key } ?? lines.endIndex
            lines.removeAll { $0.0 == key }
            lines.insert(contentsOf: values.map { (key, $0) }, at: min(at, lines.endIndex))
        }
        return dump(lines)
    }

    private static func configured(_ key: String, _ values: String...) -> Dump {
        configured([(key, values)])
    }

    private static let target = try! ConnectionTarget(parsing: "192.168.1.10")

    private static func bind(
        _ configured: Dump,
        baseline: Dump = baseline,
        request: ConnectionRequest = ConnectionRequest(target: target)
    ) throws -> ResolvedHost {
        try BoundOptions.bind(configured: configured, baseline: baseline, request: request)
    }

    private static func option(_ key: String, _ value: String) -> BoundOption {
        BoundOption(key: key, value: value)
    }

    @Test("Has the closed list it says, and no other key")
    func hasClosedList() {
        #expect(BoundOptions.keys == [
            "hostname", "user", "port",
            "identityfile", "certificatefile", "identitiesonly", "identityagent",
            "pubkeyauthentication", "passwordauthentication", "kbdinteractiveauthentication",
            "preferredauthentications", "numberofpasswordprompts",
            "ciphers", "macs", "kexalgorithms", "hostkeyalgorithms", "pubkeyacceptedalgorithms", "casignaturealgorithms",
            "compression", "addressfamily", "connecttimeout", "connectionattempts",
            "hostkeyalias", "stricthostkeychecking", "hashknownhosts", "revokedhostkeys",
            "proxyjump", "proxycommand",
        ])
    }

    @Test("Passes no option when the configuration changes nothing, and takes the account of ssh")
    func passesNothingUnchanged() throws {
        let resolved = try Self.bind(Self.baseline)

        #expect(resolved.options.isEmpty)
        #expect(resolved.unapplied.isEmpty)
        #expect(resolved.jumps.isEmpty)
        #expect(resolved.account == (try ServerAccount(user: "eloy", host: "192.168.1.10", port: 22)))
        #expect(!resolved.differs(from: Self.target))
    }

    @Test("Uses the host, the user and the port the configuration gives, as the destination and not as options")
    func usesHostUserAndPort() throws {
        let resolved = try Self.bind(Self.configured([
            ("hostname", ["10.20.0.5"]), ("user", ["root"]), ("port", ["2222"]),
        ]))

        #expect(resolved.account == (try ServerAccount(user: "root", host: "10.20.0.5", port: 2222)))
        #expect(resolved.options.isEmpty)
        #expect(resolved.unapplied.isEmpty)
    }

    @Test("Takes a user of a domain from the configuration, for the destination and for its jump")
    func takesDomainUsers() throws {
        let resolved = try Self.bind(Self.configured([("user", [#"EMPRESA\ana"#]), ("proxyjump", [#"EMPRESA\luis@bastion:2200"#])]))

        #expect(resolved.account.user == #"EMPRESA\ana"#)
        #expect(resolved.jumps == [try ConnectionTarget(user: #"EMPRESA\luis"#, host: "bastion", port: 2200)])
    }

    @Test("Takes an IPv6 address as the host")
    func takesIPv6Host() throws {
        let resolved = try Self.bind(Self.configured("hostname", "fe80::1%en0"))

        #expect(resolved.account.host == "fe80::1%en0")
    }

    @Test("Refuses a host, a user or a port that are not safe to give ssh", arguments: [
        ("hostname", "pwn;touch x"), ("hostname", "-oProxyCommand=pwn"), ("hostname", ""), ("hostname", "pwn host"),
        ("user", "x;touch pwn"), ("user", "-pwn"), ("user", ""), ("user", "pwn$(id)"),
        ("user", #"\pwn"#), ("user", #"pwn\"#), ("user", #"A\B\pwn"#),
        ("port", "0"), ("port", "65536"), ("port", "22pwn"), ("port", ""), ("port", "-1"), ("port", "99999999999999999999"),
    ])
    func refusesUnsafeDestination(key: String, value: String) {
        #expect(throws: ResolveError.invalidValue(option: key)) {
            try Self.bind(Self.configured(key, value))
        }
    }

    @Test("Refuses an output without a host, a user or a port, or with two of one", arguments: ["hostname", "user", "port"])
    func refusesMissingDestination(key: String) {
        #expect(throws: ResolveError.outputMalformed) {
            try Self.bind(Self.configured([(key, [])]))
        }
        #expect(throws: ResolveError.outputMalformed) {
            try Self.bind(Self.configured([(key, ["1", "2"])]))
        }
    }

    @Test("Refuses an output where a changed option of the list has no line, or two of one that takes one", arguments: [
        ("identitiesonly", [] as [String]), ("identitiesonly", ["yes", "no"]), ("connecttimeout", ["5", "6"]),
        ("proxyjump", ["a", "b"]), ("identityfile", []), ("hostkeyalgorithms", ["ssh-ed25519", "rsa-sha2-512"]),
    ])
    func refusesWrongLineCount(key: String, values: [String]) {
        #expect(throws: ResolveError.outputMalformed) {
            try Self.bind(Self.configured([(key, values)]))
        }
    }

    @Test("Passes each value that passes its rule as it is", arguments: [
        ("identitiesonly", "yes"),
        ("compression", "yes"),
        ("passwordauthentication", "no"),
        ("kbdinteractiveauthentication", "no"),
        ("pubkeyauthentication", "false"),
        ("pubkeyauthentication", "unbound"),
        ("pubkeyauthentication", "host-bound"),
        ("identityagent", "none"),
        ("identityagent", "SSH_AUTH_SOCK"),
        ("identityagent", "/Users/a/agent.sock"),
        ("identityagent", "~/agent.sock"),
        ("ciphers", "aes128-ctr,aes256-gcm@openssh.com"),
        ("macs", "hmac-sha2-512"),
        ("kexalgorithms", "curve25519-sha256@libssh.org,diffie-hellman-group14-sha256"),
        ("pubkeyacceptedalgorithms", "+ssh-rsa"),
        ("casignaturealgorithms", "ssh-ed25519"),
        ("addressfamily", "inet"),
        ("addressfamily", "inet6"),
        ("connecttimeout", "0"),
        ("connecttimeout", "3600"),
        ("connectionattempts", "100"),
        ("numberofpasswordprompts", "0"),
        ("numberofpasswordprompts", "10"),
        ("preferredauthentications", "publickey,password"),
        ("preferredauthentications", "keyboard-interactive"),
        ("preferredauthentications", "PublicKey"),
        ("certificatefile", "/Users/a/id-cert.pub"),
        ("identityfile", "%d/.ssh/id_work"),
        ("hashknownhosts", "yes"),
        ("revokedhostkeys", "/Users/a/.ssh/revoked keys"),
    ])
    func passesValidValue(key: String, value: String) throws {
        let resolved = try Self.bind(Self.configured(key, value))

        #expect(resolved.options == [Self.option(key, value)])
        #expect(resolved.unapplied.isEmpty)
    }

    @Test("Refuses each value that does not pass its rule, and the connection is not tried", arguments: [
        ("identitiesonly", "true"), ("identitiesonly", "YES"), ("identitiesonly", ""),
        ("compression", "maybe"), ("compression", "true"),
        ("passwordauthentication", "true"), ("kbdinteractiveauthentication", "false"),
        ("pubkeyauthentication", "yes"), ("pubkeyauthentication", "no"), ("pubkeyauthentication", "pwn"),
        ("identityagent", "$HOME/pwn"), ("identityagent", "pwn/agent"), ("identityagent", ""), ("identityagent", "~pwn/agent"),
        ("ciphers", "aes128-ctr aes256-ctr"), ("ciphers", "pwn;touch"), ("ciphers", ""), ("ciphers", "aes*"),
        ("macs", "hmac sha2"), ("kexalgorithms", "a$(pwn)"), ("pubkeyacceptedalgorithms", "ssh-rsa\""),
        ("casignaturealgorithms", "pwn/x"), ("hostkeyalgorithms", "ssh-ed25519 pwn"), ("hostkeyalgorithms", ""),
        ("addressfamily", "INET"), ("addressfamily", "pwn"),
        ("connecttimeout", "3601"), ("connecttimeout", "-1"), ("connecttimeout", "10s"), ("connecttimeout", ""),
        ("connecttimeout", "99999999999999999999"),
        ("connectionattempts", "0"), ("connectionattempts", "101"), ("connectionattempts", "pwn"),
        ("numberofpasswordprompts", "11"), ("numberofpasswordprompts", "-1"),
        ("preferredauthentications", "a;pwn"), ("preferredauthentications", "a,,b"), ("preferredauthentications", ",a"),
        ("preferredauthentications", "a,"), ("preferredauthentications", ""), ("preferredauthentications", "public key"),
        ("preferredauthentications", "pwn2"),
        ("identityfile", ""), ("certificatefile", ""),
        ("proxyjump", "pwn;touch x"), ("proxyjump", "-oProxyCommand=pwn"),
        ("hashknownhosts", "true"), ("hashknownhosts", "YES"), ("hashknownhosts", ""),
        ("revokedhostkeys", ""), ("revokedhostkeys", "/Users/a/${HOME}/revoked"), ("revokedhostkeys", "${HOME}"),
        ("identityagent", "/Users/a/${HOME}/agent"), ("identityagent", "~/${X}"),
    ])
    func refusesInvalidValue(key: String, value: String) {
        #expect(throws: ResolveError.invalidValue(option: key)) {
            try Self.bind(Self.configured(key, value))
        }
    }

    @Test("Refuses a value with a control character, whatever its option", arguments: [
        ("identityfile", "/Users/a/id\rpwn"), ("identityagent", "/tmp/a\npwn"), ("user", "root\u{7F}"),
        ("ciphers", "aes128-ctr\u{1B}[2J"), ("certificatefile", "/a/\u{0}b"), ("identityfile", "/Users/a/id\u{7F}pwn"),
    ])
    func refusesControlCharacter(key: String, value: String) {
        #expect(throws: ResolveError.invalidValue(option: key)) {
            try Self.bind(Self.configured(key, value))
        }
    }

    @Test("Refuses a value that is not UTF-8")
    func refusesBytesThatAreNotText() {
        var configured = Self.configured("identityfile", "/Users/a/id")
        let index = configured.firstIndex { $0.key == "identityfile" }!
        configured[index].value += [0xFF]

        #expect(throws: ResolveError.invalidValue(option: "identityfile")) {
            try Self.bind(configured)
        }
    }

    @Test("Takes a value of 4,096 bytes, and refuses one of 4,097")
    func refusesLongValue() throws {
        let longest = "/" + String(repeating: "a", count: 4095)

        #expect(try Self.bind(Self.configured("identityagent", longest)).options == [Self.option("identityagent", longest)])
        #expect(throws: ResolveError.invalidValue(option: "identityagent")) {
            try Self.bind(Self.configured("identityagent", longest + "a"))
        }
    }

    @Test("Takes 32 keys, and refuses 33", arguments: ["identityfile", "certificatefile"])
    func refusesManyKeys(key: String) throws {
        let keys = (1...33).map { "/Users/a/key\($0)" }

        #expect(try Self.bind(Self.configured([(key, Array(keys.prefix(32)))])).options.count == 32)
        #expect(throws: ResolveError.invalidValue(option: key)) {
            try Self.bind(Self.configured([(key, keys)]))
        }
    }

    @Test("Passes every key file the configuration gives, one option each, as ssh -G writes them")
    func passesKeyFiles() throws {
        let resolved = try Self.bind(Self.configured([
            ("identityfile", ["/Users/a/my keys/id", "%d/.ssh/id_%h", "~/.ssh/id_work"]),
            ("certificatefile", ["/Users/a/id-cert.pub"]),
            ("identitiesonly", ["yes"]),
        ]))

        #expect(resolved.options == [
            Self.option("identityfile", "/Users/a/my keys/id"),
            Self.option("identityfile", "%d/.ssh/id_%h"),
            Self.option("identityfile", "~/.ssh/id_work"),
            Self.option("certificatefile", "/Users/a/id-cert.pub"),
            Self.option("identitiesonly", "yes"),
        ])
    }

    @Test("Puts the names %n and %k stand for in the paths of keys and certificates, with their percent signs doubled, and leaves the rest to ssh", arguments: [
        ("/k/%n", nil, "/k/web"),
        ("/k/%k", nil, "/k/web"),
        ("/k/%n-%k", "alias", "/k/web-alias"),
        ("/k/%k", "a%nb", "/k/a%%nb"),
        ("/k/%%n", nil, "/k/%%n"),
        ("/k/%%%n", nil, "/k/%%web"),
        ("/k/%%%%k", nil, "/k/%%%%k"),
        ("%d/%u/%h_%r_%p_%i_%L_%l", nil, "%d/%u/%h_%r_%p_%i_%L_%l"),
        ("/k/%j%C", nil, "/k/%j%C"),
        ("/k/100%", nil, "/k/100%"),
        ("${HOME}/%n", nil, "${HOME}/web"),
    ] as [(String, String?, String)])
    func replacesNames(path: String, alias: String?, given: String) throws {
        let request = ConnectionRequest(target: try ConnectionTarget(parsing: "web"))
        for key in ["identityfile", "certificatefile"] {
            let configured = Self.configured([(key, [path])] + (alias.map { [("hostkeyalias", [$0])] } ?? []))

            let resolved = try Self.bind(configured, request: request)

            #expect(resolved.options == [Self.option(key, given)] + (alias.map { [Self.option("hostkeyalias", $0)] } ?? []))
            #expect(resolved.unapplied.isEmpty)
        }
    }

    @Test("Refuses a path of a key that the names make too long")
    func refusesPathMadeTooLong() throws {
        let names = String(repeating: "%k", count: 20)
        #expect(throws: ResolveError.invalidValue(option: "identityfile")) {
            try Self.bind(Self.configured([("identityfile", ["/k/" + names]), ("hostkeyalias", [String(repeating: "a", count: 253)])]))
        }
    }

    @Test("Gives the name of the key of the server to ssh and to the account, which is known by it")
    func bindsHostKeyAlias() throws {
        let resolved = try Self.bind(Self.configured("hostkeyalias", "web-01"))

        #expect(resolved.options == [Self.option("hostkeyalias", "web-01")])
        #expect(resolved.unapplied.isEmpty)
        #expect(resolved.account.hostKeyAlias == "web-01")
        #expect(resolved.account.knownHostsName == "web-01")
        #expect(try Self.bind(Self.baseline).account.hostKeyAlias == nil)
    }

    @Test("Takes a name of the key of the server with a port, as ssh saves that of a server on another")
    func bindsHostKeyAliasWithPort() throws {
        let resolved = try Self.bind(Self.configured("hostkeyalias", "[localhost]:2200"))

        #expect(resolved.options == [Self.option("hostkeyalias", "[localhost]:2200")])
        #expect(resolved.account.knownHostsName == "[localhost]:2200")
        #expect(resolved.account.nameInQuestions == "[localhost]:2200")
    }

    private static let otherAliases = [
        "${HOME}", "$", "{HOME}", "a b", "-x", "a,b", "*", "a\"b", "", "!a", "a;b",
        "clientes/web-01", "web+1", "web01,web02", "root@web-01", "web~1", "${x}", "a\nb", "a\u{1B}[2Jb", "caf\u{E9}",
        String(repeating: "a", count: BoundOptions.maxValueLength + 1),
        "[localhost]", "[localhost]:", "[localhost]:0", "[localhost]:02200", "[localhost]:65536", "[localhost]:2200 ", "[localhost", "[]:22",
        "[a,b]:22", "[*]:22", "[-x]:22", "[a]b:22", "localhost]:22", "localhost:22 x",
    ].map { Array($0.utf8) } + [[0x77, 0xE9, 0x62], [0x77, 0x00, 0x62]]

    private static func withAlias(_ alias: [UInt8], _ changes: [(String, [String])] = []) -> Dump {
        configured(changes) + [(key: "hostkeyalias", value: alias)]
    }

    @Test("Does not apply a name of the key of the server that is neither a host nor a host with a port as ssh writes it, and tells only its option",
          arguments: otherAliases)
    func appliesNoOtherAlias(alias: [UInt8]) throws {
        let resolved = try Self.bind(Self.withAlias(alias, [("ciphers", ["aes256-ctr"]), ("identityfile", ["/k/%n"])]))

        #expect(resolved.account == (try ServerAccount(user: "eloy", host: "192.168.1.10", port: 22)))
        #expect(resolved.account.knownHostsName == "192.168.1.10")
        #expect(resolved.unapplied == ["hostkeyalias"])
        #expect(resolved.options == [Self.option("identityfile", "/k/192.168.1.10"), Self.option("ciphers", "aes256-ctr")])
    }

    @Test("Refuses a name of the key of the server that is not applied when the path of a key or of a certificate has it",
          arguments: ["identityfile", "certificatefile"], [Array("clientes/web-01".utf8), Array("${x}".utf8), [0x77, 0xE9]])
    func refusesPathWithOtherAlias(key: String, alias: [UInt8]) throws {
        #expect(throws: ResolveError.invalidValue(option: "hostkeyalias")) {
            try Self.bind(Self.withAlias(alias, [(key, ["/k/%k"])]))
        }
        #expect(try Self.bind(Self.withAlias(alias, [(key, ["/k/%%k"])])).options == [Self.option(key, "/k/%%k")])
        let request = ConnectionRequest(target: Self.target, identityFile: "/k/site")
        #expect(try Self.bind(Self.withAlias(alias, [(key, ["/k/%k"])]), request: request).unapplied == ["hostkeyalias"])
    }

    @Test("Refuses two lines for the name of the key of the server")
    func refusesTwoAliases() {
        for aliases in [["a", "b"], ["a", "a/b"], ["a/b", "a/b"]] {
            #expect(throws: ResolveError.outputMalformed) {
                try Self.bind(Self.configured([("hostkeyalias", aliases)]))
            }
        }
    }

    @Test("Does not apply a path of a key that depends on the jump when there is one, and names the option; the other paths go", arguments: ["%j", "%C"], [true, false])
    func appliesNoPathOfTheJump(token: String, ofSite: Bool) throws {
        let jump = try ConnectionTarget(parsing: "bastion")
        let request = ConnectionRequest(target: Self.target, jumps: ofSite ? [jump] : [])
        let resolved = try Self.bind(Self.configured([
            ("identityfile", ["/k/\(token)", "/k/%%j%%C", "/k/%n"]), ("certificatefile", ["/k/a%n\(token)-cert.pub"]),
        ] + (ofSite ? [] : [("proxyjump", ["bastion"])])), request: request)

        #expect(resolved.options == [Self.option("identityfile", "/k/%%j%%C"), Self.option("identityfile", "/k/192.168.1.10")])
        #expect(resolved.unapplied == ["certificatefile", "identityfile"])
        #expect(resolved.jumps == [jump])
    }

    @Test("Leaves the key of the site as it is, whatever names its path seems to have")
    func leavesKeyOfSite() throws {
        let request = ConnectionRequest(target: Self.target, identityFile: "/k/%n%k%j", jumps: [Self.target])

        let resolved = try Self.bind(Self.configured([("hostkeyalias", ["other"]), ("identityfile", ["/k/%j"])]), request: request)

        #expect(resolved.options == [
            Self.option("identityfile", "/k/%%n%%k%%j"), Self.option("identitiesonly", "yes"), Self.option("hostkeyalias", "other"),
        ])
        #expect(resolved.unapplied.isEmpty)
    }

    @Test("Uses only the key of the site, with its percent signs doubled and only that key offered, in place of those of the configuration")
    func usesKeyOfSite() throws {
        let request = ConnectionRequest(target: Self.target, identityFile: "/Users/a/keys/100%/id")
        let resolved = try Self.bind(Self.configured([
            ("identityfile", ["/Users/a/other"]), ("certificatefile", ["/Users/a/other-cert.pub"]), ("identitiesonly", ["no"]),
        ]), request: request)

        #expect(resolved.options == [
            Self.option("identityfile", "/Users/a/keys/100%%/id"),
            Self.option("identitiesonly", "yes"),
        ])
    }

    @Test("Uses the key of the site also when the configuration sets no key")
    func usesKeyOfSiteAlone() throws {
        let request = ConnectionRequest(target: Self.target, identityFile: "/Users/a/id")

        #expect(try Self.bind(Self.baseline, request: request).options == [
            Self.option("identityfile", "/Users/a/id"), Self.option("identitiesonly", "yes"),
        ])
    }

    @Test("Refuses a key of the site that is empty, has a control character or has ${, which ssh would expand", arguments: [
        "", "/Users/a/id\npwn", "/Users/a/${HOME}/id",
    ])
    func refusesBadKeyOfSite(path: String) {
        #expect(throws: ResolveError.invalidValue(option: "identityfile")) {
            try Self.bind(Self.baseline, request: ConnectionRequest(target: Self.target, identityFile: path))
        }
    }

    @Test("Refuses servers it does not know without asking only when the configuration says so, and names any other value as not applied", arguments: [
        ("true", true, [] as [String]),
        ("false", false, ["stricthostkeychecking"]),
        ("accept-new", false, ["stricthostkeychecking"]),
        ("ask", false, []),
        ("yes", false, ["stricthostkeychecking"]),
    ])
    func bindsStrictHostKeyChecking(value: String, refuses: Bool, unapplied: [String]) throws {
        let resolved = try Self.bind(Self.configured("stricthostkeychecking", value))

        #expect(resolved.strictHostKeyChecking == refuses)
        #expect(resolved.unapplied == unapplied)
        #expect(resolved.options.isEmpty)
    }

    @Test("Asks about servers it does not know when the configuration does not say otherwise")
    func asksAboutUnknownServersByDefault() throws {
        #expect(!(try Self.bind(Self.baseline)).strictHostKeyChecking)
    }

    @Test("Passes the socket of the agent with its percent signs doubled, since ssh -G has expanded it and ssh would again")
    func doublesPercentOfAgent() throws {
        let resolved = try Self.bind(Self.configured("identityagent", "/tmp/100%/agent"))

        #expect(resolved.options == [Self.option("identityagent", "/tmp/100%%/agent")])
    }

    @Test("Passes the file of revoked keys with its percent signs doubled, since ssh -G has expanded it and ssh would again")
    func doublesPercentOfRevokedKeys() throws {
        let resolved = try Self.bind(Self.configured("revokedhostkeys", "/Users/a/100%/revoked"))

        #expect(resolved.options == [Self.option("revokedhostkeys", "/Users/a/100%%/revoked")])
    }

    @Test("Tells whether ssh asks again for a password it was refused: with the three tries of ssh, or two or more", arguments: [
        ("0", false), ("1", false), ("2", true), ("10", true),
    ])
    func tellsWhetherPasswordIsAskedAgain(prompts: String, asksAgain: Bool) throws {
        #expect(try Self.bind(Self.configured("numberofpasswordprompts", prompts)).asksPasswordAgain == asksAgain)
        #expect(try Self.bind(Self.baseline).asksPasswordAgain)
    }

    @Test("Passes the options in the order of the closed list")
    func passesInOrder() throws {
        let resolved = try Self.bind(Self.configured([
            ("connecttimeout", ["7"]), ("ciphers", ["aes256-ctr"]), ("identitiesonly", ["yes"]), ("compression", ["yes"]),
        ]))

        #expect(resolved.options.map(\.key) == ["identitiesonly", "ciphers", "compression", "connecttimeout"])
    }

    @Test("Passes the host key algorithms so that ssh keeps preferring the kind of key it knows", arguments: [
        ("ssh-ed25519,ecdsa-sha2-nistp256,rsa-sha2-512,ssh-rsa,ssh-dss", "+ssh-rsa,ssh-dss"),
        ("ssh-ed25519,rsa-sha2-512", "-ecdsa-sha2-nistp256"),
        ("rsa-sha2-512", "-ssh-ed25519,ecdsa-sha2-nistp256"),
        ("ssh-rsa,ssh-ed25519,ecdsa-sha2-nistp256,rsa-sha2-512", "ssh-rsa,ssh-ed25519,ecdsa-sha2-nistp256,rsa-sha2-512"),
        ("rsa-sha2-512,ssh-ed25519", "rsa-sha2-512,ssh-ed25519"),
        ("ssh-ed25519,rsa-sha2-512,ssh-rsa", "ssh-ed25519,rsa-sha2-512,ssh-rsa"),
        ("ssh-ed25519,ecdsa-sha2-nistp256,rsa-sha2-512,ssh-ed25519", "ssh-ed25519,ecdsa-sha2-nistp256,rsa-sha2-512,ssh-ed25519"),
        ("ssh-ed25519,ecdsa-sha2-nistp256,rsa-sha2-512,ssh-rsa,ssh-rsa", "ssh-ed25519,ecdsa-sha2-nistp256,rsa-sha2-512,ssh-rsa,ssh-rsa"),
        ("ssh-ed25519,rsa-sha2-512,rsa-sha2-512", "ssh-ed25519,rsa-sha2-512,rsa-sha2-512"),
        ("ecdsa-sha2-nistp256,ssh-ed25519,rsa-sha2-512,ssh-rsa", "ecdsa-sha2-nistp256,ssh-ed25519,rsa-sha2-512,ssh-rsa"),
    ])
    func passesHostKeyAlgorithms(configured: String, passed: String) throws {
        let resolved = try Self.bind(Self.configured("hostkeyalgorithms", configured))

        #expect(resolved.options == [Self.option("hostkeyalgorithms", passed)])
    }

    @Test("Tells whether ssh asks for the keys of the server before it has one: unless it is given a whole list of algorithms", arguments: [
        (nil, true), ("ssh-ed25519,ecdsa-sha2-nistp256,rsa-sha2-512,ssh-rsa", true), ("rsa-sha2-512", true), ("rsa-sha2-512,ssh-ed25519", false),
    ] as [(String?, Bool)])
    func tellsWhetherItAsksEarly(algorithms: String?, early: Bool) throws {
        let resolved = try Self.bind(algorithms.map { Self.configured("hostkeyalgorithms", $0) } ?? Self.configured("ciphers", "aes256-ctr"))

        #expect(resolved.asksForKeysEarly == early)
    }

    @Test("Takes the jump of the configuration, by its rules")
    func takesJumpOfConfiguration() throws {
        let resolved = try Self.bind(Self.configured("proxyjump", "admin@bastion.example.com:2222"))

        #expect(resolved.jumps == [try ConnectionTarget(parsing: "admin@bastion.example.com:2222")])
        #expect(resolved.options.isEmpty)
        #expect(resolved.unapplied.isEmpty)
    }

    @Test("Takes the several jumps of the configuration in their order, with blanks around them")
    func takesSeveralJumps() throws {
        let resolved = try Self.bind(Self.configured("proxyjump", "admin@a:22, b,[::1]:2200"))

        #expect(resolved.jumps.map(\.text) == ["admin@a:22", "b", "[::1]:2200"])
        #expect(resolved.unapplied.isEmpty)
    }

    @Test("Refuses a list of jumps with one that is not a place, with one twice or with more than eight", arguments: [
        (",", ResolveError.invalidValue(option: "proxyjump")),
        ("a,%r@b", .invalidValue(option: "proxyjump")),
        ("a,ssh://b", .invalidValue(option: "proxyjump")),
        ("a,b,A", .jumpLoop),
        ("a,b,c,d,e,f,g,h,i", .tooManyJumps),
    ])
    func refusesListOfJumps(value: String, error: ResolveError) {
        #expect(throws: error) {
            try Self.bind(Self.configured("proxyjump", value))
        }
    }

    @Test("Takes the jumps of the site over the proxy command of the configuration, and names it as not applied")
    func prefersJumpOfSiteToProxyCommand() throws {
        let jump = try ConnectionTarget(parsing: "root@site-bastion")

        let resolved = try Self.bind(Self.configured("proxycommand", "touch /tmp/x"), request: ConnectionRequest(target: Self.target, jumps: [jump]))

        #expect(resolved.jumps == [jump])
        #expect(resolved.options.isEmpty)
        #expect(resolved.unapplied == ["proxycommand"])
    }

    @Test("Does not apply the time to connect behind a jump, and names it, but still refuses one that does not pass", arguments: [true, false])
    func appliesNoTimeoutBehindJump(ofSite: Bool) throws {
        let request = ConnectionRequest(target: Self.target, jumps: ofSite ? [try ConnectionTarget(parsing: "a")] : [])
        let jump = ofSite ? [] : [("proxyjump", ["a"])]

        let resolved = try Self.bind(Self.configured([("connecttimeout", ["5"])] + jump), request: request)
        let direct = try Self.bind(Self.configured("connecttimeout", "5"))

        #expect(resolved.options.isEmpty)
        #expect(resolved.unapplied == ["connecttimeout"])
        #expect(direct.options == [Self.option("connecttimeout", "5")])
        #expect(throws: ResolveError.invalidValue(option: "connecttimeout")) {
            try Self.bind(Self.configured([("connecttimeout", ["99999"])] + jump), request: request)
        }
    }

    @Test("Takes the jump of the site over that of the configuration")
    func prefersJumpOfSite() throws {
        let jump = try ConnectionTarget(parsing: "root@site-bastion")
        let request = ConnectionRequest(target: Self.target, jumps: [jump])

        #expect(try Self.bind(Self.configured("proxyjump", "config-bastion"), request: request).jumps == [jump])
        #expect(try Self.bind(Self.baseline, request: request).jumps == [jump])
    }

    @Test("Takes the command of the configuration, as it is written and with the values of the server in it, and gives no option for it")
    func takesProxyCommand() throws {
        let text = "nc\t-X 5 %h %p %n %r"

        let resolved = try Self.bind(Self.configured([
            ("proxycommand", [text]), ("hostname", ["10.20.0.5"]), ("port", ["2222"]), ("user", ["root"]), ("connecttimeout", ["5"]),
        ]))

        #expect(resolved.proxyCommand == ProxyCommand(
            template: Array(text.utf8), command: Array("nc\t-X 5 10.20.0.5 2222 \(Self.target.host) root".utf8)
        ))
        #expect(resolved.isBehindHelper)
        #expect(resolved.jumps.isEmpty)
        #expect(resolved.options.isEmpty)
        #expect(resolved.unapplied == ["connecttimeout"])
    }

    @Test("Goes through no command when the configuration sets none, or turns it off")
    func takesNoProxyCommand() throws {
        for resolved in [try Self.bind(Self.baseline), try Self.bind(Self.configured("proxycommand", "none"))] {
            #expect(resolved.proxyCommand == nil)
            #expect(!resolved.isBehindHelper)
            #expect(resolved.options.isEmpty)
            #expect(resolved.unapplied.isEmpty)
        }
        #expect(try Self.bind(Self.configured("proxycommand", "none x")).proxyCommand != nil)
    }

    @Test("Takes a jump written as a command for a jump, and says so")
    func takesJumpWrittenAsCommand() throws {
        let resolved = try Self.bind(Self.configured([("proxycommand", ["ssh -W %h:%p ana@gate"]), ("connecttimeout", ["5"])]))
        let usual = try Self.bind(Self.configured("proxyjump", "ana@gate"))

        #expect(resolved.jumps == [try ConnectionTarget(parsing: "ana@gate")])
        #expect(resolved.jumpIsFromCommand)
        #expect(resolved.proxyCommand == nil)
        #expect(resolved.unapplied == ["connecttimeout"])
        #expect(usual.jumps == resolved.jumps)
        #expect(!usual.jumpIsFromCommand)
    }

    @Test("Refuses a command that cannot be run, and says why", arguments: [
        ([("proxycommand", ["-"])], .standardStreams),
        ([("proxycommand", ["nc %h"]), ("proxyusefdpass", ["yes"])], .passesDescriptor),
        ([("proxycommand", ["ssh -W %h:%p gate"]), ("proxyusefdpass", ["yes"])], .passesDescriptor),
        ([("proxycommand", ["nc %k"])], .unknownToken),
        ([("proxycommand", ["nc %h"]), ("hostname", ["fe80::1%en0"])], .unsafeValue(token: "%h")),
        ([("proxycommand", ["nc %r"]), ("user", [#"EMPRESA\ana"#])], .domainUser),
        ([("proxycommand", [String(repeating: "a", count: 4_097)])], .tooLong),
    ] as [([(String, [String])], ProxyCommandTemplate.Problem)])
    func refusesProxyCommand(lines: [(String, [String])], problem: ProxyCommandTemplate.Problem) {
        #expect(throws: ResolveError.proxyCommand(problem)) {
            try Self.bind(Self.configured(lines))
        }
    }

    @Test("Refuses an output with two commands, or with a command and a jump, which ssh never writes", arguments: [
        [("proxycommand", ["nc a", "nc b"])], [("proxycommand", ["nc a"]), ("proxyjump", ["b"])],
    ] as [[(String, [String])]])
    func refusesTwoWays(lines: [(String, [String])]) {
        #expect(throws: ResolveError.outputMalformed) {
            try Self.bind(Self.configured(lines))
        }
    }

    @Test("Names the options the configuration changed and that are not applied, sorted and once each")
    func namesUnapplied() throws {
        let resolved = try Self.bind(Self.configured([
            ("userknownhostsfile", ["/tmp/pwn_known_hosts"]),
            ("visualhostkey", ["yes"]),
            ("localcommand", ["touch /tmp/pwn"]),
            ("permitlocalcommand", ["yes"]),
            ("addkeystoagent", ["true"]),
            ("sendenv", ["FOO", "BAR"]),
            ("ciphers", ["aes256-ctr"]),
        ]))

        #expect(resolved.unapplied == ["addkeystoagent", "localcommand", "permitlocalcommand", "sendenv", "userknownhostsfile", "visualhostkey"])
        #expect(resolved.options == [Self.option("ciphers", "aes256-ctr")])
    }

    @Test("Does not take the name asked for an option, though an alias always differs from its host")
    func ignoresNameAsked() throws {
        #expect(try Self.bind(Self.configured("host", "raspi")).unapplied.isEmpty)
    }

    @Test("Names an option the configuration took away")
    func namesRemovedOption() throws {
        var configured = Self.baseline
        configured.removeAll { $0.key == "userknownhostsfile" }

        #expect(try Self.bind(configured).unapplied == ["userknownhostsfile"])
    }

    @Test("Does not name the variables that macOS sends, and names any other")
    func namesVariablesSentBeyondThoseOfMacOS() throws {
        let macOS = try Self.bind(Self.configured([("sendenv", ["LANG", "LC_*"])]))
        let more = try Self.bind(Self.configured([("sendenv", ["LANG", "LC_*", "FOO"])]))
        let fewer = try Self.bind(Self.configured([("sendenv", ["LANG"])]))

        #expect(macOS.unapplied.isEmpty)
        #expect(more.unapplied == ["sendenv"])
        #expect(fewer.unapplied == ["sendenv"])
    }

    @Test("Never carries the value it refused", arguments: [
        ("user", "x;touch pwn-marker"), ("identityagent", "$HOME/pwn-marker"), ("ciphers", "pwn-marker ssh"),
        ("identityfile", "/pwn-marker\r"), ("proxyjump", "pwn-marker;x"), ("connecttimeout", "pwn-marker"),
        ("proxycommand", "touch /tmp/pwn-marker %k"), ("proxyjump", "pwn-marker,b;"),
    ])
    func carriesNoValue(key: String, value: String) {
        do {
            _ = try Self.bind(Self.configured(key, value))
            Issue.record("the value was taken")
        } catch {
            let shown = String(describing: error) + String(reflecting: error)
            #expect(!shown.contains("pwn-marker"))
        }
    }

    @Test("Tells when the account is not the one the target names", arguments: [
        ("192.168.1.10", [] as [(String, [String])], false),
        ("192.168.1.10", [("hostname", ["10.0.0.1"])], true),
        ("raspi", [("hostname", ["raspi"])], false),
        ("RasPi", [("hostname", ["raspi"])], false),
        ("root@192.168.1.10:22", [("user", ["root"])], false),
        ("root@192.168.1.10", [("user", ["admin"])], true),
        ("192.168.1.10:2222", [("port", ["2222"])], false),
        ("192.168.1.10:2222", [("port", ["22"])], true),
        ("192.168.1.10", [("user", ["root"])], true),
        ("192.168.1.10", [("port", ["2222"])], true),
    ] as [(String, [(String, [String])], Bool)])
    func tellsDifference(typed: String, changes: [(String, [String])], differs: Bool) throws {
        let target = try ConnectionTarget(parsing: typed)
        var configured = Self.configured(changes)
        if let user = target.user, !changes.contains(where: { $0.0 == "user" }) {
            configured = configured.map { $0.key == "user" ? (key: "user", value: Array(user.utf8)) : $0 }
        }
        let resolved = try Self.bind(configured, request: ConnectionRequest(target: target))

        #expect(resolved.differs(from: target) == differs)
    }
}
