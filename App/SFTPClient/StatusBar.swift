// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Browser
import SwiftUI

/// The line at the bottom: where the connection stands, what the active pane holds and does, and what `ssh` said last.
struct StatusBar: View {
    let context: WindowContext

    private func sideName(_ side: PaneSide) -> String {
        side == .local ? String(localized: "This Mac") : String(localized: "Server")
    }

    var body: some View {
        let pane = context.activePane
        let connection = context.model.connection
        HStack(spacing: 12) {
            Label {
                // The server by the name of its row, as the header of the pane names it: the site, the alias or what was typed.
                Text(Texts.connection(connection.state, named: connection.entry.map { Formatting.isolated($0.title) }))
            } icon: {
                Image(systemName: symbol(for: connection.state))
                    .foregroundStyle(color(for: connection.state))
            }
            .lineLimit(1)
            // Without a folder on the server, there is nothing to count there.
            if pane.isAttached {
                Divider()
                    .frame(height: 12)
                Text("\(sideName(context.active)): \(Texts.count(items: pane.items.count, selected: pane.selection.count))")
                    .monospacedDigit()
            }
            if let activity = Texts.activity(pane.activity) {
                ProgressView()
                    .controlSize(.mini)
                Text(activity)
                    .monospacedDigit()
            }
            // An operation shows whichever pane runs it, since it goes on while the other pane is used.
            ForEach([PaneSide.local, .remote], id: \.self) { side in
                let operations = context.operations(side)
                if let text = Texts.operation(operations.activity) {
                    ProgressView()
                        .controlSize(.mini)
                    Text(side == context.active ? text : "\(sideName(side)): \(text)")
                        .monospacedDigit()
                        .lineLimit(1)
                    if case .running(_, _, let current?) = operations.activity {
                        Text(Formatting.isolated(current))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 240, alignment: .leading)
                    }
                    Button(String(localized: "Stop")) {
                        operations.stop()
                    }
                    .controlSize(.small)
                }
            }
            // The copy that runs, in short; a click shows the copies.
            if let item = context.model.transfers.current {
                Divider()
                    .frame(height: 12)
                Button {
                    context.showTransfers()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: item.direction == .upload ? "arrow.up" : "arrow.down")
                        // A bar that moves only while the copy works, as in the list of copies.
                        if TransferLook.showsBar(item) {
                            ProgressBar(fraction: TransferLook.fraction(item))
                                .controlSize(.mini)
                                .frame(width: 60)
                        }
                        Text(Texts.transferSummary(item, silent: context.model.transfers.silentFor != nil))
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
                .help(String(localized: "Show Transfers"))
            }
            // Copies that ended with something not copied, until the list of copies has been on screen; a click shows it.
            let failed = context.model.transfers.unseenFailureCount
            if failed > 0 {
                Divider()
                    .frame(height: 12)
                Button {
                    context.showTransfers()
                } label: {
                    Label(String(localized: "\(failed) with failures"), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Show Transfers"))
            }
            // Files of the server open for editing with changes the server does not have, or whose copy lost its file: the
            // only warning while another tab shows, so it is the last to be cut. A click shows them.
            let (unsent, attention) = (context.model.openFiles.unsentCount, context.model.openFiles.attentionCount)
            if attention > 0 {
                let text = attention == unsent
                    ? String(localized: "\(unsent) files with changes not uploaded")
                    : String(localized: "\(attention) open files need attention")
                Divider()
                    .frame(height: 12)
                Button {
                    context.showOpenFiles()
                } label: {
                    Label(text, systemImage: "arrow.up.doc")
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
                .help(text + "\n" + String(localized: "Show Open Files"))
                .layoutPriority(1)
            }
            Spacer(minLength: 0)
            // A file of this Mac that did not open, for a few seconds.
            if let notice = context.openNotice {
                Label(notice, systemImage: "exclamationmark.triangle")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(notice)
            } else if let notice = connection.notice {
                let lines = notice.lines { String(localized: "(\($0) lines not shown)") }
                Text(lines.joined(separator: " "))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(lines.joined(separator: "\n"))
            }
            Button {
                context.toggleTransfers()
            } label: {
                Image(systemName: "arrow.up.arrow.down.circle")
                    .foregroundStyle(context.showsTransfers ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .iconHitArea(20)
            }
            .buttonStyle(.borderless)
            .help(context.showsTransfers ? String(localized: "Hide Transfers") : String(localized: "Show Transfers"))
            .accessibilityLabel(context.showsTransfers ? String(localized: "Hide Transfers") : String(localized: "Show Transfers"))
            Button {
                context.toggleLog()
            } label: {
                Image(systemName: "list.bullet.rectangle")
                    .foregroundStyle(context.showsLog ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .iconHitArea(20)
            }
            .buttonStyle(.borderless)
            .help(context.showsLog ? String(localized: "Hide Log") : String(localized: "Show Log"))
            .accessibilityLabel(context.showsLog ? String(localized: "Hide Log") : String(localized: "Show Log"))
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
    }

    // Green once connected, orange when it failed or was lost; the words beside it say the same, so color is never alone.
    private func color(for state: ConnectionModel.State) -> AnyShapeStyle {
        switch state {
        case .connected: AnyShapeStyle(.green)
        case .failed, .lost: AnyShapeStyle(.orange)
        case .disconnected, .resolving, .connecting, .asking: AnyShapeStyle(.secondary)
        }
    }

    private func symbol(for state: ConnectionModel.State) -> String {
        switch state {
        case .disconnected: "circle"
        case .resolving, .connecting, .asking: "circle.dotted"
        case .connected: "circle.fill"
        case .failed, .lost: "exclamationmark.circle"
        }
    }
}
