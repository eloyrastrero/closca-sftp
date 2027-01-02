// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Foundation
import Observation

/// What the list of servers of one window shows for what is typed in its field, and which row is chosen.
///
/// The field both searches and takes a place to connect to: what has the shape of a place connects
/// to that very place, and a word alone picks the row it names or the first it finds.
@MainActor
@Observable
public final class ServerPicker {
    /// The rows of one section of the list.
    public struct SectionRows: Equatable, Sendable {
        public let section: ServerEntry.Section
        public let entries: [ServerEntry]
    }

    /// The rows of the list for a query, the row it picks, and why what is typed is not a place to connect to.
    public struct Rows: Equatable, Sendable {
        /// The sections, in order, none of them empty.
        public var sections: [SectionRows]
        /// The row picked for the query, if any.
        public var selection: ServerEntry.ID?
        /// Why what is typed is not a place to connect to, when it says something the person should know.
        public var problem: TypedDestination.Problem?
    }

    /// How many recents show with nothing typed.
    public nonisolated static let recentsShown = 5

    /// What is typed in the field.
    public var query = "" {
        didSet {
            update(keepingSelection: false)
        }
    }

    /// The rows for what is typed and for what the catalog holds.
    public private(set) var rows = Rows(sections: [], selection: nil, problem: nil)

    /// The row chosen, which Return connects to.
    public var selection: ServerEntry.ID?

    /// The entry of the row chosen, if it is still a row.
    public var selected: ServerEntry? {
        rows.sections.lazy.flatMap(\.entries).first { $0.id == self.selection }
    }

    @ObservationIgnored private let catalog: ServerCatalog
    /// Whether the rows shown have the saved sites and the recents in them: until then, the row picked is no choice to keep.
    @ObservationIgnored private var hadSites = false

    /// Creates a picker with nothing typed, which follows what the catalog holds.
    public init(catalog: ServerCatalog) {
        self.catalog = catalog
        update(keepingSelection: false)
        followCatalog()
    }

    /// Moves the selection this many rows down, or up if negative, through every section in order, stopping at either end.
    public func moveSelection(by offset: Int) {
        let ids = rows.sections.flatMap(\.entries).map(\.id)
        guard !ids.isEmpty else {
            return
        }
        guard let index = ids.firstIndex(where: { $0 == selection }) else {
            selection = offset < 0 ? ids.last : ids.first
            return
        }
        selection = ids[min(max(index + offset, 0), ids.count - 1)]
    }

    /// Works out the rows for a query, with each server once: among the recents shown, or else in its section. It reads no
    /// file and asks nothing.
    ///
    /// Only rows that ask `ssh` for the same and start in the same folders are one server, and a saved one always shows:
    /// two saved alike are two rows.
    public nonisolated static func rows(query: String, sites: [SavedSite], recents: [RecentEntry], aliases: [String]) -> Rows {
        rows(query: query, sites: sites, recents: recents, aliases: aliases, matching: matches)
    }

