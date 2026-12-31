// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

/// Something worth saying of a difference besides what it means.
public enum DifferenceNote: Equatable, Sendable {
    /// The side that would be written, which is this one, has the later date.
    case newer(FolderDifference.Side)
    /// Only the date is another one.
    case sameSize
    /// Its name cannot be copied that way.
    case refused(SkipReason)
}

extension FolderDifference {
    /// Tells what is worth saying of the difference when one side is made like the other, in the order it is said.
    public func notes(_ direction: SyncDirection) -> [DifferenceNote] {
        var notes: [DifferenceNote] = []
        // First what would be lost: a narrow column cuts the rest.
        if isNewerAtDestination(direction) {
            notes.append(.newer(direction == .upload ? .remote : .local))
        }
        if finding == .date {
            notes.append(.sameSize)
        }
        // What is not going to be copied needs no reason why it cannot be.
        if [.new, .changed].contains(meaning(direction)), let reason = refusal(direction) {
            notes.append(.refused(reason))
        }
        return notes
    }
}

extension FolderComparison {
    /// Returns the names of the folders a difference is in and its own, as they are shown: those of this Mac, or those of the server if it is only there.
    public func shownPath(of difference: FolderDifference) -> (folders: [String], name: String) {
        let path = path(of: difference, on: .local) ?? path(of: difference, on: .remote)
        let names = path?.components.map { DisplayName.text(for: $0.bytes).text } ?? []
        return (names.dropLast(), names.last ?? "")
    }
}
