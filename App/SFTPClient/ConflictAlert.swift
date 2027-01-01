// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Browser

extension WindowAlert {
    /// Asks whether to download the files that are much larger than the server listed them, all at once and with the rest
    /// of the copy done.
    ///
    /// Don't Download is the button of Return and Escape: it fills no disk.
    static func oversized(
        _ files: TransferQueue.Oversized, of item: TransferQueue.ID, identity: AlertIdentity, queue: TransferQueue
    ) -> WindowAlert {
        let alert = basic(
            String(localized: "\(files.count) files are larger than the server said."),
            String(localized: "The download was stopped so as not to fill the disk. Go on only if you trust the server."),
            buttons: [String(localized: "Don't Download"), String(localized: "Download Anyway")]
        )
        alert.accessoryView = AlertAccessory.names(files.names.map(Formatting.isolated), more: files.count - files.names.count)
        return WindowAlert(alert, identity: identity) { index in
            guard let index else {
                return
            }
            queue.decideOversized(index == 1, item: item)
        }
    }

    /// Asks what to do with a file of a copy that is already at the destination, with the two files side by side: first
    /// the one that is there, then the one being copied.
    ///
    /// Skip is the button of Return and Escape: it replaces nothing. None is red: replacing is what the copy was asked to
    /// do, as in the Finder. Each file asked about is an alert of its own.
    static func conflict(
        _ conflict: TransferQueue.Conflict, of item: TransferQueue.Item, identity: AlertIdentity, queue: TransferQueue
    ) -> WindowAlert {
        let name = Formatting.isolated(conflict.name)
        let title = item.direction == .upload
            ? String(localized: "“\(name)” already exists on the server.")
            : String(localized: "“\(name)” already exists on this Mac.")
        var text = String(localized: "It is in the folder “\(Formatting.isolated(Formatting.lastName(of: conflict.folder)))”.")
        if conflict.looksSame {
            text += " " + String(localized: "Both have the same size and date.")
        }
        // What a comparison of folders leaves unmarked: replacing it would lose what was done there last.
        let isNewer = if let there = conflict.existing.modified, let copied = conflict.incoming.modified { there > copied } else { false }
        if isNewer {
            text += " " + (item.direction == .upload
                ? String(localized: "The one on the server is newer than the one you copy.")
                : String(localized: "The one on this Mac is newer than the one you copy."))
        }
        var choices: [(title: String, decision: TransferQueue.Decision, help: String?)] = [
            (String(localized: "Skip"), .skip, nil),
        ]
        if conflict.canContinue {
            choices.append((String(localized: "Resume"), .continueCopy, String(localized: "Goes on from what an earlier copy left halfway.")))
        }
        choices += [
            (
                String(localized: "Replace If Changed"), .replaceIfChanged,
                String(localized: "Replaces it only if its size or its date is not that of the one being copied.")
            ),
            (String(localized: "Replace"), .replace, nil),
            (String(localized: "Cancel Copy"), .cancel, String(localized: "Stops the whole copy; what was copied stays.")),
        ]
        let alert = basic(title, text, buttons: choices.map(\.title))
        for (button, choice) in zip(alert.buttons, choices) {
            button.toolTip = choice.help
        }
        // The title says where the file is: under each one, which it is.
        alert.accessoryView = ComparedFiles.view(
            icon: Formatting.icon(forName: conflict.name),
            [
                ComparedFile(label: String(localized: "The one already there"), size: conflict.existing.size, modified: conflict.existing.modified, isNewer: isNewer),
                ComparedFile(label: String(localized: "The one you copy"), size: conflict.incoming.size, modified: conflict.incoming.modified),
            ]
        )
        // A copy of one file has no rest to do the same with.
        if item.progress.totalFiles != 1 {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = String(localized: "Do the same with the rest of this copy")
            // Replacing one that is newer says nothing of the others.
            alert.suppressionButton?.state = isNewer ? .off : .on
        }
        let id = item.id
        return WindowAlert(alert, identity: identity) { [weak alert] index in
            guard let index, choices.indices.contains(index) else {
                return
            }
            let forAll = alert.map { !$0.showsSuppressionButton || $0.suppressionButton?.state == .on } ?? true
            queue.decide(choices[index].decision, forAll: forAll, item: id)
        }
    }
}
