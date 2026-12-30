// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Browser
import SwiftUI

/// The settings of the app (Command-Comma): the text editor files of the server and scripts open with, the terminal,
/// and the commands of the `ssh` configuration the person allowed, if there is any.
struct SettingsView: View {
    let choice: EditorChoice
    let terminals: TerminalChoice
    let commands: AllowedCommands

    var body: some View {
        // The look of System Settings: the setting in a group, and what it does under it.
        Form {
            Section {
                EditorPicker(candidates: choice.offered, choice: choice, selection: Binding(
                    get: { choice.chosen },
                    set: { app in
                        if let app {
                            choice.choose(app)
                        }
                    }
                ))
            } footer: {
                Text(String(localized: "Files of the server and scripts open with this editor."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section {
                TerminalPicker(choice: terminals)
            } footer: {
                Text(String(localized: "The app “Open Terminal Here” uses."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // Also when none is left to show and the last one could not be taken away: that has to be said somewhere.
            if !commands.entries.isEmpty || commands.problem != nil {
                Section {
                    if !commands.entries.isEmpty {
                        AllowedCommandsList(commands: commands)
                    }
                } header: {
                    Text(String(localized: "Allowed commands"))
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(String(localized: "Commands of your ssh configuration (ProxyCommand) that run without asking when you connect."))
                            .foregroundStyle(.secondary)
                        if let problem = commands.problem {
                            Text(Texts.commandNotRemoved(problem))
                                .foregroundStyle(.red)
                        }
                    }
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(width: 460)
        // As tall as what it holds: the window of the settings takes the size of its content.
        .fixedSize(horizontal: false, vertical: true)
        .task {
            await choice.refreshOffered()
            await terminals.refreshOffered()
        }
        .task {
            await commands.refresh()
        }
    }
}

/// The commands allowed, each with a button that takes it away; many of them scroll, so that the window keeps its size.
private struct AllowedCommandsList: View {
    let commands: AllowedCommands

    /// How many show without scrolling.
    private static let shown = 5

    var body: some View {
        if commands.entries.count > Self.shown {
            ScrollView {
                rows
            }
            // The form around it does not scroll, and says so to all it holds.
            .scrollDisabled(false)
            .frame(height: 170)
        } else {
            rows
        }
    }

    private var rows: some View {
        VStack(spacing: 8) {
            ForEach(commands.entries) { entry in
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: entry.text)
                        .font(.system(.callout, design: .monospaced))
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(entry.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button(String(localized: "Remove")) {
                        Task { await commands.remove(entry) }
                    }
                    .controlSize(.small)
                    .help(String(localized: "Ask about this command again"))
                }
            }
        }
    }
}
