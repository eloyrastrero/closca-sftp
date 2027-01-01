// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Browser
@testable import Core

@Suite("Comparison habits")
struct ComparisonHabitsTests {
    @Test("Starts by uploading and leaving out the usual, and keeps what each server has of its own")
    func keepsEachServer() {
        var habits = ComparisonHabits()
        #expect(habits.direction(of: "shop") == .upload && habits.exclusions(of: "shop") == .standard)

        habits.keep(.download, of: "home")
        habits.keep(ExclusionList(typed: ".git orders"), of: "shop")
        #expect(habits.direction(of: "home") == .download && habits.exclusions(of: "home") == .standard)
        #expect(habits.direction(of: "shop") == .upload && habits.exclusions(of: "shop").text == ".git orders")

        habits.keep(.upload, of: "home")
        habits.keep(ExclusionList(typed: ""), of: "shop")
        #expect(habits.direction(of: "home") == .upload)
        // Nothing left out is a choice too.
        #expect(habits.exclusions(of: "shop").text.isEmpty)
    }

    @Test("Comes back from its data as it was, and from anything else as if there were none")
    func readsItself() throws {
        var habits = ComparisonHabits()
        habits.keep(.download, of: "h\u{F3}me")
        habits.keep(ExclusionList(typed: "a b*"), of: "h\u{F3}me")
        #expect(ComparisonHabits(habits.data) == habits)
        for data in [nil, Data(), Data("no".utf8), Data("[1]".utf8), Data("{}".utf8)] {
            #expect(ComparisonHabits(data) == ComparisonHabits())
        }
    }

    @Test("Reads the servers it can when one is broken, and nothing of data larger than it could have written")
    func readsWhatItCan() {
        let broken = ComparisonHabits(Data(#"[{"name":"a","downloads":true},{"name":7},3,null,{"name":"b","downloads":"x"},{"name":"c","downloads":true}]"#.utf8))
        #expect(broken.direction(of: "a") == .download && broken.direction(of: "c") == .download)
        #expect(broken.direction(of: "b") == .upload)
        let large = Data((#"[{"name":"a","downloads":true}]"# + String(repeating: " ", count: 4 << 20)).utf8)
        #expect(ComparisonHabits(large) == ComparisonHabits())
    }

    @Test("Tells apart two sites with the same name, and a site from what is typed like it")
    func tellsSitesApart() throws {
        let target = try ConnectionTarget(user: nil, host: "web", port: nil)
        let sites = [try SavedSite(name: "web", target: target), try SavedSite(name: "web", target: target)]
        let typed = try #require(ServerEntry(alias: "web", section: .config))
        let keys = sites.map { ServerEntry(site: $0, section: .saved).habitsKey } + [typed.habitsKey]
        #expect(Set(keys).count == 3)
        // A site keeps its own under another name, and wherever its row is.
        let renamed = try SavedSite(id: sites[0].id, name: "other", target: target)
        #expect(ServerEntry(site: renamed, section: .recents).habitsKey == keys[0])
    }

    @Test("Keeps nothing of a server without a name, and the last fifty of the others")
    func boundsTheServers() throws {
        var habits = ComparisonHabits()
        habits.keep(.download, of: nil)
        #expect(habits == ComparisonHabits() && habits.direction(of: nil) == .upload)
        for index in 0..<50 {
            habits.keep(.download, of: "s\(index)")
        }
        // Used again, it is no longer the oldest.
        habits.keep(.download, of: "s0")
        habits.keep(.download, of: "another")
        #expect(habits.direction(of: "s0") == .download && habits.direction(of: "another") == .download)
        #expect(habits.direction(of: "s1") == .upload && habits.direction(of: "s2") == .download)
        // One used often takes the room of one.
        for _ in 0..<60 {
            habits.keep(.upload, of: "often")
        }
        #expect(habits.direction(of: "another") == .download && habits.direction(of: "s4") == .download)
        // Also when its data has more.
        let many = "[" + (0..<60).map { "{\"name\":\"s\($0)\",\"downloads\":true}" }.joined(separator: ",") + "]"
        let read = ComparisonHabits(Data(many.utf8))
        #expect(read.direction(of: "s9") == .upload && read.direction(of: "s10") == .download)
    }
}
