// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Browser
import SwiftUI

/// What shows under the panes: a tab for the copies of the window and one for its log, and above either of them the
/// files of the server open for editing, while there are some.
struct BottomArea: View {
    let context: WindowContext

    /// The height of the bar with the tabs.
    static let barHeight: CGFloat = 30

    /// The least height the copies or the log keep: two whole copies, or one under the files open for editing.
    static func tabMinimum(showsOpenFiles: Bool) -> CGFloat {
        showsOpenFiles ? 60 : 96
    }

    /// The least height the area takes: its bar, the copies or the log and, while they show, one whole row of the open files.
    static func minimumHeight(showsOpenFiles: Bool) -> CGFloat {
        barHeight + 1 + tabMinimum(showsOpenFiles: showsOpenFiles) + (showsOpenFiles ? OpenFilesView.minimumHeight + 1 : 0)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Picker(String(localized: "Show"), selection: Binding(
                    get: { context.bottomPanel ?? .transfers },
                    set: { context.bottomPanel = $0 }
                )) {
                    Text(String(localized: "Transfers")).tag(BottomPanel.transfers)
                    Text(String(localized: "Log")).tag(BottomPanel.log)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                if context.bottomPanel == .transfers {
                    TransfersBar(context: context)
                } else {
                    Spacer(minLength: 0)
                    Button(String(localized: "Copy Log")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(LogText.copied(context.model.connection.log.lines), forType: .string)
                    }
                    .controlSize(.small)
                    .disabled(context.model.connection.log.lines.isEmpty)
                }
                Button {
                    context.bottomPanel = nil
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .help(String(localized: "Close"))
                .accessibilityLabel(String(localized: "Close"))
            }
            .font(.callout)
            .padding(.horizontal, 8)
            .frame(height: Self.barHeight)
            Divider()
            // The files of the server open for editing go above the copies or the log, whichever tab shows, behind the
            // divider of macOS: one split for both tabs, so that their height stays when the tab changes. They are
            // folded away while there are none, and the tab takes it all.
            StackedSplit(
                autosaveName: "SFTPClient.OpenFilesAndTransfers",
                topMinimum: OpenFilesView.minimumHeight,
                bottomMinimum: Self.tabMinimum(showsOpenFiles: !context.model.openFiles.rows.isEmpty),
                showsTop: !context.model.openFiles.rows.isEmpty,
                keepsBottom: false
            ) {
                OpenFilesView(context: context)
                    .focusedSceneValue(\.windowContext, context)
                    .focusedSceneValue(\.activePane, context.active)
            } bottom: {
                tab
                    .focusedSceneValue(\.windowContext, context)
                    .focusedSceneValue(\.activePane, context.active)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // The copies or the log, as the tab says.
    @ViewBuilder
    private var tab: some View {
        switch context.bottomPanel {
        case .log:
            LogView(log: context.model.connection.log)
        case .transfers, nil:
            TransfersView(context: context)
        }
    }
}

/// What the copies say and offer as a whole: a server that does not answer, copies that can go on, and taking out the finished ones.
private struct TransfersBar: View {
    let context: WindowContext

    var body: some View {
        let queue = context.model.transfers
        HStack(spacing: 10) {
            if let seconds = queue.silentFor {
                Label(String(localized: "The server has not answered for \(seconds) s"), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                Button(String(localized: "Disconnect")) {
                    context.disconnect()
                }
                .controlSize(.small)
            }
            Spacer(minLength: 0)
            if queue.canResumeInterrupted {
                Button(String(localized: "Resume Interrupted")) {
                    context.resumeInterrupted()
                }
                .controlSize(.small)
            }
            Button(String(localized: "Clear Finished")) {
                queue.clearFinished()
            }
            .controlSize(.small)
            .disabled(!queue.items.contains { TransferLook.isEnded($0.state) })
        }
    }
}

/// The items of the queue, one after another, in a table: what each copies, how far it has gone, and what can be done
/// with it.
///
/// With an item selected, Space pauses or resumes it and Delete takes it out; its menu has everything, moving it in the
/// queue included.
struct TransfersView: View {
    let context: WindowContext
    @State private var selection: TransferQueue.ID?

    private var queue: TransferQueue {
        context.model.transfers
    }

    var body: some View {
        if queue.items.isEmpty {
            Text(String(localized: "Nothing is being copied. Select files and press ⇧⌘C, or drag them to the other pane."))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            TransferTable(context: context, selection: $selection)
                .onDeleteCommand {
                    if let selection, TransferLook.canRemove(selection, in: queue) {
                        queue.remove(selection)
                    }
                }
                .onKeyPress(.space) {
                    guard let selection, let item = queue.items.first(where: { $0.id == selection }) else {
                        return .ignored
                    }
                    if queue.canResume(item.id) {
                        queue.resume(item.id)
                    } else if TransferLook.canPause(item) {
                        queue.pause(item.id)
                    }
                    return .handled
                }
        }
    }

    /// Moves an item of the queue as a table moves its rows: the table gives the place before the item is taken out, and
    /// the queue counts from where the item is.
    static func move(_ from: IndexSet, _ to: Int, in queue: TransferQueue) {
        guard from.count == 1, let index = from.first, queue.items.indices.contains(index) else {
            return
        }
        let offset = to > index ? to - index - 1 : to - index
        queue.move(queue.items[index].id, by: offset)
    }
}

/// What every look of the queue shows of an item, decided once: its symbol and its color, which actions apply.
@MainActor
enum TransferLook {
    /// The symbol of where an item stands, in the color of the system that tells it without reading, as the open files show theirs.
    static func symbol(_ item: TransferQueue.Item) -> (name: String, style: AnyShapeStyle) {
        let arrow = item.direction == .upload ? "arrow.up.circle" : "arrow.down.circle"
        switch item.state {
        case .waiting:
            return ("clock", AnyShapeStyle(.secondary))
        case .preparing, .copying, .deleting:
            return (arrow, AnyShapeStyle(.blue))
        case .deciding, .askingOversized:
            return ("exclamationmark.circle.fill", AnyShapeStyle(.orange))
        case .interrupted:
            return ("bolt.horizontal.circle", AnyShapeStyle(.orange))
        case .pausing, .paused:
            return ("pause.circle", AnyShapeStyle(.secondary))
        case .finished(let report) where report.failureCount > 0:
            return ("exclamationmark.triangle.fill", AnyShapeStyle(.orange))
        case .finished:
            return ("checkmark.circle.fill", AnyShapeStyle(.green))
        case .stopped:
            return ("stop.circle", AnyShapeStyle(.secondary))
        }
    }

    /// The style of the text of where an item stands: grey, unless it warns.
    static func textStyle(_ item: TransferQueue.Item) -> AnyShapeStyle {
        switch item.state {
        case .deciding, .askingOversized, .interrupted:
            AnyShapeStyle(.orange)
        case .finished(let report) where report.failureCount > 0:
            AnyShapeStyle(.orange)
        default:
            AnyShapeStyle(.secondary)
        }
    }

    /// Tells whether an item shows a bar: while it runs, or while it waits to go on with its total known.
    ///
    /// Only an item that works has a bar that moves: preparing or copying, before its total is known. Paused, pausing,
    /// interrupted or waiting for a decision, it shows how far it went with its total known, and no bar without it.
    static func showsBar(_ item: TransferQueue.Item) -> Bool {
        switch item.state {
        case .preparing, .copying, .deleting:
            true
        case .deciding, .askingOversized, .pausing, .paused, .interrupted:
            fraction(item) != nil
        case .waiting, .finished, .stopped:
            false
        }
    }

    /// How much of an item is done, from 0 to 1, if it is known: what is deleted, once it deletes.
    static func fraction(_ item: TransferQueue.Item) -> Double? {
        isDeleting(item) ? Double(item.progress.deletionsDone) / Double(item.progress.deletions) : item.progress.fraction
    }

    /// Tells whether an item deletes, or was cut while it did.
    static func isDeleting(_ item: TransferQueue.Item) -> Bool {
        item.progress.deletions > 0 && !isEnded(item.state) && (item.state == .deleting || item.progress.deletionsDone > 0)
    }

    /// Tells whether an item has numbers to show: once it found files, or once it ended.
    static func showsAmount(_ item: TransferQueue.Item) -> Bool {
        isEnded(item.state) || (item.state != .waiting && (item.progress.filesKnown > 0 || isDeleting(item)))
    }

    /// Tells whether an item ended, finished or stopped.
    static func isEnded(_ state: TransferQueue.State) -> Bool {
        switch state {
        case .finished, .stopped:
            true
        default:
            false
        }
    }

    static func canPause(_ item: TransferQueue.Item) -> Bool {
        switch item.state {
        case .waiting, .preparing, .copying, .deleting, .deciding, .askingOversized:
            true
        default:
            false
        }
    }

    static func canStop(_ item: TransferQueue.Item) -> Bool {
        !isEnded(item.state)
    }

    /// Tells whether an item can move in the queue: it waits its turn, or was paused or interrupted before it.
    static func canMove(_ item: TransferQueue.Item, in queue: TransferQueue) -> Bool {
        queue.current?.id != item.id && !isEnded(item.state)
    }

    /// Tells whether an item can be taken out of the list: any but the one that runs.
    static func canRemove(_ id: TransferQueue.ID, in queue: TransferQueue) -> Bool {
        queue.current?.id != id
    }

    /// The failures of an item that ended with some, or nothing.
    static func failureCount(_ item: TransferQueue.Item) -> Int {
        switch item.state {
        case .finished(let report), .stopped(let report):
            report.failureCount
        default:
            0
        }
    }
}

/// Where an item stands: its symbol and its text, with the speed and the time left while it copies.
struct TransferStatus: View {
    let item: TransferQueue.Item
    let context: WindowContext

    var body: some View {
        let symbol = TransferLook.symbol(item)
        let text = Texts.transferStatus(item, silent: context.model.transfers.silentFor != nil)
        HStack(spacing: 6) {
            Image(systemName: symbol.name)
                .foregroundStyle(symbol.style)
                .frame(width: 16)
                .help(text)
                .accessibilityLabel(text)
            Text(text)
                .foregroundStyle(TransferLook.textStyle(item))
                .monospacedDigit()
                .lineLimit(1)
                .truncationMode(.tail)
                .help(text)
        }
    }
}

/// A bar that fills as a copy goes, or that only says it goes on while its totals are not known.
///
/// Two views and not one: a `ProgressView` made without a value stays without one on macOS, whatever value it gets later.
struct ProgressBar: View {
    let fraction: Double?

    var body: some View {
        if let fraction {
            ProgressView(value: fraction)
                .progressViewStyle(.linear)
        } else {
            ProgressView()
                .progressViewStyle(.linear)
        }
    }
}

/// What can be done with an item: as buttons in its row, or as entries of its menu, which has everything.
struct TransferActions: View {
    let item: TransferQueue.Item
    let context: WindowContext
    let inMenu: Bool

    var body: some View {
        let queue = context.model.transfers
        if TransferLook.canPause(item) {
            action(String(localized: "Pause"), "pause.circle") { queue.pause(item.id) }
        }
        if queue.canResume(item.id) {
            action(String(localized: "Resume"), "play.circle") { queue.resume(item.id) }
        }
        if TransferLook.canStop(item) {
            action(String(localized: "Stop"), "stop.circle") { queue.stop(item.id) }
        }
        if TransferLook.failureCount(item) > 0 {
            action(String(localized: "Show Failures"), "exclamationmark.triangle") { context.showFailures(of: item.id) }
        }
        if inMenu, TransferLook.canMove(item, in: queue) {
            Divider()
            Button(String(localized: "Move Up")) { queue.move(item.id, by: -1) }
                .disabled(queue.items.first?.id == item.id)
            Button(String(localized: "Move Down")) { queue.move(item.id, by: 1) }
                .disabled(queue.items.last?.id == item.id)
        }
        if TransferLook.canRemove(item.id, in: queue) {
            if inMenu {
                Divider()
            }
            action(String(localized: "Remove from List"), "xmark.circle") { queue.remove(item.id) }
        }
    }

    @ViewBuilder
    private func action(_ title: String, _ symbol: String, perform: @escaping () -> Void) -> some View {
        if inMenu {
            Button(title, action: perform)
        } else {
            Button(action: perform) {
                Image(systemName: symbol)
                    .iconHitArea()
            }
            .help(title)
            .accessibilityLabel(title)
        }
    }
}
