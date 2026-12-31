// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import os

/// The files of the servers open for editing in the windows of the app, by where they are: a synchronization touches none of them.
///
/// It is behind a lock of its own: the lists of the windows write it on the main thread, and a run reads it on the thread
/// that copies without waiting for that one.
final class EditedFiles: Sendable {
    /// The files of the whole app.
    static let shared = EditedFiles()

    /// Keeps a file among those open for as long as it lives.
    final class Hold: Sendable {
        private let files: EditedFiles
        private let server: TransferQueue.Server
        private let path: [UInt8]

        fileprivate init(_ path: [UInt8], on server: TransferQueue.Server, in files: EditedFiles) {
            self.files = files
            self.server = server
            self.path = path
            files.open.withLock { $0[server, default: [:]][path, default: 0] += 1 }
        }

        deinit {
            files.open.withLock { [server, path] open in
                let left = (open[server]?[path] ?? 1) - 1
                open[server]?[path] = left > 0 ? left : nil
                if open[server]?.isEmpty == true {
                    open[server] = nil
                }
            }
        }
    }

    // How many hold each path of each server.
    private let open = OSAllocatedUnfairLock<[TransferQueue.Server: [[UInt8]: Int]]>(initialState: [:])

    /// Counts a file as open until what it returns is let go of.
    func hold(_ path: [UInt8], on server: ServerIdentity) -> Hold {
        Hold(path, on: TransferQueue.Server(account: server.account, jumps: server.jumps), in: self)
    }

    /// Tells whether a file is open.
    func contains(_ path: FilePath, on server: TransferQueue.Server) -> Bool {
        open.withLock { $0[server]?[path.bytes] != nil }
    }

    /// Tells whether a file inside a folder, at any depth, is open.
    func contains(inside folder: FilePath, on server: TransferQueue.Server) -> Bool {
        let start = folder.bytes == [0x2F] ? folder.bytes : folder.bytes + [0x2F]
        return open.withLock { $0[server]?.keys.contains { $0.starts(with: start) } ?? false }
    }
}
