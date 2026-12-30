// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation

/// The commands of the `ssh` configuration the person allowed to run, for the whole app: the connections ask it, and Settings shows them.
@MainActor
@Observable
public final class AllowedCommands {
    /// Why a command could not be taken away, by a name the app can use without importing `Core`.
    public typealias Problem = SiteStoreError

    /// A command allowed.
    public struct Entry: Identifiable, Equatable, Sendable {
        /// The text of the configuration, which tells it from any other.
        public let id: [UInt8]

        /// The text to show, with all that is not printable ASCII by its code.
        public let text: String

        init(_ template: [UInt8]) {
            id = template
            text = String(displayingOnlyASCII: template)
        }
    }

    /// The commands, the oldest first, as read last.
    public private(set) var entries: [Entry] = []

    /// Why the last one could not be taken away, or `nil` if it was.
    public private(set) var problem: Problem?

    /// The file they are kept in, which any thread may ask.
    @ObservationIgnored nonisolated let store: ApprovedCommands
    @ObservationIgnored private let worker: Worker

    /// Creates a list that reads nothing until it is asked to, and reads and writes its file on this worker.
    init(store: ApprovedCommands, worker: Worker) {
        self.store = store
        self.worker = worker
    }

    /// Reads the commands again.
    public func refresh() async {
        problem = nil
        await reload()
    }

    /// Takes a command away, so that it is asked about again.
    public func remove(_ entry: Entry) async {
        let store = store
        do {
            try await worker.run { try store.remove(entry.id) }
            problem = nil
        } catch {
            // Any other error is the worker having ended: the app is quitting.
            problem = error as? SiteStoreError
        }
        await reload()
    }

    private func reload() async {
        let store = store
        guard let commands = try? await worker.run({ store.load() }) else {
            return
        }
        // Another program may have written one twice.
        var seen: Set<[UInt8]> = []
        entries = commands.filter { seen.insert($0).inserted }.map(Entry.init)
    }
}
