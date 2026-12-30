// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Browser
import SwiftUI

/// The sheet that asks whether to run a command of the `ssh` configuration on this Mac to reach a server.
///
/// The command shows whole, as it will run, and all that is not printable ASCII by its code. Cancel is the default button:
/// Return and Escape both cancel, so allowing takes going to its button.
struct CommandSheet: View {
    let target: String
    let command: String
    // The text of the configuration, when it is not the command itself.
    let template: String?
    let question: PromptQuestion
    let connection: ConnectionModel

    @FocusState private var cancelFocused: Bool

    // The width of the text: that of the sheet without its margins.
    private static let width: CGFloat = 500

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
            CommandText(text: command, width: Self.width)
            if let template {
                Text(String(localized: "It is in your ssh configuration, written like this, and allowing it is for every server that uses it:"))
                    .fixedSize(horizontal: false, vertical: true)
                CommandText(text: template, width: Self.width)
            } else {
                Text(String(localized: "It is in your ssh configuration, and allowing it is for every server that uses it."))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(String(localized: "It will run as your user each time you connect. Closca will ask again if it changes."))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(String(localized: "Cancel")) {
                    connection.answer(.cancel, to: question.id)
                }
                .keyboardShortcut(.defaultAction)
                .focused($cancelFocused)
                Button(String(localized: "Allow and Connect")) {
                    connection.answer(.accept, to: question.id)
                }
            }
        }
        .padding(20)
        .frame(width: Self.width + 40)
        // The keys never start on the command nor on the button that allows it, where Space would press it.
        .defaultFocus($cancelFocused, true)
        .background(EscapeKey { connection.answer(.cancel, to: question.id) })
    }

    // Which server the command opens the way to: the destination, or the jump crossed first.
    private var title: String {
        if let jump = connection.jumpServer(at: question.origin) {
            return String(localized: "To reach \(jump), on the way to \(target), a command has to run on this Mac")
        }
        return String(localized: "To reach \(target), a command has to run on this Mac")
    }
}

/// A command as it is, to read and to select: fixed-width and broken at any character, so that none of it is past the
/// edge and no hyphen appears that it does not have. A long one scrolls, with a bar that is always in sight.
private struct CommandText: NSViewRepresentable {
    let text: String
    let width: CGFloat

    private static let inset = NSSize(width: 6, height: 6)
    private static let maxHeight: CGFloat = 170

    private var attributed: NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byCharWrapping
        style.hyphenationFactor = 0
        return NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: style,
        ])
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .legacy
        scroll.drawsBackground = true
        scroll.backgroundColor = .quaternarySystemFill
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 6

        let view = NSTextView()
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.drawsBackground = false
        view.textContainerInset = Self.inset
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.setAccessibilityLabel(String(localized: "Command"))
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView, view.string != text else {
            return
        }
        view.textStorage?.setAttributedString(attributed)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        let room = NSSize(width: width - 2 * Self.inset.width, height: .greatestFiniteMagnitude)
        let height = attributed.boundingRect(with: room, options: [.usesLineFragmentOrigin, .usesFontLeading]).height
        return CGSize(width: width, height: min(height.rounded(.up) + 2 * Self.inset.height, Self.maxHeight))
    }
}
