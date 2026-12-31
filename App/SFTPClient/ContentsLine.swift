// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Browser
import SwiftUI

/// The files of a comparison that only have another date: how many there are, reading them to know whether they are the
/// same, and what was found.
struct ContentsLine: View {
    let model: ComparisonModel
    let isConnected: Bool

    @State private var asksHowMuch = false

    var body: some View {
        if let end = model.contentEnd {
            let text = Texts.contentEnd(end)
            HStack(spacing: 8) {
                Text(text)
                    .monospacedDigit()
                    .help(firstFailure(end) ?? text)
                if case .read = end {
                    matchButton
                } else {
                    compareButton
                }
            }
        } else if model.filesToCheck(includingSame: false) > 0 {
            HStack(spacing: 8) {
                Text(String(localized: "\(model.filesToCheck(includingSame: false)) files have the same size and another date."))
                    .monospacedDigit()
                compareButton
            }
        }
    }

    private var compareButton: some View {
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

    @ViewBuilder
    private var matchButton: some View {
        if case .done(let result) = model.state, !result.identical.isEmpty {
            Button(String(localized: "Match the Date of \(result.identical.count) Files")) {
                guard !RepeatedPress.isOne else {
                    return
                }
                model.matchDates()
            }
            .disabled(!isConnected, help: !isConnected ? String(localized: "There is no connection to the server.") : model.direction == .upload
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

/// How much comparing the contents reads, and whether to read the files that look the same too.
private struct ContentsQuestion: View {
    let model: ComparisonModel
    let compare: (Bool) -> Void

    @State private var includesSame = false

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
            Toggle(String(localized: "Look too at those with the same size and date"), isOn: $includesSame)
                .fixedSize(horizontal: false, vertical: true)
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

/// Tells the second click of a double click, and a key held down, from a press of their own.
///
/// What a button does can change what is under the pointer before the second click arrives.
@MainActor
enum RepeatedPress {
    static var isOne: Bool {
        guard let event = NSApp.currentEvent else {
            return false
        }
        return switch event.type {
        case .leftMouseDown, .leftMouseUp: event.clickCount > 1
        case .keyDown: event.isARepeat
        default: false
        }
    }
}
