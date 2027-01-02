// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Browser
import SwiftUI

/// What is left to do about the files of a comparison with another date or size, if they were not all read by themselves.
/// With nothing to do it takes no room.
struct ContentsLine: View {
    let model: ComparisonModel
    let isConnected: Bool

    var body: some View {
        let problem = model.contentEnd.flatMap(Texts.contentProblem)
        // An empty line would still take its room.
        if case .done = model.state, problem != nil || canRead {
            HStack(spacing: 8) {
                if let problem {
                    Text(problem)
                        .monospacedDigit()
                        .help(model.contentEnd.flatMap(firstFailure) ?? problem)
                }
                if canRead {
                    if problem == nil {
                        Text(String(localized: "\(model.filesToCheck(includingSame: false)) files have another date or size."))
                            .monospacedDigit()
                    }
                    CompareContentsButton(model: model, isConnected: isConnected)
                }
            }
            .lineLimit(1)
        }
    }

    // Whether there are files that may be the same and were not read: too many bytes, a reading cancelled or cut.
    private var canRead: Bool {
        if case .read = model.contentEnd {
            return false
        }
        return model.filesToCheck(includingSame: false) > 0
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

    // With no file with another date or size, those that look the same are all there is to read.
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
