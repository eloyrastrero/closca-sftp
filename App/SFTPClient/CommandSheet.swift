// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Browser
import SwiftUI

/// The sheet that asks whether to run a command of the `ssh` configuration on this Mac to reach a server.
///
/// The command shows whole, as it will run, and all that is not printable ASCII by its code. Cancel is the default button:
/// Return and Escape both cancel, so allowing takes going to its button, which works once all of the command has been in sight.
struct CommandSheet: View {
    let target: String
    let command: String
    // The text of the configuration, when it is not the command itself.
    let template: String?
    let question: PromptQuestion
    let connection: ConnectionModel

    @FocusState private var cancelFocused: Bool
    @State private var sawEnd = false

    // The width of the text: that of the sheet without its margins.
    private static let width: CGFloat = 500

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
            CommandText(text: command, width: Self.width, onCancel: cancel) { sawEnd = true }
            if !isAllInSight {
                Label(String(localized: "The command continues below. You can allow it once you reach the end."), systemImage: "arrow.down")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let template {
                Text(String(localized: "It is in your ssh configuration, written like this, and allowing it is for every server that uses it:"))
                    .fixedSize(horizontal: false, vertical: true)
                CommandText(text: template, width: Self.width, onCancel: cancel)
            } else {
                Text(String(localized: "It is in your ssh configuration, and allowing it is for every server that uses it."))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(String(localized: "It will run as your user each time you connect. Closca will ask again if it changes."))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(String(localized: "Cancel"), action: cancel)
                    .keyboardShortcut(.defaultAction)
                    .focused($cancelFocused)
                Button(String(localized: "Allow and Connect")) {
                    connection.answer(.accept, to: question.id)
                }
                .disabled(!isAllInSight)
            }
        }
        .padding(20)
        .frame(width: Self.width + 40)
        // The keys never start on the button that allows it, where Space would press it.
        .defaultFocus($cancelFocused, true)
        .background(EscapeKey(action: cancel))
    }

    private func cancel() {
        connection.answer(.cancel, to: question.id)
    }

    // Whether the person has had all of the command in sight: at once if it fits, or else once they reach its end.
    private var isAllInSight: Bool {
        sawEnd || CommandText.fits(command, width: Self.width)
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
    /// Called for Return and Escape, which the text would keep for itself while it has the keys.
    let onCancel: () -> Void
    /// Called when the end of the text comes in sight.
    var onEnd: () -> Void = {}

    private static let inset = NSSize(width: 6, height: 6)
    private static let maxHeight: CGFloat = 170

    /// Tells whether a text shows whole without scrolling.
    static func fits(_ text: String, width: CGFloat) -> Bool {
        height(of: text, width: width) <= maxHeight
    }

    private static func height(of text: String, width: CGFloat) -> CGFloat {
        let room = NSSize(width: width - 2 * inset.width, height: .greatestFiniteMagnitude)
        let height = attributed(text).boundingRect(with: room, options: [.usesLineFragmentOrigin, .usesFontLeading]).height
        return height.rounded(.up) + 2 * inset.height
    }

    private static func attributed(_ text: String) -> NSAttributedString {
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

        let view = KeyTextView()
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
        context.coordinator.watch(scroll)
        return scroll
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.onEnd = onEnd
        (scroll.documentView as? KeyTextView)?.onCancel = onCancel
        guard let view = scroll.documentView as? NSTextView, view.string != text else {
            return
        }
        view.textStorage?.setAttributedString(Self.attributed(text))
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        CGSize(width: width, height: min(Self.height(of: text, width: width), Self.maxHeight))
    }

    /// A text that is only read: Return and Escape cancel, Tab goes on to what follows, and the other keys move through it.
    private final class KeyTextView: NSTextView {
        var onCancel: () -> Void = {}

        override func keyDown(with event: NSEvent) {
            switch event.charactersIgnoringModifiers {
            case "\r", "\u{3}", "\u{1B}":
                onCancel()
            case "\t":
                window?.selectNextKeyView(nil)
            case "\u{19}":
                window?.selectPreviousKeyView(nil)
            default:
                super.keyDown(with: event)
            }
        }
    }

    /// Tells when a scroll view gets to the end of what it shows.
    @MainActor
    final class Coordinator: NSObject {
        var onEnd: () -> Void = {}

        func watch(_ scroll: NSScrollView) {
            scroll.contentView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(
                self, selector: #selector(moved(_:)), name: NSView.boundsDidChangeNotification, object: scroll.contentView
            )
        }

        // Only scrolling changes the bounds from the top: the first layout, with no text yet, leaves them there.
        @objc private func moved(_ notification: Notification) {
            guard let clip = notification.object as? NSClipView, let document = clip.documentView,
                  clip.bounds.minY > 0, clip.bounds.maxY >= document.frame.maxY - 1
            else {
                return
            }
            onEnd()
        }
    }
}
