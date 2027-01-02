// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Browser
import SwiftUI

/// The menus of the window that has the focus: each entry acts on its active pane and is off when it does not apply.
struct WindowCommands: Commands {
    @FocusedValue(\.windowContext) private var focused
    @FocusedValue(\.activePane) private var activePane
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("New Tab") {
                TabRequest.open(besides: context?.window, with: openWindow)
            }
            .keyboardShortcut("t", modifiers: .command)
            .disabled(context == nil)
            Divider()
            // Return and Command-Down Arrow do the same in the table, which answers them.
            Button("Open") { context?.openSelection() }
                .keyboardShortcut("o", modifiers: .command)
                .disabled(context?.canOpenSelection != true)
            let openWith = openWithApplications
            let serverApps = serverOpenWith
            Menu("Open With") {
                if let serverApps {
                    serverOpenWithItems(serverApps)
                } else if let apps = openWith {
                    if let preferred = apps.preferred {
                        Button(String(localized: "\(EditorChoice.name(of: preferred)) (default)")) {
                            context?.openSelection(with: preferred)
                        }
                        Divider()
                    }
                    ForEach(apps.others, id: \.self) { app in
                        Button(EditorChoice.name(of: app)) {
                            context?.openSelection(with: app)
                        }
                    }
                    if !apps.others.isEmpty {
                        Divider()
                    }
                    Button(String(localized: "Other…")) {
                        openWithOther(side: context?.active)
                    }
                }
            }
            .disabled(openWith == nil && serverApps == nil)
            Divider()
            Button("New Folder…") { context?.makeItem(.folder) }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(context?.canMakeItem != true)
            Button("New File…") { context?.makeItem(.file) }
                .keyboardShortcut("n", modifiers: [.command, .option])
                .disabled(context?.canMakeItem != true)
            Button("Rename") { context?.renameSelection() }
                .keyboardShortcut(KeyEquivalent(Character(UnicodeScalar(NSF2FunctionKey)!)), modifiers: [])
                .disabled(context?.canRename != true)
            // F5, the key of WinSCP, does the same, answered by the window: the keyboards of Apple keep it for dictation.
            // Two entries, as for Delete: the menu keeps the title of an entry it already has.
            if activePane == .remote {
                Button("Download to This Mac") { context?.copySelection() }
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                    .disabled(context?.canCopySelection != true)
            } else {
                Button("Upload to the Server") { context?.copySelection() }
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                    .disabled(context?.canCopySelection != true)
            }
            // The file selected in the list of open files, while that list has the keys.
            Button("Upload Now") { context?.uploadSelectedOpenFile() }
                .keyboardShortcut("u", modifiers: .command)
                .disabled(context?.canUploadSelectedOpenFile != true)
            Button("Get Info") { context?.showInfoOfSelection() }
                .keyboardShortcut("i", modifiers: .command)
                .disabled(context?.canGetInfo != true)
            // Its key, Command-Delete, is answered by the table: in a text field it deletes to the start of the line.
            // Two entries and not one with two titles: the menu keeps the title of an entry it already has.
            if activePane == .remote {
                Button("Delete…") { context?.deleteSelection() }
                    .disabled(context?.canDelete != true)
            } else {
                Button("Move to Trash") { context?.deleteSelection() }
                    .disabled(context?.canDelete != true)
            }
        }

        CommandGroup(after: .pasteboard) {
            Button("Copy Name") { context?.copyTextOfSelection(asPath: false) }
                .disabled(context?.activePane.selection.isEmpty != false)
            Button("Copy Path") { context?.copyTextOfSelection(asPath: true) }
                .keyboardShortcut("c", modifiers: [.command, .option])
                .disabled(context?.activePane.selection.isEmpty != false)
        }

        CommandGroup(after: .sidebar) {
            // What a click on the title of a column does, for the active pane.
            Menu("Sort By") {
                Picker("Sort By", selection: sort(\.column, else: .name)) {
                    ForEach(FileTable.Column.allCases, id: \.self) { column in
                        Text(column.title).tag(column.order)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
                Divider()
                Picker("Order", selection: sort(\.ascending, else: true)) {
                    Text("Ascending").tag(true)
                    Text("Descending").tag(false)
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            .disabled(context == nil)
            Toggle("Show Hidden Files", isOn: Binding(
                get: { context?.activePane.showsHidden ?? false },
                set: { context?.activePane.showsHidden = $0 }
            ))
            .keyboardShortcut(".", modifiers: [.command, .shift])
            .disabled(context == nil)
            Toggle("Show Transfers", isOn: Binding(
                get: { context?.showsTransfers ?? false },
                set: { context?.showsTransfers = $0 }
            ))
            .keyboardShortcut("t", modifiers: [.command, .option])
            .disabled(context == nil)
            Toggle("Show Open Files", isOn: Binding(
                get: { context?.showsFiles ?? false },
                set: { context?.showsFiles = $0 }
            ))
            .keyboardShortcut("o", modifiers: [.command, .option])
            .disabled(context == nil)
            Toggle("Show Log", isOn: Binding(
                get: { context?.showsLog ?? false },
                set: { context?.showsLog = $0 }
            ))
            .keyboardShortcut("l", modifiers: [.command, .shift])
            .disabled(context == nil)
            Divider()
        }

        CommandMenu("Go") {
            Button("Enclosing Folder") { context?.goUp() }
                .keyboardShortcut(.upArrow, modifiers: .command)
                .disabled(context?.canGoUp != true)
            Divider()
            Button("Back") { context?.back() }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(!(context.map { $0.activePane.isAttached && $0.activePane.canGoBack } ?? false))
            Button("Forward") { context?.forward() }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(!(context.map { $0.activePane.isAttached && $0.activePane.canGoForward } ?? false))
            Divider()
            Button("Go to Folder…") { context?.focusPathField() }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(context?.activePane.isAttached != true)
            Button("Refresh") { context?.refresh() }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(!(context.map { $0.activePane.isAttached && $0.activePane.path != nil } ?? false))
            Button("Stop") { context?.stop() }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(context?.canStop != true)
            Divider()
            // Two entries, as for Delete: the menu keeps the title of an entry it already has.
            if let context, context.refusesTerminal(context.active) {
                Button(Texts.terminalRefusedTitle) {}
                    .disabled(true)
            } else {
                Button("Open Terminal Here") { terminalRows.map { context?.openTerminal($0.names, side: $0.side) } }
                    .keyboardShortcut("t", modifiers: [.command, .shift])
                    .disabled(terminalRows == nil)
            }
            Button("Copy ssh Command") { terminalRows.map { context?.copyTerminalCommand($0.names) } }
                .disabled(terminalRows?.side != .remote)
            // Where the terminal is chosen, as «Change Editor…» leads to the editor.
            Button("Change Terminal…") { openSettings() }
        }

        CommandMenu("Connection") {
            // With no connection, the field of the list in the pane; with one, the list floating over the window.
            Button("Connect To…") { context?.showServers() }
                .keyboardShortcut("k", modifiers: .command)
                .disabled(context?.hasHelper != true)
            Button("Connect in New Tab") {
                if let listContext, let entry = listContext.selectedServer {
                    listContext.connectInNewTab(entry)
                }
            }
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(listContext?.hasHelper != true || listContext?.selectedServer == nil)
            Button("Reconnect") { context?.reconnect() }
                .keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(context?.canReconnect != true)
            Button("Disconnect") { context?.disconnect() }
                .keyboardShortcut("k", modifiers: [.command, .shift])
                .disabled(context?.canDisconnect != true)
            Button("Compare and Sync Folders…") { context?.compareFolders() }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(context?.canCompareFolders != true)
            Divider()
            // Each acts on the row chosen in the list of servers, while the list shows.
            Button("New Server…") { listContext?.newSite() }
                .keyboardShortcut("k", modifiers: [.command, .option])
                .disabled(listContext?.model.catalog.canAddSites != true)
            Button("Edit Server…") { selectedSite.map { listContext?.editSite($0) } }
                .keyboardShortcut("e", modifiers: .command)
                .disabled(selectedSite == nil)
            Button("Duplicate Server") { selectedSite.map { listContext?.duplicateSite($0) } }
                .keyboardShortcut("d", modifiers: .command)
                .disabled(selectedSite == nil || listContext?.model.catalog.canAddSites != true)
            Button("Save Server…") { listContext?.selectedServer.map { listContext?.saveAsSite($0) } }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(!(listContext.map { listContext in listContext.selectedServer.map(listContext.canSaveAsSite) ?? false } ?? false))
            // Delete in the list asks the same, and takes a recent out of the recents.
            Button("Remove from Saved…") { selectedSite.map { listContext?.askToDeleteSite($0) } }
                .disabled(selectedSite == nil)
            Button("Remove from Recents") { selectedRecent.map { listContext?.removeRecent($0) } }
                .disabled(selectedRecent == nil)
            Button("Clear Recents") { listContext?.clearRecents() }
                .disabled(listContext?.model.catalog.recents.isEmpty != false)
            // Without a connection, the password of the row chosen; with one, what it used or saved.
            Button("Forget Password…") { listContext?.askToForget(listContext?.forgetRequest) }
                .disabled(listContext?.forgetRequest == nil)
            Divider()
            Button("Resume Interrupted Copies") { context?.resumeInterrupted() }
                .disabled(context?.model.transfers.canResumeInterrupted != true)
        }

        // In the place of the help of the app, which has none: macOS would say so.
        CommandGroup(replacing: .help) {
            Button("Keyboard Shortcuts") { ShortcutsWindow.show() }
                .keyboardShortcut("?", modifiers: .command)
        }
    }

    // A part of the order of the active pane, to change it alone.
    private func sort<Part>(_ part: WritableKeyPath<FileOrder, Part>, else none: Part) -> Binding<Part> {
        Binding(
            get: { context?.activePane.sort[keyPath: part] ?? none },
            set: { context?.activePane.sort[keyPath: part] = $0 }
        )
    }

    // The rows a terminal opens for: those chosen in the active pane, if it can open there.
    private var terminalRows: (names: Set<FileItem.ID>, side: PaneSide)? {
        context.flatMap { context in
            let rows = (names: context.activePane.selection, side: context.active)
            return context.terminalPlace(rows.names, side: rows.side) == nil ? nil : rows
        }
    }

    // The apps «Open With» offers for the selection of the active pane, if it holds a file of this Mac.
    private var openWithApplications: (preferred: URL?, others: [URL])? {
        context.flatMap { $0.openWithApplications(for: $0.activePane.selection, side: $0.active) }
    }

    // What «Open With» offers for the selection of the pane of the server, if it is the active one and holds a file.
    private var serverOpenWith: WindowContext.ServerApps? {
        context.flatMap { $0.active == .remote ? $0.serverApps(for: $0.activePane.selection) : nil }
    }

    // The editors, or the viewer, for files of the server; «Other…», which refuses an app that could not be the
    // editor; and a way to the settings, where the editor is chosen.
    @ViewBuilder
    private func serverOpenWithItems(_ apps: WindowContext.ServerApps) -> some View {
        switch apps {
        case .editors(let editors):
            ForEach(editors, id: \.self) { app in
                Button(EditorChoice.label(of: app)) {
                    context?.openSelection(with: app)
                }
            }
            if !editors.isEmpty {
                Divider()
            }
        case .viewer(let viewer):
            Button(EditorChoice.name(of: viewer)) {
                context?.openSelection(with: viewer)
            }
            Divider()
        }
        Button(String(localized: "Other…")) {
            openWithOther(side: .remote)
        }
        Divider()
        Button(String(localized: "Change Editor…")) {
            openSettings()
        }
    }

    // Lets the person choose an app for the selection of a pane: the rows and the folder they are in are taken now,
    // before the panel opens, as the menu of a row does, and the files open only if the pane is still there after it.
    private func openWithOther(side: PaneSide?) {
        guard let context, let side else {
            return
        }
        context.openWithOther(context.pane(side).selection, side: side, place: context.operations(side).place)
    }

    // The window the menus act on, unless an alert or a sheet is on it: then nothing acts on it, and the entries are off.
    private var context: WindowContext? {
        focused.flatMap { $0.acceptsMenus ? $0 : nil }
    }

    // The window the entries for the row chosen in the list of servers act on: also while that list floats over it.
    private var listContext: WindowContext? {
        focused.flatMap { $0.acceptsListMenus ? $0 : nil }
    }

    // The row chosen in the list of servers, if it is of a saved site.
    private var selectedSite: ServerEntry? {
        listContext?.selectedServer.flatMap { WindowContext.isSite($0) ? $0 : nil }
    }

    // The row chosen in the list of servers, if it is among the recents.
    private var selectedRecent: ServerEntry? {
        listContext?.selectedServer.flatMap { $0.section == .recents ? $0 : nil }
    }
}
