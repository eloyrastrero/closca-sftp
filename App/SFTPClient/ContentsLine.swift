// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Browser
import SwiftUI

/// The files of a comparison that only have another date: how many there are, reading them to know whether they are the
/// same, and what was found.
struct ContentsLine: View {
    let model: ComparisonModel
    let isConnected: Bool

    var body: some View {
        let dates = model.filesToCheck(includingSame: false)
        if let end = model.contentEnd {
            let text = Texts.contentEnd(end, unlisted: identical)
            HStack(spacing: 8) {
                Text(text)
                    .monospacedDigit()
                    .help(firstFailure(end) ?? text)
                if case .read = end {
                    matchButton
                } else if dates > 0 {
                    CompareContentsButton(model: model, isConnected: isConnected)
                }
            }
        } else if dates > 0 || identical > 0 {
            HStack(spacing: 8) {
                // Those found identical before are not among them.
                Text(dates > 0
                    ? String(localized: "\(dates) files have the same size and another date.") : String(localized: "\(identical) identical"))
                    .monospacedDigit()
                if dates > 0 {
                    CompareContentsButton(model: model, isConnected: isConnected)
                }
                matchButton
            }
        }
    }

    // How many files were read and are the same.
    private var identical: Int {
        if case .done(let result) = model.state {
            return result.identical.count
        }
        return 0
    }

    @ViewBuilder
    private var matchButton: some View {
        if identical > 0 {
            Button(model.direction == .upload ? String(localized: "Match Their Date on the Server") : String(localized: "Match Their Date on This Mac")) {
                guard !RepeatedPress.isOne else {
                    return
                }
                model.matchDates()
            }
            .disabled(!isConnected || model.isBehindLink, help: !isConnected ? String(localized: "There is no connection to the server.")
                : model.isBehindLink ? Texts.behindLink : model.direction == .upload
                ? String(localized: "Gives the files on the server the date they have on this Mac. Then they do not show up again.")
                : String(localized: "Gives the files on this Mac the date they have on the server. Then they do not show up again."))
        }
    }

    // Why the first file that could not be read was not.
    private func firstFailure(_ end: ComparisonModel.ContentEnd) -> String? {
        guard case .read(let outcome) = end else {
            return nil
        }
        return outcome.failure.map(Texts.transferFailure)
    }
}

/// The button that reads the files that may be the same, which says first how much it reads.
struct CompareContentsButton: View {
    let model: ComparisonModel
    let isConnected: Bool

    @State private var asksHowMuch = false

    var body: some View {
        Button(String(localized: "Compare Their Contents…")) {
            asksHowMuch = true
        }
        .disabled(!isConnected, help: isConnected ? "" : String(localized: "There is no connection to the server."))
        .popover(isPresented: $asksHowMuch, arrowEdge: .top) {
            ContentsQuestion(model: model) { includesSame in
                asksHowMuch = false
                model.checkContents(includingSame: includesSame)
            }
        }
    }
}

/// How much comparing the contents reads, and whether to read the files that look the same too.
private struct ContentsQuestion: View {
    let model: ComparisonModel
    let compare: (Bool) -> Void

    @State private var addsSame = false

    // With no file that differs only in the date, those that look the same are all there is to read.
    private var hasOnlySame: Bool {
        model.filesToCheck(includingSame: false) == 0
    }

    private var includesSame: Bool {
        hasOnlySame || addsSame
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "Compare Contents"))
                .font(.headline)
            Text(Texts.toCheck(
                files: model.filesToCheck(includingSame: includesSame), bytes: model.bytesToCheck(includingSame: includesSame),
                known: model.bytesToCheck(includingSame: false) ?? 0
            ))
            .monospacedDigit()
            Text(String(localized: "They are read from the server. Nothing is written."))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !hasOnlySame {
                Toggle(String(localized: "Look too at those with the same size and date"), isOn: $addsSame)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(String(localized: "Compare")) {
                    compare(includesSame)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 340)
    }
}

extension RepeatedPress {
    /// Whether the press being dealt with repeats the one before.
    @MainActor
    static var isOne: Bool {
        guard let event = NSApp.currentEvent else {
            return false
        }
        let repeats = switch event.type {
        case .leftMouseDown, .leftMouseUp: event.clickCount > 1
        case .keyDown: event.isARepeat
        default: false
        }
        return isOne(repeating: repeats, secondsAgo: ProcessInfo.processInfo.systemUptime - event.timestamp)
    }
}
