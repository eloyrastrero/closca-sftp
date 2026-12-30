// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Suite("Commands the person allowed", .onOwnThreads)
struct ApprovedCommandsTests {
    private static func bytes(_ text: String) -> [UInt8] {
        Array(text.utf8)
    }

    private struct Folder {
        let url: URL

        init() throws {
            url = FileManager.default.temporaryDirectory.appendingPathComponent("approved-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }

        var file: URL {
            url.appendingPathComponent(ApprovedCommands.fileName)
        }

        var names: [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
        }

        func write(_ text: String, mode: Int = 0o600) throws {
            try Data(text.utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
        }

        func remove() {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // `nc %h %p`, which the file holds in base64.
    private static let good = #"{"version":1,"commands":["bmMgJWggJXA="]}"#

    @Test("Allows nothing before the person does, then the very text and no other, for every list of the folder, until it is taken away")
    func remembersText() throws {
        let folder = try Folder()
        defer { folder.remove() }
        let commands = ApprovedCommands(folder: folder.url)
        #expect(!commands.allows(Self.bytes("nc %h %p")))
        #expect(folder.names.isEmpty)

        try commands.allow(Self.bytes("nc %h %p"))
        try commands.allow(Self.bytes("caf\u{E9}"))
        try commands.allow(Self.bytes("nc %h %p"))

        let other = ApprovedCommands(folder: folder.url)
        #expect(other.load() == [Self.bytes("nc %h %p"), Self.bytes("caf\u{E9}")])
        #expect(other.allows(Self.bytes("nc %h %p")))
        #expect(!other.allows(Self.bytes("nc  %h %p")))
        #expect(!other.allows(Self.bytes("cafe\u{301}")))

        try other.remove(Self.bytes("nc %h %p"))
        #expect(commands.load() == [Self.bytes("caf\u{E9}")])
    }

    @Test("Writes a version and each text in base64, in a file only its owner can read")
    func writesFile() throws {
        let folder = try Folder()
        defer { folder.remove() }

        try ApprovedCommands(folder: folder.url).allow([0x6E, 0xFF])

        #expect(try String(contentsOf: folder.file, encoding: .utf8) == "{\n  \"commands\" : [\n    \"bv8=\"\n  ],\n  \"version\" : 1\n}")
        let mode = try FileManager.default.attributesOfItem(atPath: folder.file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(ApprovedCommands(folder: folder.url).allows([0x6E, 0xFF]))
    }

    @Test("Allows nothing with a file that is not all right, and moves it aside before it writes another", arguments: [
        "", "{", "[]", #"{"commands":["bmMgJWggJXA="]}"#, #"{"version":0,"commands":["bmMgJWggJXA="]}"#,
        #"{"version":true,"commands":["bmMgJWggJXA="]}"#, #"{"version":1}"#, #"{"version":1,"commands":"bmMgJWggJXA="}"#,
        #"{"version":1,"commands":["bmMgJWggJXA=",7]}"#, #"{"version":1,"commands":["bmMgJWggJXA=","bm Mg"]}"#,
        #"{"version":1,"commands":["bmMgJWggJXA=",""]}"#, #"{"version":1,"commands":["bmMgJWggJXA=","LQ=="]}"#,
        #"{"version":1,"commands":["bmMgJWggJXA=","YQpi"]}"#,
        #"{"version":1,"commands":["bmMgJWggJXA="],"x":"\#(String(repeating: "a", count: SiteFile.maxBytes))"}"#,
        #"{"version":1,"commands":[\#(Array(repeating: #""bmMgJWggJXA=""#, count: 201).joined(separator: ","))]}"#,
    ])
    func setsBrokenAside(text: String) throws {
        let folder = try Folder()
        defer { folder.remove() }
        try folder.write(text)
        let commands = ApprovedCommands(folder: folder.url)

        #expect(commands.load().isEmpty)
        #expect(!commands.allows(Self.bytes("nc %h %p")))
        try commands.allow(Self.bytes("b"))

        #expect(commands.load() == [Self.bytes("b")])
        let aside = try #require(folder.names.first { $0.hasPrefix("commands.json.unreadable-") })
        #expect(try Data(contentsOf: folder.url.appendingPathComponent(aside)) == Data(text.utf8))
    }

    @Test("Allows nothing with a file others may write, and moves it aside", arguments: [0o620, 0o602, 0o666])
    func distrustsWritable(mode: Int) throws {
        let folder = try Folder()
        defer { folder.remove() }
        try folder.write(Self.good, mode: mode)
        let commands = ApprovedCommands(folder: folder.url)

        #expect(commands.load().isEmpty)
        try commands.allow(Self.bytes("b"))

        #expect(commands.load() == [Self.bytes("b")])
        #expect(folder.names.contains { $0.hasPrefix("commands.json.unreadable-") })
    }

    @Test("Reads the good file the others are made from")
    func readsGood() throws {
        let folder = try Folder()
        defer { folder.remove() }
        try folder.write(Self.good)

        #expect(ApprovedCommands(folder: folder.url).load() == [Self.bytes("nc %h %p")])
    }

    @Test("Follows no link: it allows nothing, and what the link leads to stays as it was")
    func followsNoLink() throws {
        let folder = try Folder()
        defer { folder.remove() }
        let elsewhere = folder.url.appendingPathComponent("elsewhere.json")
        try Data(Self.good.utf8).write(to: elsewhere)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: elsewhere.path)
        try FileManager.default.createSymbolicLink(at: folder.file, withDestinationURL: elsewhere)
        let commands = ApprovedCommands(folder: folder.url)

        #expect(commands.load().isEmpty)
        try commands.allow(Self.bytes("b"))

        #expect(commands.load() == [Self.bytes("b")])
        #expect(try Data(contentsOf: elsewhere) == Data(Self.good.utf8))
        #expect(try FileManager.default.attributesOfItem(atPath: folder.file.path)[.type] as? FileAttributeType == .typeRegular)
    }

    @Test("Never touches a file of a newer version, and allows nothing with it")
    func leavesNewerVersion() throws {
        let folder = try Folder()
        defer { folder.remove() }
        let newer = Self.good.replacingOccurrences(of: "1,", with: "2,")
        try folder.write(newer)
        let commands = ApprovedCommands(folder: folder.url)

        #expect(commands.load().isEmpty)
        #expect(throws: SiteStoreError.newerVersion) {
            try commands.allow(Self.bytes("b"))
        }
        #expect(throws: SiteStoreError.newerVersion) {
            try commands.remove(Self.bytes("nc %h %p"))
        }
        #expect(try Data(contentsOf: folder.file) == Data(newer.utf8))
    }

    @Test("Keeps two hundred, and forgets the oldest for one more")
    func boundsCount() throws {
        let folder = try Folder()
        defer { folder.remove() }
        let kept = (0..<200).map { Data("c\($0)".utf8).base64EncodedString() }
        try folder.write(#"{"version":1,"commands":["# + kept.map { "\"\($0)\"" }.joined(separator: ",") + "]}")
        let commands = ApprovedCommands(folder: folder.url)
        #expect(commands.load().count == 200)

        try commands.allow(Self.bytes("one more"))

        #expect(commands.load().count == 200)
        #expect(!commands.allows(Self.bytes("c0")))
        #expect(commands.allows(Self.bytes("c1")))
        #expect(commands.allows(Self.bytes("one more")))
    }

    @Test("Forgets the oldest rather than write a file longer than it reads")
    func boundsBytes() throws {
        let folder = try Folder()
        defer { folder.remove() }
        func long(_ index: Int) -> [UInt8] {
            Self.bytes(String(format: "%03d", index)) + Array(repeating: 0x61, count: 4_093)
        }
        let kept = (0..<191).map { Data(long($0)).base64EncodedString() }
        try folder.write(#"{"version":1,"commands":["# + kept.map { "\"\($0)\"" }.joined(separator: ",") + "]}")
        let commands = ApprovedCommands(folder: folder.url)
        #expect(commands.load().count == 191)

        for index in 191..<196 {
            try commands.allow(long(index))
        }

        #expect(commands.allows(long(195)))
        #expect(!commands.allows(long(0)))
        #expect(commands.load().count > 185)
        #expect(folder.names == [SiteStore.lockName, ApprovedCommands.fileName])
        #expect(try Data(contentsOf: folder.file).count <= SiteFile.maxBytes)
    }

    @Test("Writes nothing while another holds the lock of the folder, which is that of the sites")
    func takesLockOfSites() throws {
        let folder = try Folder()
        defer { folder.remove() }
        let lock = open(folder.url.appendingPathComponent(SiteStore.lockName).path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        defer { close(lock) }
        try #require(flock(lock, LOCK_EX | LOCK_NB) == 0)

        #expect(throws: SiteStoreError.busy) {
            try ApprovedCommands(folder: folder.url).allow(Self.bytes("b"))
        }
        #expect(folder.names == [SiteStore.lockName])
    }

    @Test("Allows again on what another program wrote between reading and writing, and gives up when it always does", arguments: [true, false])
    func allowsAgainOnChanged(once: Bool) throws {
        let folder = try Folder()
        defer { folder.remove() }
        let file = folder.file
        let count = Latch<Int>()
        let store = SiteStore(folder: folder.url, now: Date.init) {
            let times = (count.wait(until: Date()) ?? 0) + 1
            count.set(times)
            if times == 1 || !once {
                try? Data((Self.good + String(repeating: " ", count: times)).utf8).write(to: file)
            }
        }
        let commands = ApprovedCommands(store: store)

        if once {
            try commands.allow(Self.bytes("b"))
            #expect(commands.load() == [Self.bytes("nc %h %p"), Self.bytes("b")])
        } else {
            #expect(throws: SiteStoreError.changedMeanwhile) {
                try commands.allow(Self.bytes("b"))
            }
            #expect(commands.load() == [Self.bytes("nc %h %p")])
        }
        #expect(folder.names == [SiteStore.lockName, ApprovedCommands.fileName])
    }
}
