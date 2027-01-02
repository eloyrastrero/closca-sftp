// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Dispatch
import Foundation
import os
import Testing
@testable import Browser
@testable import Core

/// Listens on a port of this Mac and gives each connection an sftp-server of its own.
final class PlainServer: @unchecked Sendable {
    let port: UInt16
    private let listener: Int32

    init() throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                bind(listener, pointer, length) == 0 && getsockname(listener, pointer, &length) == 0
            }
        }
        guard bound, listen(listener, 4) == 0 else {
            close(listener)
            throw POSIXError(.EIO)
        }
        self.listener = listener
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread {
            while true {
                let client = accept(listener, nil, nil)
                guard client >= 0 else {
                    return
                }
                let server = Process()
                server.executableURL = URL(fileURLWithPath: "/usr/libexec/sftp-server")
                server.standardInput = FileHandle(fileDescriptor: client)
                server.standardOutput = FileHandle(fileDescriptor: client)
                try? server.run()
                endIfStuck(server, after: 600)
                close(client)
            }
        }
    }

    func stop() {
        shutdown(listener, SHUT_RDWR)
        close(listener)
    }
}

@Suite(
    "Measures of comparing folders",
    .enabled(if: ProcessInfo.processInfo.environment["MEASURE"] != nil),
    .serialized,
    .onOwnThreads
)
struct ComparisonMeasureTests {
    private static func path(_ url: URL) -> FilePath {
        FilePath(absolute: Array(url.path.utf8))!
    }

    // Makes two equal trees of 2,000 folders with ten files each, and a folder with 200 files for a pane to list.
    private static func trees(_ folder: URL) throws {
        for side in ["here", "there"] {
            for index in 0..<2_000 {
                // A hundred folders with nineteen inside each.
                let name = index < 100 ? "\(side)/d\(index)" : "\(side)/d\(index % 100)/e\(index)"
                let inside = folder.appendingPathComponent(name)
                try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
                for file in 0..<10 {
                    let path = inside.appendingPathComponent("file-\(file)").path
                    FileManager.default.createFile(atPath: path, contents: nil)
                    var times = [timeval(tv_sec: 1_700_000_000, tv_usec: 0), timeval(tv_sec: 1_700_000_000, tv_usec: 0)]
                    utimes(path, &times)
                }
            }
        }
        let shown = folder.appendingPathComponent("shown")
        try FileManager.default.createDirectory(at: shown, withIntermediateDirectories: false)
        for file in 0..<200 {
            FileManager.default.createFile(atPath: shown.appendingPathComponent("file-\(file)").path, contents: nil)
        }
    }

    // A session with the server through the link, with no `ssh`.
    //
    // The `internal-sftp` of the sshd of macOS spends half a millisecond on the date of each name, which it reads the
    // time zone from the disk for: 20,000 names would measure that.
    private static func connect(_ link: SimulatedLink) throws -> SFTPSession {
        let transport = try ProcessTransport(executableURL: URL(fileURLWithPath: "/usr/bin/nc"), arguments: ["127.0.0.1", String(link.port)])
        endIfStuck(transport.process, after: 600)
        return try SFTPSession(transport: transport)
    }

