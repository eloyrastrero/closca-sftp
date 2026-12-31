// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
@testable import Core

/// What a listing says of a file, a folder or a link, for the servers of the tests that answer by hand.
enum Listed {
    static func file(size: UInt64 = 1, modified: UInt32 = 1_700_000_000) -> FileAttributes {
        FileAttributes(size: size, permissions: 0o100644, times: FileAttributes.Times(accessed: modified, modified: modified))
    }

    static let folder = FileAttributes(size: 0, permissions: 0o040755)
    static let link = FileAttributes(size: 1, permissions: 0o120777)

    /// The `.` and `..` a listing starts with.
    static let itself: [(name: [UInt8], attributes: FileAttributes)] = [([0x2E], folder), ([0x2E, 0x2E], folder)]
}

extension MemorySFTPServer {
    /// The requests that are not one of those a comparison may make: any would write, or read a file.
    var requestsNotOfAComparison: [Request] {
        requests.filter { request in
            switch request {
            case .openDirectory, .readDirectory, .close, .linkStat, .realPath: false
            case .stat(_, let path): requests.contains { if case .stat(_, let other) = $0 { other != path } else { false } }
            case .extended(_, let name, _): name != Array("limits@openssh.com".utf8)
            default: true
            }
        }
    }

    /// The requests that reading files and nothing else would not make: any may write.
    var requestsNotOfReading: [Request] {
        requests.filter { request in
            switch request {
            case .linkStat, .fileStat, .read, .close: false
            case .open(_, _, let flags, _): flags != [.read]
            case .extended(_, let name, _): name != Array("limits@openssh.com".utf8)
            default: true
            }
        }
    }

    /// Tells whether, within `patience`, nothing is left open.
    func closesEverything() -> Bool {
        comingBack { [self] in
            while openHandles > 0 {
                usleep(1_000)
            }
            return true
        } ?? false
    }
}