    // Takes how a row is compared with what is typed, so that a test can count the comparisons.
    nonisolated static func rows(
        query: String, sites: [SavedSite], recents: [RecentEntry], aliases: [String], matching: (ServerEntry, String) -> Bool
    ) -> Rows {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let sortedSites = ServerCatalog.sorted(sites)
        let byID = Dictionary(sortedSites.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let savedRows = sortedSites.map { ServerEntry(site: $0, section: .saved) }
        let byPlace = Dictionary(zip(savedRows.map(\.place), sortedSites), uniquingKeysWith: { first, _ in first })
        // A recent of a site is that site as it is now; one whose site is gone does not show. One typed that is a saved
        // server shows as it, the first by name. Of two alike, the newest stays.
        var seen: Set<ServerEntry.Place> = []
        let recentRows = recents.compactMap { recent -> ServerEntry? in
            guard let row = ServerEntry(recent: recent, sites: byID), seen.insert(row.place).inserted else {
                return nil
            }
            if case .typed = row.kind, let site = byPlace[row.place] {
                return ServerEntry(site: site, section: .recents, account: recent.account)
            }
            return row
        }
        let configRows = aliases.compactMap { ServerEntry(alias: $0, section: .config) }

        guard !text.isEmpty else {
            let sections = sectionRows(eachOnce(Array(recentRows.prefix(recentsShown)), savedRows, configRows) { _ in true })
            return Rows(sections: sections, selection: sections.first?.entries.first?.id, problem: nil)
        }

        var typed: ServerEntry?
        var problem: TypedDestination.Problem?
        do {
            typed = ServerEntry(typed: try TypedDestination(parsing: text), section: .typed)
        } catch {
            problem = error as? TypedDestination.Problem
        }
        // Nothing is shown with a password on screen, so that nothing can be chosen with it there.
        if problem == .passwordInAddress {
            return Rows(sections: [], selection: nil, problem: .passwordInAddress)
        }
        let found = eachOnce(recentRows.filter { matching($0, text) }, savedRows, configRows) { matching($0, text) }
        let sections = sectionRows([(.typed, typed.map { [$0] } ?? [])] + found)
        let foundRows = found.flatMap(\.1)
        let hasShape = TypedDestination.hasShape(text)
        // A word that is no place but finds rows is a search, not a mistake.
        if !hasShape, !foundRows.isEmpty {
            problem = nil
        }
        let picked: ServerEntry?
        if hasShape {
            picked = typed ?? foundRows.first
        } else {
            picked = foundRows.first { isNamed($0, text) } ?? foundRows.first ?? typed
        }
        return Rows(sections: sections, selection: picked?.id, problem: problem)
    }

    // MARK: - Private

    // The three sections, each row in the first it belongs to. A saved site is left out by its identifier, and not by its
    // place, so that another saved alike still shows.
    private nonisolated static func eachOnce(
        _ recents: [ServerEntry], _ saved: [ServerEntry], _ config: [ServerEntry], where isShown: (ServerEntry) -> Bool
    ) -> [(ServerEntry.Section, [ServerEntry])] {
        let used = Set(recents.map(\.choice))
        let saved = saved.filter { !used.contains($0.choice) && isShown($0) }
        let places = Set((recents + saved).map(\.place))
        return [(.recents, recents), (.saved, saved), (.config, config.filter { !places.contains($0.place) && isShown($0) })]
    }

    private nonisolated static func sectionRows(_ sections: [(ServerEntry.Section, [ServerEntry])]) -> [SectionRows] {
        sections.filter { !$0.1.isEmpty }.map { SectionRows(section: $0.0, entries: $0.1) }
    }

    // What is shown of a row: its name, and its target, which holds the user, the host and the port.
    private nonisolated static func matches(_ entry: ServerEntry, _ text: String) -> Bool {
        [entry.title, entry.destination].contains { $0.range(of: text, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    private nonisolated static func isNamed(_ entry: ServerEntry, _ text: String) -> Bool {
        entry.title.compare(text, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
    }

    private func update(keepingSelection: Bool) {
        let keepingSelection = keepingSelection && hadSites
        hadSites = catalog.hasReadSites
        let kept = selection
        let chosen = selected
        rows = Self.rows(query: query, sites: catalog.sites, recents: catalog.recents, aliases: catalog.aliases)
        if keepingSelection, let kept, rows.sections.contains(where: { $0.entries.contains { $0.id == kept } }) {
            selection = kept
        } else if keepingSelection, let chosen, let moved = rows.sections.flatMap(\.entries).first(where: { $0.choice == chosen.choice })
            ?? rows.sections.flatMap(\.entries).first(where: { $0.place == chosen.place }) {
            // Its row is now in another section, or of a saved site: Return still connects to the same server.
            selection = moved.id
        } else {
            selection = rows.selection
        }
    }

    // Works the rows out again each time the catalog changes, keeping the server chosen while it has a row.
    private func followCatalog() {
        withObservationTracking {
            _ = catalog.sites
            _ = catalog.recents
            _ = catalog.aliases
        } onChange: { [weak self] in
            // Told before the change is made: the rows are worked out once it is.
            Task { @MainActor [weak self] in
                self?.update(keepingSelection: true)
                self?.followCatalog()
            }
        }
    }
}
