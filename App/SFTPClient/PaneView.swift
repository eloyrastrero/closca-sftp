// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Browser
import SwiftUI

/// One half of a window: whose it is, the way to move, where it is, why something is missing, and the rows.
///
/// The pane of the server shows the list of servers instead while there is no connection, or the last one failed.
struct PaneView: View {
    let side: PaneSide
    let context: WindowContext

    /// The height of the line on top of each pane, the same on both sides so that their rows line up.
    static let headerHeight: CGFloat = 26

    // How much of its colour the header of a server takes: seen from afar, with the texts on it still reading well in
    // light and in dark.
    private static let headerTintOpacity = 0.22

    @State private var typedPath = ""
    @FocusState private var editsPath: Bool
    // Whether there is room for the verb beside the arrow that copies.
    @State private var isWide = false
    // Whether the connection being made has gone a while with no answer from the server.
    @State private var waitsLong = false
    // Whether ssh asked something in the connection being made: then the server did answer.
    @State private var askedInAttempt = false
    @AppStorage private var sortColumn: String
    @AppStorage private var sortAscending: Bool
    @AppStorage private var showsHidden: Bool

    init(side: PaneSide, context: WindowContext) {
        self.side = side
        self.context = context
        _sortColumn = AppStorage(wrappedValue: FileOrder.Column.name.rawValue, "\(side.rawValue).sortColumn")
        _sortAscending = AppStorage(wrappedValue: true, "\(side.rawValue).sortAscending")
        _showsHidden = AppStorage(wrappedValue: false, "\(side.rawValue).showsHidden")
    }

    private var pane: PaneModel {
        context.pane(side)
    }

    private var canCopy: Bool {
        context.canCopy(from: side) && !pane.selection.isEmpty
    }

    // Whether the menus and the keys act on this pane, which its name says too, in bold.
    private var isActive: Bool {
        context.active == side
    }

    var body: some View {
        VStack(spacing: 0) {
            if side == .remote, context.showsServerList {
                ServerPickerView(context: context, placement: .pane)
            } else {
                header
                    .frame(height: Self.headerHeight)
                    .background(headerTint)
                Divider()
                navigation
                Divider()
                banner
                ZStack {
                    FileTable(
                        pane: pane,
                        side: side,
                        context: context,
                        items: pane.items,
                        selection: pane.selection,
                        sort: pane.sort,
                        path: pane.path,
                        isStale: pane.isStale
                    )
                    placeholder
                }
            }
        }
        .task(id: waitsForServer) {
            waitsLong = false
            guard waitsForServer else {
                return
            }
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled {
                waitsLong = true
            }
        }
        .onChange(of: context.model.connection.state) { _, state in
            switch state {
            case .asking:
                askedInAttempt = true
            case .resolving, .connecting:
                break
            case .disconnected, .connected, .failed, .lost:
                askedInAttempt = false
            }
        }
        .onAppear {
            pane.sort = FileOrder(column: FileOrder.Column(rawValue: sortColumn) ?? .name, ascending: sortAscending)
            pane.showsHidden = showsHidden
            typedPath = pane.pathText
        }
        .onChange(of: pane.sort) { _, sort in
            sortColumn = sort.column.rawValue
            sortAscending = sort.ascending
        }
        .onChange(of: pane.showsHidden) { _, shows in
            showsHidden = shows
        }
        .onChange(of: pane.path) {
            if !editsPath {
                typedPath = pane.pathText
            }
        }
        .onChange(of: editsPath) { _, edits in
            if edits {
                context.active = side
                context.editedPaths.insert(side)
            } else {
                context.editedPaths.remove(side)
            }
        }
        .onDisappear {
            context.editedPaths.remove(side)
        }
        .onChange(of: context.pathFieldRequests) {
            if context.active == side {
                editsPath = true
            }
        }
    }

    // MARK: Header

