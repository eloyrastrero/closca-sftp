// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Browser
import SwiftUI

/// The question over the sheet of a comparison before what is marked is carried out, when something would be deleted or
/// something newer written over.
@MainActor
final class SyncAlert {
    /// The window of the sheet of the comparison, once it is in one.
    weak var window: NSWindow?

    private var shown: NSAlert?

    /// Asks, and goes on only if the person says so with the button that says it: Cancel is that of Return and Escape, and
    /// a new press of Command-Delete confirms, as in the question before deleting.
    ///
    /// Without a window to ask in, or with a question already there, nothing goes on.
    func ask(_ question: SyncQuestion, doing actions: String, replaces: Bool, server: String?, confirmed: @escaping @MainActor () -> Void) {
        guard shown == nil, let window, window.attachedSheet == nil else {
            return
        }
        let alert = Self.alert(question, doing: actions, replaces: replaces, server: server)
        let keys = DeleteKeyWatcher()
        keys.window = alert.window
        shown = alert
        let watch = window.watchSheet(alert.window)
        alert.beginSheetModal(for: window) { [weak self] response in
            MainActor.assumeIsolated {
                watch.end()
                keys.stop()
                self?.shown = nil
                if response == .alertSecondButtonReturn {
                    confirmed()
                }
            }
        }
        keys.start { [weak alert] in
            alert?.buttons.last?.performClick(nil)
        }
    }

    /// Takes the question away without an answer, which goes on with nothing: the sheet under it goes.
    func cancel() {
        guard let shown else {
            return
        }
        shown.window.sheetParent?.endSheet(shown.window, returnCode: .abort)
    }

    private static func alert(_ question: SyncQuestion, doing actions: String, replaces: Bool, server: String?) -> NSAlert {
        let isUpload = question.direction == .upload
        let (deleted, newer) = (question.deleted, question.newer)
        let title: String
        var sentences = [actions + "."]
        if deleted.count > 0 {
            title = isUpload ? deletionTitle(deleted, server: server) : trashTitle(deleted)
            if isUpload {
                sentences.append(replaces
                    ? String(localized: "The server has no Trash: what is deleted or replaced cannot be recovered.")
                    : String(localized: "The server has no Trash: what is deleted cannot be recovered."))
            }
            if newer.count > 0 {
                sentences.append(isUpload
                    ? String(localized: "\(newer.count) of the replaced ones are newer on the server.")
                    : String(localized: "\(newer.count) of the replaced ones are newer on this Mac."))
            }
        } else {
            title = isUpload
                ? String(localized: "Replace \(newer.count) files that are newer on the server?")
                : String(localized: "Replace \(newer.count) files that are newer on this Mac?")
        }
        if newer.count > 0 || replaces, !isUpload || deleted.count == 0 {
            sentences.append(String(localized: "What is replaced cannot be recovered."))
        }
        // Red is for what is lost for good: what goes to the Trash of this Mac is not.
        let isLost = newer.count > 0 || isUpload
        let alert = WindowAlert.basic(title, sentences.joined(separator: " "), buttons: [String(localized: "Cancel"), Texts.confirm(question)], destructive: isLost ? 1 : nil)
        alert.accessoryView = AlertAccessory.hosting(QuestionNames(question: question))
        return alert
    }

    private static func deletionTitle(_ deleted: SyncQuestion.Names, server: String?) -> String {
        guard let server = server.map(Formatting.isolated) else {
            return String(localized: "Delete \(deleted.count) items from the server?")
        }
        return String(localized: "Delete \(deleted.count) items from \(server)?")
    }

    private static func trashTitle(_ deleted: SyncQuestion.Names) -> String {
        String(localized: "Move \(deleted.count) items to the Trash?")
    }
}

/// The first names of what is asked about, each on one line cut in the middle, under what would become of them when they are of two kinds.
private struct QuestionNames: View {
    let question: SyncQuestion

    var body: some View {
        let isUpload = question.direction == .upload
        let hasBoth = question.deleted.count > 0 && question.newer.count > 0
        VStack(alignment: .leading, spacing: 10) {
            names(question.deleted, title: hasBoth ? (isUpload ? String(localized: "To delete") : String(localized: "To the Trash")) : nil)
            names(question.newer, title: hasBoth ? (isUpload ? String(localized: "Newer on the server") : String(localized: "Newer on this Mac")) : nil)
        }
        .font(.system(size: NSFont.smallSystemFontSize))
        .padding(.horizontal, AlertAccessory.textInset)
        .frame(width: AlertAccessory.width, alignment: .leading)
    }

    @ViewBuilder
    private func names(_ names: SyncQuestion.Names, title: String?) -> some View {
        if names.count > 0 {
            VStack(alignment: .leading, spacing: 2) {
                if let title {
                    Text(title)
                        .foregroundStyle(.secondary)
                }
                ForEach(names.first.indices, id: \.self) { index in
                    Text(Formatting.isolated(names.first[index]))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(Formatting.isolated(names.first[index]))
                }
                if names.more > 0 {
                    Text(String(localized: "and \(names.more) more"))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}
