// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Testing
@testable import Core

@Suite("List of jumps")
struct JumpListTests {
    @Test("Reads the servers in their order, with blanks around each, and writes them back", arguments: [
        ("a", ["a"], "a"),
        (" a , ops@b:22,\t[::1]:2200 ", ["a", "ops@b:22", "[::1]:2200"], "a, ops@b:22, [::1]:2200"),
        ("u@a,v@a,a:1,a:2", ["u@a", "v@a", "a:1", "a:2"], "u@a, v@a, a:1, a:2"),
        ("a,b,c,d,e,f,g,h", ["a", "b", "c", "d", "e", "f", "g", "h"], "a, b, c, d, e, f, g, h"),
    ])
    func readsList(text: String, servers: [String], written: String) throws {
        let jumps = try JumpList.parse(text)

        #expect(jumps == (try servers.map { try ConnectionTarget(parsing: $0) }))
        #expect(JumpList.text(of: jumps) == written)
        #expect(try JumpList.parse(written) == jumps)
    }

    @Test("Writes no servers as nothing")
    func writesNone() {
        #expect(JumpList.text(of: []) == nil)
    }

    @Test("Refuses a list with a server that is not a place, twice or beyond the eighth, and says which", arguments: [
        ("", JumpList.Problem.target("", .emptyHost)),
        ("a,", .target("", .emptyHost)),
        ("a, -b", .target(" -b", .invalidHost)),
        ("a,b c", .target("b c", .invalidHost)),
        ("a;b", .target("a;b", .invalidHost)),
        ("%r@a", .target("%r@a", .invalidUser)),
        ("a, b, A", .repeated("A")),
        ("u@a:22,u@a:22", .repeated("u@a:22")),
        ("a,b,c,d,e,f,g,h,i", .tooMany),
    ])
    func refusesList(text: String, problem: JumpList.Problem) {
        #expect(throws: problem) {
            try JumpList.parse(text)
        }
    }
}
