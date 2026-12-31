// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Browser
import SwiftUI

/// How what was marked in a comparison is being carried out, in the place of its table, and what happened if it did not end well.
///
/// Apart from the sheet, so that only this follows each step of the queue.
struct CarryingView: View {
    let model: ComparisonModel
    let context: WindowContext

    private var queue: TransferQueue {
        context.model.transfers
    }

    var body: some View {
        if let item = model.carried {
            switch item.state {
            case .finished(let report), .stopped(let report):
                CarryingReport(item: item, report: report)
            case .interrupted:
                VStack(spacing: 12) {
                    ComparisonMessage(
                        symbol: "bolt.horizontal.circle", title: String(localized: "The connection was lost."),
                        detail: String(localized: "It stays in Transfers, to go on from where it was once you connect again.")
                    )
                    if queue.canResume(item.id) {
                        Button(String(localized: "Resume")) {
                            queue.resume(item.id)
                        }
                    }
                }
            default:
                progress(of: item)
            }
        } else {
            ComparisonMessage(symbol: "questionmark.circle", title: String(localized: "It is no longer in Transfers."))
        }
    }

    private func progress(of item: TransferQueue.Item) -> some View {
        VStack(spacing: 8) {
            Text(Texts.transferState(item))
                .font(.headline)
            if TransferLook.showsBar(item) {
                ProgressBar(fraction: TransferLook.fraction(item))
            }
            if TransferLook.showsAmount(item) {
                Text(([Texts.transferAmount(item)] + Texts.transferPace(item, silent: queue.silentFor != nil)).joined(separator: " · "))
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            if let seconds = queue.silentFor, queue.current?.id == item.id {
                Label(String(localized: "The server has not answered for \(seconds) s"), systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
            HStack(spacing: 8) {
                if queue.canResume(item.id) {
                    Button(String(localized: "Resume")) {
                        once { queue.resume(item.id) }
                    }
                    .keyboardShortcut(.space, modifiers: [])
                } else {
                    Button(String(localized: "Pause")) {
                        once { queue.pause(item.id) }
                    }
                    .keyboardShortcut(.space, modifiers: [])
                    .disabled(!TransferLook.canPause(item))
                }
                Button(String(localized: "Stop")) {
                    queue.stop(item.id)
                }
                .keyboardShortcut(".", modifiers: .command)
            }
            .padding(.top, 4)
        }
        .frame(width: 460)
    }

    // Resume takes the place of Pause: a second click, or Space held down, would undo the first.
    private func once(_ action: () -> Void) {
        if !RepeatedPress.isOne {
            action()
        }
    }
}

/// What a synchronization did and what it did not, when something failed or it was stopped: each failure with its reason.
private struct CarryingReport: View {
    let item: TransferQueue.Item
    let report: TransferQueue.Report

    var body: some View {
        let done = Texts.transferReportDone(report, of: item)
        VStack(spacing: 12) {
            ComparisonMessage(
                symbol: report.stopped ? "stop.circle" : "exclamationmark.triangle", title: Texts.transferReportTitle(report, of: item),
                detail: done.isEmpty ? nil : done
            )
            if !report.failures.isEmpty {
                List {
                    ForEach(report.failures.indices, id: \.self) { index in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(Formatting.isolated(report.failures[index].name))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(Formatting.isolated(report.failures[index].name))
                            Text(Texts.transferFailure(report.failures[index].reason))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .font(.callout)
                        .textSelection(.enabled)
                        .accessibilityElement(children: .combine)
                    }
                    if report.failureCount > report.failures.count {
                        Text(String(localized: "and \(report.failureCount - report.failures.count) more"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                .listStyle(.bordered)
                .frame(maxWidth: 560)
            }
        }
        .padding(.vertical, 8)
    }
}