    // Whose files the pane shows: this Mac, or the server, by its site and where it goes, with the way to disconnect.
    @ViewBuilder
    private var header: some View {
        HStack(spacing: 6) {
            if side == .local {
                Text(String(localized: "This Mac"))
                    .fontWeight(isActive ? .semibold : .regular)
                    .foregroundStyle(isActive ? .primary : .secondary)
                Spacer(minLength: 0)
            } else {
                if let entry = context.model.connection.entry {
                    // The name in the font of the system: the site's, the alias, or what was typed; where it goes, in
                    // grey and monospaced beside it, as far as it is known.
                    Text(Formatting.isolated(entry.title))
                        .fontWeight(isActive ? .semibold : .regular)
                        // On a colour, the grey of the other texts reads worse than on the plain window.
                        .foregroundStyle(isActive || entry.color != nil ? .primary : .secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityValue(entry.color.map(SiteColorDot.name) ?? "")
                    if let address = headerAddress(of: entry) {
                        Text(Formatting.isolated(address))
                            .font(.system(.callout, design: .monospaced))
                            .foregroundStyle(entry.color == nil ? .secondary : .primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer(minLength: 4)
                Button {
                    context.disconnect()
                } label: {
                    Label(disconnectTitle, systemImage: "eject")
                        .labelStyle(.iconOnly)
                        .iconHitArea()
                }
                .buttonStyle(.borderless)
                .help(disconnectTitle)
            }
        }
        // The size of the text of the system, so that whose files a pane shows reads at a glance.
        .font(.body)
        .padding(.leading, 10)
        .padding(.trailing, 4)
    }

    // The colour of the server behind its whole header, so that which one it is reads without looking for it; nothing for
    // one without a colour, nor for this Mac.
    private var headerTint: Color {
        guard side == .remote, let color = context.model.connection.entry?.color else {
            return .clear
        }
        return SiteColorDot.paint(color).opacity(Self.headerTintOpacity)
    }

    // Where a server of the header goes, as `user@host:port`: a site's, unless it is its name; otherwise, once the
    // configuration resolved it to something else than its name.
    private func headerAddress(of entry: ServerEntry) -> String? {
        if WindowContext.isSite(entry), entry.destination != entry.title {
            return entry.destination
        }
        guard let resolved = context.model.connection.resolvedDestination else {
            return nil
        }
        return resolved.port == 22 ? resolved.userAtHost : "\(resolved.userAtHost):\(resolved.port)"
    }

    // While the connection is being made, the button gives it up; once made or lost, it disconnects and shows the list again.
    private var disconnectTitle: String {
        context.isConnecting ? String(localized: "Cancel Connecting") : String(localized: "Disconnect")
    }

    // The connection is being made and the server has said nothing yet: no question has come from ssh.
    private var waitsForServer: Bool {
        guard side == .remote, case .connecting = context.model.connection.state else {
            return false
        }
        return !askedInAttempt
    }

    // MARK: Navigation

    private var navigation: some View {
        HStack(spacing: 2) {
            // Which side this pane shows; the one the menus and the keys act on has it in the accent color.
            Image(systemName: side == .local ? "laptopcomputer" : "server.rack")
                .foregroundStyle(context.active == side ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .animation(.easeOut(duration: 0.15), value: context.active == side)
                .frame(width: 26)
                .help(sideTitle)
                .accessibilityLabel(sideTitle)

            Button {
                context.active = side
                let pane = pane
                Task { await pane.back() }
            } label: {
                Label(String(localized: "Back"), systemImage: "chevron.left")
                    .iconHitArea()
            }
            .disabled(!pane.isAttached || !pane.canGoBack, help: String(localized: "Back"))

            Button {
                context.active = side
                let pane = pane
                Task { await pane.forward() }
            } label: {
                Label(String(localized: "Forward"), systemImage: "chevron.right")
                    .iconHitArea()
            }
            .disabled(!pane.isAttached || !pane.canGoForward, help: String(localized: "Forward"))

            Button {
                context.active = side
                let pane = pane
                Task { await pane.goUp() }
            } label: {
                Label(String(localized: "Enclosing Folder"), systemImage: "arrow.up")
                    .iconHitArea()
            }
            .disabled(!pane.isAttached || pane.path.map(\.isRoot) ?? true, help: String(localized: "Enclosing Folder"))

            TextField(String(localized: "Path"), text: $typedPath)
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
                // Where the pane is shows at the end of a path: what is cut while it is not edited is its start.
                .truncationMode(.head)
                .padding(.horizontal, 4)
                .focused($editsPath)
                .disabled(!pane.isAttached)
                .onSubmit {
                    let pane = pane
                    let typed = typedPath
                    Task {
                        await pane.go(toTyped: typed)
                        if pane.failure == nil {
                            typedPath = pane.pathText
                        }
                        context.focusTable(side)
                    }
                }
                .onExitCommand {
                    typedPath = pane.pathText
                    context.focusTable(side)
                }

            // What the keyboard does with Shift-Command-N and Option-Command-N, at hand for the mouse.
            Menu {
                Button(String(localized: "New Folder…")) {
                    context.makeItem(.folder, side: side)
                }
                Button(String(localized: "New File…")) {
                    context.makeItem(.file, side: side)
                }
            } label: {
                Label(String(localized: "New Folder or File"), systemImage: "plus")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: IconHitArea.side, height: IconHitArea.side)
            .contentShape(Rectangle())
            .accessibilityLabel(String(localized: "New Folder or File"))
            .disabled(!context.canOperate(side), help: String(localized: "New Folder or File"))

            // What the keyboard does with Shift-Command-T, at hand for the mouse.
            Button {
                context.active = side
                context.openTerminal(pane.selection, side: side)
            } label: {
                Label(String(localized: "Open Terminal Here"), systemImage: "terminal")
                    .iconHitArea()
            }
            .disabled(
                context.terminalPlace(pane.selection, side: side) == nil,
                help: context.refusesTerminal(side) ? Texts.terminalRefused : String(localized: "Open Terminal Here")
            )

            actions

            // What the keyboard does with Shift-Command-C, at hand for the mouse: the arrow points to the other pane.
            Button {
                context.active = side
                context.copySelection()
            } label: {
                let verb = Text(Texts.verb(side == .local ? .upload : .download))
                let arrow = Image(systemName: side == .local ? "arrow.right" : "arrow.left")
                if !isWide {
                    arrow
                        .iconHitArea()
                } else {
                    HStack(spacing: 4) {
                        if side == .local {
                            verb
                            arrow
                        } else {
                            arrow
                            verb
                        }
                    }
                    .fixedSize()
                    // As dark as the icons beside it: a borderless button greys its text, which would look turned off.
                    .foregroundStyle(Color(nsColor: canCopy ? .labelColor : .secondaryLabelColor))
                    .padding(.horizontal, 6)
                    .frame(height: IconHitArea.side)
                    .contentShape(Rectangle())
                }
            }
            .accessibilityLabel(copyTitle(isolating: false))
            .disabled(!canCopy, help: copyTitle(isolating: true) + " (⇧⌘C)")
        }
        .onGeometryChange(for: Bool.self) { $0.size.width >= 440 } action: { isWide = $0 }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .padding(.horizontal, 4)
        .padding(.vertical, 4)
    }

    // What the menus do with the rows chosen and with the folder, at hand for the mouse.
    private var actions: some View {
        let names = pane.selection
        // Where they are, taken with them: the pane may go to another folder while the menu is open.
        let place = context.operations(side).place
        return Menu {
            Button(String(localized: "Rename")) {
                context.active = side
                names.first.map { context.rename($0, side: side, place: place) }
            }
            .disabled(!context.canOperate(side) || names.count != 1)
            Button(String(localized: "Get Info")) {
                context.showInfo(names, side: side, place: place)
            }
            .disabled(names.isEmpty)
            Button(String(localized: "Copy Path")) {
                if place == context.operations(side).place {
                    context.copyText(of: names, side: side, asPath: true)
                }
            }
            .disabled(names.isEmpty)
            Button(side == .local ? String(localized: "Move to Trash") : String(localized: "Delete…")) {
                context.delete(names, side: side, place: place)
            }
            .disabled(!context.canOperate(side) || names.isEmpty)
            Divider()
            Button(String(localized: "Refresh")) {
                let pane = pane
                Task { await pane.refresh() }
            }
            Toggle(String(localized: "Show Hidden Files"), isOn: Binding(get: { pane.showsHidden }, set: { pane.showsHidden = $0 }))
        } label: {
            Label(String(localized: "More Actions"), systemImage: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: IconHitArea.side, height: IconHitArea.side)
        .contentShape(Rectangle())
        .accessibilityLabel(String(localized: "More Actions"))
        .disabled(!pane.isAttached || pane.path == nil, help: String(localized: "More Actions"))
    }

    // What the icon at the start of the bar says: this Mac, or the server and whom it is connected to.
    private var sideTitle: String {
        guard side == .remote else {
            return String(localized: "This Mac")
        }
        return context.serverName.map { String(localized: "Server \(Formatting.isolated($0))") } ?? String(localized: "Server")
    }

    // The marks that keep a name left to right are for the eye; a screen reader is better without them.
    private func copyTitle(isolating: Bool) -> String {
        // With no folder on the other side, as with no connection, it says only where the copy would go.
        guard let name = context.destinationName(from: side) else {
            return side == .local ? String(localized: "Upload to the Server") : String(localized: "Download to This Mac")
        }
        let destination = isolating ? Formatting.isolated(name) : name
        return side == .local ? String(localized: "Upload to “\(destination)”") : String(localized: "Download to “\(destination)”")
    }

    // The lost connection, and whether it left copies interrupted.
    private var lostText: String {
        let lost = String(localized: "The connection was lost; this is what the folder held.")
        guard context.model.transfers.items.contains(where: { $0.state == .interrupted }) else {
            return lost
        }
        return lost + " " + String(localized: "The copies were interrupted; once connected again, they can go on.")
    }

    @ViewBuilder
    private var banner: some View {
        if pane.isStale, case .lost = context.model.connection.state {
            Notice(symbol: "bolt.horizontal.circle", text: lostText) {
                Button(String(localized: "Details")) {
                    context.showLostConnection()
                }
                Button(String(localized: "Reconnect")) {
                    context.reconnect()
                }
            }
        } else if waitsLong, pane.isStale {
            // Connecting again, with the rows of before in grey.
            Notice(symbol: "clock", text: Texts.noAnswerYet)
        } else if let failure = pane.failure {
            Notice(symbol: "exclamationmark.triangle", text: Texts.failure(failure))
        } else if let incomplete = pane.incomplete {
            Notice(symbol: "exclamationmark.circle", text: Texts.incomplete(incomplete))
        }
    }

    // Connecting for the first time: to what, a way to give it up and, after a while with no answer, a hint.
    @ViewBuilder
    private var placeholder: some View {
        if side == .remote, context.isConnecting, !pane.isAttached, pane.items.isEmpty {
            VStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(connectingText)
                    .lineLimit(2)
                    .truncationMode(.middle)
                if let entry = context.model.connection.entry, WindowContext.isSite(entry) {
                    Text(Formatting.isolated(entry.destination))
                        .font(.system(.body, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Button(String(localized: "Cancel")) {
                    context.disconnect()
                }
                if waitsLong {
                    Text(Texts.noAnswerYet)
                        .font(.callout)
                        .wrapsInPane()
                        .padding(.top, 4)
                }
            }
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding()
            .frame(maxWidth: 360)
        }
    }

    // Says to what the connection is being made: the name of the site, or the place typed, and where ssh
    // goes once its configuration is read, when that is another place.
    private var connectingText: String {
        let connection = context.model.connection
        guard let entry = connection.entry else {
            return Texts.connection(connection.state)
        }
        let name = Formatting.isolated(entry.title)
        switch connection.state {
        case .resolving:
            return String(localized: "Reading the ssh configuration…")
        case .asking:
            return String(localized: "\(name) is waiting for an answer")
        default:
            // Through a jump it says so always, whether the jump comes from the site or from the configuration.
            let jump = Formatting.jumps(connection.jumpServers)
            guard let destination = connection.resolvedDestination else {
                return jump.map { String(localized: "Connecting to \(name) through \($0)…") } ?? String(localized: "Connecting to \(name)…")
            }
            let account = Formatting.isolated(destination.userAtHost)
            // A port is a name more than a number: it is never written with a separator of thousands.
            let port = String(destination.port)
            return jump.map { String(localized: "Connecting to \(name) (\(account), port \(port)) through \($0)…") }
                ?? String(localized: "Connecting to \(name) (\(account), port \(port))…")
        }
    }
}

/// A line above the rows that says why they are not all there.
private struct Notice<Actions: View>: View {
    let symbol: String
    let text: String
    @ViewBuilder let actions: Actions

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: symbol)
                .foregroundStyle(.orange)
            Text(text)
                .lineLimit(3)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            actions
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.bar)
    }
}

extension Notice where Actions == EmptyView {
    init(symbol: String, text: String) {
        self.init(symbol: symbol, text: text) { EmptyView() }
    }
}

/// The room an icon button takes to be clicked: more than its drawing, which a trackpad easily misses.
enum IconHitArea {
    static let side: CGFloat = 24
}

extension View {
    /// Makes the whole square around an icon take the click, not only its drawing.
    func iconHitArea(_ side: CGFloat = IconHitArea.side) -> some View {
        frame(width: side, height: side)
            .contentShape(Rectangle())
    }

    /// Disables the view when told to, and shows its help all the same: what a button does is worth knowing then too.
    func disabled(_ isDisabled: Bool, help text: String) -> some View {
        disabled(isDisabled)
            .help(text)
            .overlay {
                // A disabled control takes no pointer and shows no help, so a clear shape over it, which does nothing, shows it.
                if isDisabled {
                    Color.clear
                        .contentShape(Rectangle())
                        .help(text)
                        .accessibilityHidden(true)
                }
            }
    }
}

extension View {
    /// Lets a text of a pane take the lines it needs, up to four.
    ///
    /// The split view asks how tall it is with no width at all: without a limit it would be as tall as one word on each
    /// line, more than the window, which then never ends laying itself out, and macOS closes the app.
    func wrapsInPane() -> some View {
        lineLimit(4).fixedSize(horizontal: false, vertical: true)
    }
}
