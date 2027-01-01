// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import AppKit
import Browser
import SwiftUI

/// The log of a connection, folded under the panes: the command, what `ssh` wrote, and what happened.
struct LogView: View {
    let log: LogBuffer

    var body: some View {
        LogText(lines: log.lines, showsTime: true)
            .accessibilityLabel(String(localized: "Log"))
    }
}

/// Lines of a log in a text view: fixed-width, selectable, and following the end unless scrolled up by hand.
///
/// Each line is added once, and the lines the log leaves out go from the view too, so a long
/// log costs no more each time than the lines that changed. Who wrote a line shows in its
/// colour, which no text from a server can fake: this program's own lines in the accent colour,
/// the command in grey, and `ssh` in the colour of plain text.
struct LogText: NSViewRepresentable {
    let lines: [LogBuffer.Line]
    // Whether each line starts with when it was written, as far as there is room for it.
    var showsTime = false
    // The most height to ask for to show every line, or nil to take the height given.
    var fitsUpTo: CGFloat?

    // The space around the text, and on each side of every line inside it.
    private static let inset: CGFloat = 6
    private static let padding: CGFloat = 5

    /// Returns the whole log as text, each line with its time, to paste it somewhere else.
    static func copied(_ lines: [LogBuffer.Line]) -> String {
        lines.map { "\(time(of: $0))  \($0.text)\n" }.joined()
    }

    // As a log writes it, the same in every language.
    private static func time(of line: LogBuffer.Line) -> String {
        line.date.formatted(.verbatim(
            "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)",
            timeZone: .current, calendar: Calendar(identifier: .gregorian)
        ))
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.borderType = .noBorder
        scroll.autohidesScrollers = true
        if let text = scroll.documentView as? NSTextView {
            text.isEditable = false
            text.isSelectable = true
            text.isRichText = false
            text.usesFindBar = true
            text.isIncrementalSearchingEnabled = true
            text.isAutomaticLinkDetectionEnabled = false
            text.textContainerInset = NSSize(width: Self.inset, height: Self.inset)
            text.textContainer?.lineFragmentPadding = Self.padding
            text.baseWritingDirection = .leftToRight
            text.layoutManager?.allowsNonContiguousLayout = true
            context.coordinator.text = text
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.show(lines, withTime: showsTime, in: scroll)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard let fitsUpTo, let width = proposal.width, width.isFinite else {
            return nil
        }
        let text = NSMutableAttributedString()
        for line in lines {
            text.append(Coordinator.piece(for: line, withTime: showsTime))
        }
        let room = NSSize(width: max(width - 2 * (Self.inset + Self.padding), 1), height: .greatestFiniteMagnitude)
        let height = text.boundingRect(with: room, options: [.usesLineFragmentOrigin, .usesFontLeading]).height
        return CGSize(width: width, height: min(fitsUpTo, ceil(height) + 2 * Self.inset))
    }

    @MainActor
    final class Coordinator {
        weak var text: NSTextView?
        // The lines in the view, by number, with how many UTF-16 units each one takes there.
        private var shown: [(id: Int, length: Int)] = []

        func show(_ lines: [LogBuffer.Line], withTime: Bool, in scroll: NSScrollView) {
            guard let text, let storage = text.textStorage else {
                return
            }
            let followsEnd = Self.isAtEnd(scroll)
            storage.beginEditing()
            let first = lines.first?.id ?? Int.max
            var dropped = 0
            var droppedLength = 0
            while dropped < shown.count, shown[dropped].id < first {
                droppedLength += shown[dropped].length
                dropped += 1
            }
            if dropped > 0 {
                storage.deleteCharacters(in: NSRange(location: 0, length: droppedLength))
                shown.removeFirst(dropped)
            }
            let last = shown.last?.id ?? -1
            for line in lines where line.id > last {
                let piece = Self.piece(for: line, withTime: withTime)
                storage.append(piece)
                shown.append((line.id, piece.length))
            }
            storage.endEditing()
            if followsEnd {
                text.scrollRangeToVisible(NSRange(location: storage.length, length: 0))
                if isFirstShow {
                    // A view just made has no size yet: the end is only in reach once it is laid out.
                    DispatchQueue.main.async { [weak text] in
                        text.map { $0.scrollRangeToVisible(NSRange(location: $0.textStorage?.length ?? 0, length: 0)) }
                    }
                }
            }
            isFirstShow = false
        }

        private var isFirstShow = true

        private static func isAtEnd(_ scroll: NSScrollView) -> Bool {
            guard let document = scroll.documentView else {
                return true
            }
            return scroll.contentView.bounds.maxY >= document.frame.height - 4
        }

        // A line as the view shows it, with its colour and its line break.
        static func piece(for line: LogBuffer.Line, withTime: Bool) -> NSAttributedString {
            let piece = NSMutableAttributedString()
            if withTime {
                var attributes = attributes(for: line.source)
                attributes[.foregroundColor] = NSColor.tertiaryLabelColor
                piece.append(NSAttributedString(string: LogText.time(of: line) + "  ", attributes: attributes))
            }
            piece.append(NSAttributedString(string: line.text + "\n", attributes: attributes(for: line.source)))
            return piece
        }

        private static func attributes(for source: LogBuffer.Source) -> [NSAttributedString.Key: Any] {
            let color: NSColor = switch source {
            case .command: .secondaryLabelColor
            case .ssh: .labelColor
            case .event: .controlAccentColor
            }
            return [
                .font: NSFont.monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular),
                .foregroundColor: color,
            ]
        }
    }
}
