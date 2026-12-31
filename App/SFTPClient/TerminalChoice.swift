// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Browser
import Darwin
import SwiftUI

/// The terminal app folders open in: the one chosen in Settings, or the one of the Mac, or Terminal, which every Mac has.
@MainActor
@Observable
final class TerminalChoice {
    /// The terminals offered besides Terminal, by bundle identifier, with the team of Apple their certificates name.
    ///
    /// The team of iTerm2 is the one it is known by: no copy was at hand to read it from.
    static let known: [(identifier: String, team: String)] = [
        ("com.mitchellh.ghostty", "24VZTF6M5V"), ("com.googlecode.iterm2", "H7V7XYVQ7D"),
    ]

    /// Terminal, on the volume of the system, which nothing can change: its certificate names no team, and any app that
    /// Apple gave a certificate to could carry its identifier.
    static let systemTerminal = URL(filePath: "/System/Applications/Utilities/Terminal.app", directoryHint: .isDirectory)

    /// The key of the path in `UserDefaults`.
    static let defaultsKey = "terminal.path"

    @ObservationIgnored private let opener: WorkspaceOpener
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let signatures = SignatureCheck()
    @ObservationIgnored private let scripts: WindowModel.Terminals
    // What the scripts run in the place of the `ssh` of the system, in a debug build launched with another one.
    @ObservationIgnored private let program: String?
    // Writes the scripts: the disk must not hold up the main thread.
    @ObservationIgnored private let worker = Worker(name: "terminal scripts")

    /// The terminals of this Mac that are signed by who makes them, as `refreshOffered()` last found them.
    private(set) var offered: [URL] = []

    /// The terminal the Mac opens programs with, as `refreshOffered()` last found it; it counts only if it is offered.
    private var ofTheMac: URL?

    /// The path chosen, as it is kept; changes to it are seen by the views.
    private var path: String?

    init(scripts: WindowModel.Terminals, program: String?, opener: WorkspaceOpener = WorkspaceOpener(), defaults: UserDefaults = .standard) {
        self.scripts = scripts
        self.program = program
        self.opener = opener
        self.defaults = defaults
        path = defaults.string(forKey: Self.defaultsKey)
    }

    /// The terminal chosen, if it is still among those offered; or the one of the Mac, if it is too; or Terminal. `nil` if
    /// not even that one is.
    var chosen: URL? {
        offered.first { $0.path == path } ?? offered.first { $0 == ofTheMac } ?? offered.first { $0 == Self.systemTerminal }
    }

    /// Keeps an app as the terminal.
    func choose(_ app: URL) {
        defaults.set(app.path, forKey: Self.defaultsKey)
        path = app.path
    }

    /// Finds the terminals of this Mac and checks who signed them: Terminal first, and one app of each.
    func refreshOffered() async {
        ofTheMac = opener.programOpener.map(EditorChoice.normalized)
        var claims = [SignatureCheck.Claim(url: Self.systemTerminal, identifier: "com.apple.Terminal", team: nil)]
        for (identifier, team) in Self.known {
            claims += opener.applications(withIdentifier: identifier).map(EditorChoice.normalized).map {
                SignatureCheck.Claim(url: $0, identifier: identifier, team: team)
            }
        }
        var seen: Set<String> = []
        let found = await signatures.signed(claims).filter { seen.insert(Bundle(url: $0)?.bundleIdentifier ?? "").inserted }
        if found != offered {
            offered = found
        }
    }

    /// Opens a folder of this Mac in the terminal chosen or, given a command, a terminal that runs it. Tells which app
    /// opened, or why none did.
    ///
    /// - Parameter isShown: Whether it is the folder a pane shows and not that of a row.
    func open(_ folder: FilePath, isShown: Bool, running command: WindowModel.ServerCommand?) async -> Outcome {
        // Looked at again each time: what is about to run is what was checked.
        await refreshOffered()
        guard let app = chosen else {
            return .failed(String(localized: "Terminal was not found on this Mac."))
        }
        let file: URL
        if let command {
            do {
                file = WindowContext.fileURL(try await write(command))
            } catch {
                return .failed(Texts.terminalProblem(error, folder: scripts.folder))
            }
        } else {
            // Last of all: a terminal runs a file put in the place of the folder.
            guard (try? await worker.run { LocalDirectory().canOpenTerminal(in: folder, isShown: isShown) }) == true else {
                return .failed(String(localized: "That is not a folder."))
            }
            file = FileTable.Coordinator.url(of: folder, isDirectory: true)
        }
        if let cause = await opener.openInTerminal(file, with: app) {
            return .failed(cause)
        }
        return .opened(EditorChoice.name(of: app))
    }

    /// What came of opening a terminal: the name of the app, or the cause.
    enum Outcome {
        case opened(String)
        case failed(String)
    }

    private func write(_ command: WindowModel.ServerCommand) async throws -> [UInt8] {
        let scripts = scripts
        let program = program
        return try await worker.run {
            if let program {
                return try scripts.write(command, running: program)
            }
            return try scripts.write(command)
        }
    }
}

/// The terminals of this Mac, as Settings shows them: a list, or only the name when there is one.
struct TerminalPicker: View {
    let choice: TerminalChoice

    var body: some View {
        if choice.offered.count > 1 {
            Picker(String(localized: "Terminal"), selection: Binding(
                get: { choice.chosen },
                set: { app in
                    if let app {
                        choice.choose(app)
                    }
                }
            )) {
                ForEach(choice.offered, id: \.self) { app in
                    Text(EditorChoice.name(of: app)).tag(Optional(app))
                }
            }
        } else {
            LabeledContent(String(localized: "Terminal")) {
                Text((choice.chosen ?? TerminalChoice.systemTerminal).deletingPathExtension().lastPathComponent)
            }
        }
    }
}
