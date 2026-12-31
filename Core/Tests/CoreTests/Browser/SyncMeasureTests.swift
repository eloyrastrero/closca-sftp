// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Dispatch
import Foundation
import Testing
@testable import Browser
@testable import Core

@Suite("Measures of synchronizing", .enabled(if: ProcessInfo.processInfo.environment["MEASURE"] != nil), .serialized)
@MainActor
struct SyncMeasureTests {
    @Test("Measures deleting 5,000 things of the server at 20 ms, in one folder and in 1,000")
    func measuresDeleting() async throws {
        let server = try PlainServer()
        defer { server.stop() }
        for (label, folders) in [("in one folder", 1), ("in 1,000 folders", 1_000)] {
            let here = try Fixtures.folder("measure-here")
            let there = try Fixtures.folder("measure-there")
            defer { [here, there].forEach { try? FileManager.default.removeItem(at: $0) } }
            for index in 0..<(5_000 - folders) {
                let folder = there.appendingPathComponent("old/d\(index % folders)")
                if index < folders {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                }
                FileManager.default.createFile(atPath: folder.appendingPathComponent("file-\(index)").path, contents: nil)
            }
            let link = try SimulatedLink(target: server.port, roundTrip: 0.02, bytesPerSecond: 0, buffer: 4 * 1_024 * 1_024)
            defer { link.stop() }
            let transport = try ProcessTransport(executableURL: URL(fileURLWithPath: "/usr/bin/nc"), arguments: ["127.0.0.1", String(link.port)])
            endIfStuck(transport.process, after: 600)
            let session = try SFTPSession(transport: transport)
            defer { session.close() }
            let queue = TransferQueue(local: PaneModel(worker: Worker(name: "local")), remote: PaneModel(worker: Worker(name: "remote")), log: { _ in })
            queue.connected(session, server: .named("server"), hostKey: .usual)
            let place = try await SyncBench.place(SyncBench.path(here), SyncBench.path(there), session)
            let plan = SyncBench.everything(try await SyncBench.compare(place, session), .upload, at: place)

            let start = DispatchTime.now().uptimeNanoseconds
            let id = try #require(queue.synchronize(plan))
            var report: TransferQueue.Report?
            let ended = await SyncBench.eventually {
                if case .finished(let ended)? = queue.items.first(where: { $0.id == id })?.state {
                    report = ended
                }
                return report != nil
            }
            let took = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9

            print(String(format: "MEASURE deleting \(plan.deletions.count) things \(label) at 20 ms: %.2f s", took))
            #expect(ended && report?.deleted == plan.deletions.count && report?.failureCount == 0)
            #expect(took < 15)
        }
    }
}
