// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Keeps the commands of the `ssh` configuration the person allowed to run, in a file beside the saved sites.
///
/// What is kept is the text of the configuration, before the values of a server are put in it, and it is compared byte
/// for byte. The file only counts if all of it is right: one that is not a file of its own of this user, that others may
/// write or that does not read whole allows nothing, and is moved aside before the next change. One of a newer version
/// allows nothing either and is never touched. A change holds the lock of the folder, as those of the sites do.
public final class ApprovedCommands: Sendable {
    /// The name of the file.
    public static let fileName = "commands.json"

    /// The version of the file this app writes.
    static let version = 1

    /// The most commands kept: one more takes the place of the oldest, which is asked about again.
    public static let maxCount = 200

    private let store: SiteStore

    /// Creates a list kept in a folder, which it makes when it first writes: that of the sites.
    public convenience init(folder: URL) {
        self.init(store: SiteStore(folder: folder))
    }

    init(store: SiteStore) {
        self.store = store
    }

    private enum Read {
        case missing
        case read([[UInt8]])
        case unreadable
        case newer
    }

    /// Returns the commands allowed, the oldest first, or none if there is no file or it does not count.
    public func load() -> [[UInt8]] {
        guard case .read(let commands) = read() else {
            return []
        }
        return commands
    }

    /// Tells whether the person allowed this very text.
    public func allows(_ template: [UInt8]) -> Bool {
        load().contains(template)
    }

    /// Keeps a text as allowed.
    ///
    /// - Throws: `SiteStoreError`.
    public func allow(_ template: [UInt8]) throws {
        try change { commands in
            if !commands.contains(template) {
                commands.append(template)
            }
        }
    }

    /// Takes a text away: it is asked about again.
    ///
    /// - Throws: `SiteStoreError`.
    public func remove(_ template: [UInt8]) throws {
        try change { $0.removeAll { $0 == template } }
    }

    private func change(_ update: (inout [[UInt8]]) -> Void) throws {
        try store.makeFolder()
        let lock = try store.takeLock()
        defer { close(lock) }
        for _ in 0...SiteStore.retries {
            let file = store.path(Self.fileName)
            let seen = SiteStore.identity(of: file)
            var commands: [[UInt8]] = []
            var settingAside = false
            switch read() {
            case .missing:
                break
            case .read(let kept):
                commands = kept
            case .unreadable:
                settingAside = true
            case .newer:
                throw SiteStoreError.newerVersion
            }
            update(&commands)
            commands = commands.suffix(Self.maxCount)
            var bytes = Self.encode(commands)
            // Two hundred of the longest do not fit in what the file is read with.
            while bytes.count > SiteFile.maxBytes {
                commands.removeFirst()
                bytes = Self.encode(commands)
            }
            if case .written = try store.write(bytes, to: file, ifStill: seen, settingAside: settingAside) {
                return
            }
        }
        throw SiteStoreError.changedMeanwhile
    }

    private func read() -> Read {
        do {
            let bytes = try RegularFile.read(store.path(Self.fileName), upTo: SiteFile.maxBytes, onlyOwn: true)
            return Self.decode(try SiteFile.entries(of: bytes, under: "commands", newest: Self.version)).map { .read($0) } ?? .unreadable
        } catch RegularFile.Problem.missing {
            return .missing
        } catch SiteFile.Problem.newerVersion {
            return .newer
        } catch {
            return .unreadable
        }
    }

    // All or nothing: a file with something wrong in it was not written by this app.
    private static func decode(_ items: [Any]) -> [[UInt8]]? {
        guard items.count <= maxCount else {
            return nil
        }
        var commands: [[UInt8]] = []
        for item in items {
            guard let data = (item as? String).flatMap({ Data(base64Encoded: $0) }), let template = try? ProxyCommandTemplate(Array(data)) else {
                return nil
            }
            commands.append(template.bytes)
        }
        return commands
    }

    private static func encode(_ commands: [[UInt8]]) -> [UInt8] {
        SiteFile.written(["version": version, "commands": commands.map { Data($0).base64EncodedString() }])
    }
}
