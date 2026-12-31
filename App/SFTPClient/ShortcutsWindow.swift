// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Browser
import SwiftUI

/// The keyboard shortcuts of the app, by the menu each one is in, and those of the window, which no menu shows.
@MainActor
enum Shortcuts {
    struct Row: Identifiable {
        let title: String
        let keys: String
        var id: String { title }
    }

    struct Group: Identifiable {
        let title: String
        let rows: [Row]
        var id: String { title }
    }

    /// Reads them from the menus, which are what works: macOS changes some with the layout of the keyboard, as `⌘[` to
    /// `⌘Ñ` on a Spanish one, and the person can change others in System Settings.
    static func inMenus() -> [Group] {
        guard let bar = NSApp.mainMenu else {
            return []
        }
        return bar.items.compactMap { entry in
            // Without what every app has, which is known: the menus of editing, windows and help, and hiding the app.
            guard let menu = entry.submenu, menu !== NSApp.helpMenu, menu !== NSApp.windowsMenu,
                  !menu.items.contains(where: { $0.action == #selector(NSText.cut(_:)) })
            else {
                return nil
            }
            let rows = menu.items.filter { ![#selector(NSApplication.hide(_:)), #selector(NSApplication.hideOtherApplications(_:))].contains($0.action) }
                .compactMap(row)
            return rows.isEmpty ? nil : Group(title: menu.title, rows: rows)
        }
    }

    /// The keys the lists answer (`PaneTableView.keyDown`, the queue of copies and the list of servers), and those of the
    /// tabs, which macOS puts in the menu once it opens.
    static var inWindow: Group {
        Group(title: String(localized: "In the Window"), rows: [
            Row(title: String(localized: "Open"), keys: joined("↩", "⌘↓")),
            Row(title: String(localized: "Go to Other Pane"), keys: "⇥"),
            Row(title: String(localized: "Go to This Mac or the Server"), keys: joined("⌘←", "⌘→")),
            Row(title: String(localized: "Copy to Other Pane"), keys: "⇧⌘C"),
            Row(title: String(localized: "Delete or Move to Trash"), keys: "⌘⌫"),
            Row(title: String(localized: "Stop"), keys: "⎋"),
            Row(title: String(localized: "Pause or Resume Transfer"), keys: String(localized: "Space")),
            Row(title: String(localized: "Remove from Transfers, Open Files or Servers"), keys: "⌫"),
            Row(title: String(localized: "Next or Previous Tab"), keys: joined("⌃⇥", "⌃⇧⇥")),
        ])
    }

    /// The keys of the sheet that compares two folders, which covers the menus.
    static var inComparison: Group {
        Group(title: String(localized: "When Comparing Folders"), rows: [
            Row(title: String(localized: "Compare Again"), keys: "⌘R"),
            Row(title: String(localized: "Upload or Download"), keys: joined("⌘→", "⌘←")),
            Row(title: String(localized: "Choose What to Show"), keys: "⌘1 – ⌘5"),
            Row(title: String(localized: "Open or Close a Folder"), keys: joined("→", "←")),
            Row(title: String(localized: "Mark or Unmark"), keys: String(localized: "Space")),
            Row(title: String(localized: "Upload or Download What Is Marked"), keys: "⌘↩"),
        ])
    }

    private static func joined(_ first: String, _ second: String) -> String {
        String(localized: "\(first) or \(second)", comment: "Two keyboard shortcuts that do the same")
    }

    private static func row(of item: NSMenuItem) -> Row? {
        let modifiers = item.keyEquivalentModifierMask
        // Those of the Globe key place the window, as in every app.
        guard !item.isSeparatorItem, !item.isAlternate, !modifiers.contains(.function) else {
            return nil
        }
        var held: ShortcutText.Modifiers = []
        for (flag, modifier) in [(NSEvent.ModifierFlags.control, ShortcutText.Modifiers.control), (.option, .option), (.shift, .shift), (.command, .command)]
        where modifiers.contains(flag) {
            held.insert(modifier)
        }
        return ShortcutText.of(item.keyEquivalent, held).map { Row(title: item.title, keys: $0) }
    }
}

/// The window that lists the shortcuts, in Help: one for the whole app, of AppKit so that macOS neither brings it back at
/// the next launch nor makes a tab of it.
@MainActor
final class ShortcutsWindow: NSWindow {
    private static var shown: ShortcutsWindow?

    /// Shows the window, in the middle of the screen the first time.
    static func show() {
        let window = shown ?? ShortcutsWindow()
        shown = window
        window.makeKeyAndOrderFront(nil)
    }

    private init() {
        super.init(contentRect: .zero, styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        title = String(localized: "Keyboard Shortcuts")
        isReleasedWhenClosed = false
        isRestorable = false
        tabbingMode = .disallowed
        contentViewController = NSHostingController(rootView: ShortcutsView())
        // Taking a view, a window becomes as small as it can.
        setContentSize(NSSize(width: 720, height: 740))
        center()
    }

    // Escape closes it, as it closes a panel.
    override func cancelOperation(_ sender: Any?) {
        performClose(sender)
    }
}

/// The shortcuts in two columns, to be seen at a glance; they scroll if the window is made small.
struct ShortcutsView: View {
    @State private var groups: [Shortcuts.Group] = []

    var body: some View {
        ScrollView {
            HStack(alignment: .top, spacing: 40) {
                column(Array(groups.prefix(split)))
                column(Array(groups.dropFirst(split)))
            }
            .padding(24)
        }
        .frame(minWidth: 480, minHeight: 240)
        .onAppear(perform: read)
        // Another layout of the keyboard changes some.
        .onReceive(NotificationCenter.default.publisher(for: NSTextInputContext.keyboardSelectionDidChangeNotification)) { _ in
            read()
        }
    }

    // How many groups go in the first column: those that hold half of the rows.
    private var split: Int {
        let lines = groups.map { $0.rows.count + 2 }
        let half = lines.reduce(0, +) / 2
        var sum = 0
        return lines.prefix { count in
            sum += count
            return sum - count / 2 <= half
        }.count
    }

    private func read() {
        groups = Shortcuts.inMenus() + [Shortcuts.inWindow, Shortcuts.inComparison]
    }

    private func column(_ groups: [Shortcuts.Group]) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            ForEach(groups) { group in
                VStack(alignment: .leading, spacing: 6) {
                    Text(group.title)
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(group.rows) { row in
                        HStack(alignment: .firstTextBaseline, spacing: 16) {
                            Text(row.title)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            Text(row.keys)
                                .foregroundStyle(.secondary)
                                .fixedSize()
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
