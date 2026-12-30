// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Core
import Darwin

extension PaneModel {
    /// Returns the folder a terminal opens in: that of the only row among these, if it is a folder, or the one the pane
    /// shows; `nil` while the pane shows none that is there.
    ///
    /// A link is not a folder, even one that leads to one.
    public func terminalFolder(for names: Set<FileItem.ID>) -> FilePath? {
        guard isAttached, let path else {
            return nil
        }
        return onlyFolder(among: names).map(path.appending) ?? path
    }

    /// Tells whether the menu of these rows offers a terminal: that of the background, or that of one folder.
    public func offersTerminal(for names: Set<FileItem.ID>) -> Bool {
        names.isEmpty || onlyFolder(among: names) != nil
    }

    private func onlyFolder(among names: Set<FileItem.ID>) -> FileItem.ID? {
        guard names.count == 1, let name = names.first, items.contains(where: { $0.id == name && $0.kind == .directory }) else {
            return nil
        }
        return name
    }
}

extension LocalDirectory {
    /// Tells whether a folder is at a path of this Mac now, for a terminal to be opened there right after: it would run
    /// what had been put in its place.
    ///
    /// - Parameter isShown: Whether it is the folder a pane shows, which may be reached through a link; that of a row may not.
    public func canOpenTerminal(in path: FilePath, isShown: Bool) -> Bool {
        let attributes = try? isShown ? targetAttributes(of: path) : linkAttributes(of: path)
        return attributes?.permissions.map { mode_t(truncatingIfNeeded: $0) & S_IFMT == S_IFDIR } ?? false
    }
}

extension ConnectionModel {
    /// Returns the command that opens a terminal in a folder of the server connected to; `nil` with no connection, or if
    /// `ssh` takes no such command.
    public func terminalCommand(in folder: FilePath) -> TerminalCommand? {
        guard case .connected = state, let entry else {
            return nil
        }
        return TerminalCommand(request: entry.request, folder: folder.bytes)
    }

    /// Tells whether the server connected to was asked for with a domain user, which `ssh` takes in no command.
    public var hasDomainUser: Bool {
        guard case .connected = state, let entry else {
            return false
        }
        return TerminalCommand.hasDomainUser(entry.request)
    }

    /// Writes in the log that a terminal was opened in a folder, with which app and, on the server, with which command.
    public func logTerminal(in folder: FilePath, with app: String, command: TerminalCommand?) {
        appendEvent("Opened a terminal in \(LogText.quoted(folder.displayText)) with \(app)")
        if let command {
            appendCommand(String(displaying: Array(command.text.utf8)))
        }
    }
}

extension WindowModel {
    /// The scripts a terminal app is given.
    public typealias Terminals = TerminalScripts

    /// Why the folder of those scripts cannot be used.
    public typealias TerminalsError = EditStoreError

    /// The `ssh` command for a terminal.
    public typealias ServerCommand = TerminalCommand
}
