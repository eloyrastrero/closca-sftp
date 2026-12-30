// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Testing

/// A small disk of another format, in an image, for what a copy does on a disk that is not APFS.
enum DiskImage: String, CaseIterable, Sendable {
    case exFAT = "ExFAT"
    case fat32 = "MS-DOS FAT32"

    /// Mounts an empty disk of 40 MiB that shows nowhere, runs the body with its folder, and unmounts it however the body ends.
    func mounted<Value>(_ body: (URL) throws -> Value) throws -> Value {
        let folder = try Fixtures.folder("disk")
        defer { try? FileManager.default.removeItem(at: folder) }
        let mountPoint = try attach(in: folder)
        defer { detach(mountPoint) }
        return try body(mountPoint)
    }

    /// Mounts an empty disk as `mounted(_:)` does, for a body on the main thread that waits without blocking it.
    @MainActor
    func mounted(_ body: @MainActor (URL) async throws -> Void) async throws {
        let folder = try Fixtures.folder("disk")
        defer { try? FileManager.default.removeItem(at: folder) }
        let mountPoint = try attach(in: folder)
        defer { detach(mountPoint) }
        try await body(mountPoint)
    }

    private func attach(in folder: URL) throws -> URL {
        let image = folder.appendingPathComponent("disk.dmg").path
        let mountPoint = folder.appendingPathComponent("mounted")
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: false)
        try #require(Self.hdiutil(["create", "-size", "40m", "-fs", rawValue, "-volname", "COPIES", "-quiet", image]))
        guard Self.hdiutil(["attach", "-nobrowse", "-noverify", "-noautoopen", "-mountpoint", mountPoint.path, "-quiet", image]) else {
            detach(mountPoint)
            throw POSIXError(.EIO)
        }
        return mountPoint
    }

    private func detach(_ mountPoint: URL) {
        _ = Self.hdiutil(["detach", mountPoint.path, "-force", "-quiet"])
    }

    private static func hdiutil(_ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        do {
            try process.run()
        } catch {
            return false
        }
        endIfStuck(process)
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}