    private static func seconds(_ body: () throws -> Void) rethrows -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        try body()
        return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
    }

    @Test("Measures comparing 2,000 folders with 20,000 files at 20 ms, and listing a folder in the pane meanwhile")
    func measuresComparing() throws {
        let server = try PlainServer()
        defer { server.stop() }
        let folder = try Fixtures.folder("measure-compare")
        defer { try? FileManager.default.removeItem(at: folder) }
        try Self.trees(folder)
        let here = Self.path(folder.appendingPathComponent("here"))
        let there = Self.path(folder.appendingPathComponent("there"))
        let shown = Array(folder.appendingPathComponent("shown").path.utf8)
        let walk = ComparisonWalk(local: here, remote: there, excluding: .standard, foldsCase: true)

        for (label, rate) in [("without a cap", 0.0), ("at 10 Mbit/s", 1_250_000)] {
            let link = try SimulatedLink(target: server.port, roundTrip: 0.02, bytesPerSecond: rate, buffer: 4 * 1_024 * 1_024)
            defer { link.stop() }
            let session = try Self.connect(link)
            defer { session.close() }
            func list() throws -> Double {
                try Self.seconds { try session.listDirectory(shown) { _ in } }
            }
            _ = try list()
            let alone = try (0..<10).map { _ in try list() }.sorted()

            let done = Latch<Result<(FolderComparison, Double), any Error>>()
            Thread {
                done.set(Result {
                    var result: FolderComparison?
                    let took = try Self.seconds { result = try walk.run(session: session, on: LocalDirectory(), stop: StopFlag()) }
                    return (result!, took)
                })
            }.start()
            usleep(200_000)
            var during: [Double] = []
            while done.wait(until: Date()) == nil {
                during.append(try list())
            }
            let (result, took) = try #require(done.wait(until: nil)).get()
            during.sort()

            print(String(format: "MEASURE comparing 2,000 folders and 20,000 files at 20 ms \(label): %.2f s", took))
            print(String(
                format: "MEASURE listing 200 files \(label): alone median %.0f ms, longest %.0f ms; while comparing median %.0f ms, longest %.0f ms (%d times)",
                alone[5] * 1_000, alone[9] * 1_000, (during.isEmpty ? 0 : during[during.count / 2]) * 1_000, (during.last ?? 0) * 1_000, during.count
            ))
            #expect(result.differences.isEmpty)
            #expect(result.sameFiles == 20_000)
            #expect(result.foldersSeen == 2_001)
            if rate == 0 {
                #expect(took < 5)
            }
        }
    }

    @Test("Measures reading 500 files of 100 KB at 20 ms and 100 Mbit/s to compare their contents, and listing a folder meanwhile")
    func measuresContents() throws {
        let server = try PlainServer()
        defer { server.stop() }
        let folder = try Fixtures.folder("measure-contents")
        defer { try? FileManager.default.removeItem(at: folder) }
        for side in ["here", "there", "shown"] {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(side), withIntermediateDirectories: false)
        }
        for index in 0..<500 {
            let data = Data(Fixtures.randomBytes(100_000))
            for (side, date) in [("here", 1_700_000_000), ("there", 1_700_000_001)] {
                let url = folder.appendingPathComponent("\(side)/file-\(index)")
                try data.write(to: url)
                try Fixtures.setModified(url, date)
            }
            FileManager.default.createFile(atPath: folder.appendingPathComponent("shown/file-\(index)").path, contents: nil)
        }
        let here = Self.path(folder.appendingPathComponent("here"))
        let there = Self.path(folder.appendingPathComponent("there"))
        let shown = Array(folder.appendingPathComponent("shown").path.utf8)
        let link = try SimulatedLink(target: server.port, roundTrip: 0.02, bytesPerSecond: 12_500_000, buffer: 4 * 1_024 * 1_024)
        defer { link.stop() }
        let session = try Self.connect(link)
        defer { session.close() }
        let comparison = try ComparisonWalk(local: here, remote: there, excluding: .standard, foldsCase: true)
            .run(session: session, on: LocalDirectory(), stop: StopFlag())
        let selection = ContentSelection(comparison, includingSame: false)
        #expect(selection.count == 500)
        let alone = try (0..<10).map { _ in try Self.seconds { try session.listDirectory(shown) { _ in } } }.sorted()

        let done = Latch<Result<(Int, Double), any Error>>()
        Thread {
            done.set(Result {
                var identical = 0
                let took = try Self.seconds {
                    identical = try selection.read(at: SyncPlace(server: .named("server"), hostKey: .usual, remote: there, local: here, session: session, giveUp: { false }), session: session, stop: StopFlag()) { _, _ in }.outcome.identical
                }
                return (identical, took)
            })
        }.start()
        usleep(200_000)
        var during: [Double] = []
        while done.wait(until: Date()) == nil {
            during.append(try Self.seconds { try session.listDirectory(shown) { _ in } })
        }
        let (identical, took) = try #require(done.wait(until: nil)).get()
        during.sort()
        print(String(
            format: "MEASURE reading 500 files of 100 KB at 20 ms and 100 Mbit/s: %.2f s, %.0f %% of the line; listing 500 files alone median %.0f ms, meanwhile median %.0f ms, longest %.0f ms (%d times)",
            took, 50_000_000 / took / 12_500_000 * 100, alone[5] * 1_000, (during.isEmpty ? 0 : during[during.count / 2]) * 1_000,
            (during.last ?? 0) * 1_000, during.count
        ))
        #expect(identical == 500)
    }

    @Test("Measures reading the contents of a clone of a web: 1,000 files and 70 MB, a quarter of them with other line endings", arguments: [
        (0.02, 12_500_000.0), (0.04, 2_500_000.0),
    ])
    func measuresAClone(roundTrip: Double, rate: Double) throws {
        let server = try PlainServer()
        defer { server.stop() }
        let folder = try Fixtures.folder("measure-clone")
        defer { try? FileManager.default.removeItem(at: folder) }
        for side in ["here", "there"] {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(side), withIntermediateDirectories: false)
        }
        for index in 0..<1_000 {
            let isText = index % 4 == 0
            let here = isText ? Data(String(repeating: "    $value = compute($index);\n", count: 1_300).utf8) : Data(Fixtures.randomBytes(80_000))
            let there = isText ? Data(String(repeating: "    $value = compute($index);\r\n", count: 1_300).utf8) : here
            for (side, data, date) in [("here", here, 1_700_000_001), ("there", there, 1_700_000_000)] {
                let url = folder.appendingPathComponent("\(side)/file-\(index)")
                try data.write(to: url)
                try Fixtures.setModified(url, date)
            }
        }
        let here = Self.path(folder.appendingPathComponent("here"))
        let there = Self.path(folder.appendingPathComponent("there"))
        let link = try SimulatedLink(target: server.port, roundTrip: roundTrip, bytesPerSecond: rate, buffer: 4 * 1_024 * 1_024)
        defer { link.stop() }
        let session = try Self.connect(link)
        defer { session.close() }
        let comparison = try ComparisonWalk(local: here, remote: there, excluding: .standard, foldsCase: true)
            .run(session: session, on: LocalDirectory(), stop: StopFlag())
        let selection = ContentSelection(comparison, includingSame: false)
        let place = try SyncPlace(server: .named("server"), hostKey: .usual, remote: there, local: here, session: session, giveUp: { false })
        var (findings, outcome) = (ContentSelection.Findings(), ComparisonModel.ContentOutcome())
        let took = try Self.seconds { (findings, outcome) = try selection.read(at: place, session: session, stop: StopFlag()) { _, _ in } }
        print(String(
            format: "MEASURE reading a clone of 1,000 files at %.0f ms and %.0f Mbit/s: %.1f MB in %.2f s, %.0f %% of the line", roundTrip * 1_000,
            rate * 8 / 1e6, Double(selection.total.bytes) / 1e6, took, Double(selection.total.bytes) / took / rate * 100
        ))
        #expect(outcome == .init(identical: 750, sameText: 250))
        let store = SiteStore(folder: folder.appendingPathComponent("app"))
        let keeping = Self.seconds { ContentRecord(store: store).keep(findings, of: selection, at: place) }
        var known = comparison
        let knowing = Self.seconds { known = ContentRecord(store: store).takenOut(of: comparison, at: place) }
        print(String(format: "MEASURE the same clone once it is known: kept in %.0f ms, known again in %.0f ms", keeping * 1_000, knowing * 1_000))
        #expect(known.differences.isEmpty && known.identical.count == 750 && known.sameText.count == 250)
    }

    @Test("Measures working out the rows of a hundred thousand differences, and pairing a hundred thousand names")
    func measuresRows() throws {
        let server = MemorySFTPServer()
        server.put(.folder, at: "/r")
        let source = MemorySource()
        source.addDirectory("/l")
        for index in 0..<99_900 {
            source.addFile("/l/d\(index % 100)/f\(index)")
        }
        let session = try SFTPSession(transport: server.transport())
        defer { session.close() }
        let walk = ComparisonWalk(local: FilePath(absolute: Array("/l".utf8))!, remote: FilePath(absolute: Array("/r".utf8))!, excluding: .standard, foldsCase: true)
        var result: FolderComparison?
        let walking = try Self.seconds { result = try walk.run(session: session, on: source, stop: StopFlag()) }
        let comparison = try #require(result)
        let working = Self.seconds { _ = ComparisonRows(comparison) }
        let names = (0..<100_000).map { FileName(Array("file \($0)".utf8))! }
        let others = (0..<100_000).map { FileName(Array("FILE \($0)".utf8))! }
        let pairing = Self.seconds { _ = NameMatch.pairs(local: names, remote: others, foldsCase: true) }

        print(String(format: "MEASURE 100,000 differences: walk %.2f s, rows %.2f s; pairing 100,000 names %.2f s", walking, working, pairing))
        #expect(comparison.differences.count == 100_000)
        #expect(working < 10)
    }

    @Test("Keeps the marks and the identical files of folders with very long paths", .enabled(if: ProcessInfo.processInfo.environment["MEASURE"] != nil))
    func keepsInLongPaths() throws {
        let count = ProcessInfo.processInfo.environment["MEASURE_FOLDERS"].flatMap(Int.init) ?? 99_000
        var folders = [ComparedFolder(parent: nil, local: nil, remote: nil)]
        for level in 0..<62 {
            let name = FileName(Array("\(level)".utf8) + Array(repeating: 0x61, count: 248))!
            folders.append(ComparedFolder(parent: level, local: name, remote: name))
        }
        var differences: [FolderDifference] = []
        for index in 0..<count {
            let name = FileName(Array("\(index)".utf8))!
            folders.append(ComparedFolder(parent: 62, local: name, remote: name))
            differences.append(FolderDifference(
                id: index, parent: folders.count - 1, local: ComparedFile(name: name, kind: .file, size: 1, modified: 2),
                remote: ComparedFile(name: name, kind: .file, size: 1, modified: 1_600_000_000), finding: .date, folder: nil
            ))
        }
        let comparison = FolderComparison(folders: folders, differences: differences, sameFiles: 0, filesSeen: 0, foldersSeen: 0, excluded: 0)
        let version = try #require(try LocalFolder(opening: Array("/".utf8)).version(named: Fixtures.name("tmp")))
        let findings = ContentSelection.Findings(identical: Set(0..<count), versions: Dictionary(uniqueKeysWithValues: (0..<count).map { ($0, version) }))
        let marks = SyncMarks(comparison, .upload)
        let before = Self.mostMemory
        let clock = ContinuousClock()
        var kept: SyncMarks?
        let marking = clock.measure { kept = SyncMarks(comparison, keeping: marks) }
        #expect(kept?.totals.replaced.files == count)
        let afterMarks = Self.mostMemory
        let remembering = clock.measure {
            let record = ContentRecord(store: nil)
            record.keep(findings, of: ContentSelection(comparison, includingSame: false), at: .somewhere)
            _ = record.takenOut(of: comparison, at: .somewhere)
        }
        let after = Self.mostMemory
        print("MEASURE keeping in \(count) folders below 62 levels: marks \(marking), +\((afterMarks - before) / 1_048_576) MB; identical \(remembering), +\((after - afterMarks) / 1_048_576) MB; most in all \(after / 1_048_576) MB")
    }

    // The most memory the process has had.
    private static var mostMemory: UInt64 {
        var info = rusage_info_v4()
        _ = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        return info.ri_lifetime_max_phys_footprint
    }
}
