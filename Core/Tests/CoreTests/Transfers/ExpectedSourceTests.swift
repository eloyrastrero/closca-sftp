// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing
@testable import Core

@Suite("Copies whose original has to be as it was seen", .timeLimit(.minutes(5)), .onOwnThreads)
struct ExpectedSourceTests {
    private static let usual = FileAttributes(size: 5, times: .init(accessed: 7, modified: 1_700_000_000))

    // A file of 5 bytes on both sides, each in a folder with nothing where it is copied to.
    private struct Bench {
        let local: URL
        let server = MemorySFTPServer()

        init() throws {
            local = try Fixtures.folder("expected-source")
            let file = local.appendingPathComponent("up")
            try Data([1, 2, 3, 4, 5]).write(to: file)
            try Fixtures.setModified(file, 1_700_000_000)
            server.put(.folder, at: "/r")
            server.put(.file(.init(data: [1, 2, 3, 4, 5], modified: 1_700_000_000)), at: "/r/down")
        }

        func copy(_ direction: CopyRequest.Direction, expecting expected: FileAttributes?) throws -> Result<CopyOutcome, CopyError> {
            let session = try SFTPSession(transport: server.transport())
            defer { session.close() }
            var request: CopyRequest = try direction == .upload ? .upload("up", from: local, to: "/r") : .download("down", from: "/r", to: local)
            request.expectedSource = expected
            return copyOne(request, session: session)
        }

        // Whether nothing but the originals is on either side, and nothing was written on the server.
        var isUntouched: Bool {
            Fixtures.names(in: local) == ["up"] && server.paths == ["/r", "/r/down"] && server.requests.allSatisfy {
                switch $0 {
                case .write, .remove, .rename, .setStat, .fileSetStat: false
                case .open(_, _, let flags, _): flags == [.read]
                default: true
                }
            }
        }
    }

    @Test("Copies an original with the size and date expected, and any when nothing is", arguments: [CopyRequest.Direction.upload, .download], [usual, nil])
    func copiesTheExpected(_ direction: CopyRequest.Direction, _ expected: FileAttributes?) throws {
        let bench = try Bench()
        defer { try? FileManager.default.removeItem(at: bench.local) }
        #expect(try bench.copy(direction, expecting: expected).get().bytes == 5)
    }

    @Test("Writes nothing from an original with another size or date, or when either is not said", arguments: [CopyRequest.Direction.upload, .download], [
        FileAttributes(size: 6, times: .init(accessed: 7, modified: 1_700_000_000)),
        FileAttributes(size: 5, times: .init(accessed: 7, modified: 1_700_000_001)),
        FileAttributes(times: .init(accessed: 7, modified: 1_700_000_000)),
        FileAttributes(size: 5),
        FileAttributes(),
    ])
    func refusesAnother(_ direction: CopyRequest.Direction, _ expected: FileAttributes) throws {
        let bench = try Bench()
        defer { try? FileManager.default.removeItem(at: bench.local) }
        #expect(try bench.copy(direction, expecting: expected) == .failure(.sourceChanged))
        #expect(bench.isUntouched)
        #expect(bench.server.openHandles == 0)
    }

    @Test("Writes nothing from an original the server gives no size or no date of, whatever is expected", arguments: [
        (true, usual), (false, usual), (true, FileAttributes(times: usual.times)), (false, FileAttributes(size: 5)),
    ])
    func refusesTheUnknown(_ hidesSize: Bool, _ expected: FileAttributes) throws {
        let bench = try Bench()
        defer { try? FileManager.default.removeItem(at: bench.local) }
        bench.server.reportsSize = !hidesSize
        bench.server.reportsTimes = hidesSize
        #expect(try bench.copy(.download, expecting: expected) == .failure(.sourceChanged))
        #expect(bench.isUntouched)
    }
}
