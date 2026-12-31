// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Browser
import SwiftUI

/// What is not the same in the folders the two panes show, and what it means to make one like the other.
///
/// It only looks: nothing here writes on either side.
struct ComparisonSheet: View {
    @Bindable var comparison: ShownComparison
    let context: WindowContext

    private static let firstSize = NSSize(width: 980, height: 600)

    @State private var editsExclusions = false

    private var model: ComparisonModel {
        comparison.model
    }

    private var isConnected: Bool {
        context.serverName != nil
    }

    private var isRunning: Bool {
        if case .running = model.state {
            return true
        }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            folders
            directionPicker
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            CopiesNotice(model: model)
            footer
        }
        .padding(20)
        .frame(minWidth: 720, idealWidth: Self.firstSize.width, maxWidth: .infinity, minHeight: 420, idealHeight: Self.firstSize.height, maxHeight: .infinity)
        .background(WindowReader { window in
            window.styleMask.insert(.resizable)
            // A sheet takes the smallest width its view allows, which cuts what each row says: it is made wider once it is laid out.
            DispatchQueue.main.async {
                window.setContentSize(Self.firstSize)
            }
        })
        .background(keys)
        .onAppear {
            comparison.start()
        }
    }

    // MARK: Folders and direction

    private var folders: some View {
        HStack(spacing: 14) {
            folder(String(localized: "This Mac"), "laptopcomputer", model.local.displayText)
            // It points to the side that would be written.
            Image(systemName: model.direction == .upload ? "arrow.right" : "arrow.left")
                .font(.title3)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            folder(comparison.server.map(Formatting.isolated) ?? String(localized: "Server"), "server.rack", model.remote.displayText)
        }
    }

    private func folder(_ title: String, _ symbol: String, _ path: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(Formatting.isolated(path))
                    .font(.system(.callout, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .help(Formatting.isolated(path))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var directionPicker: some View {
        Picker(String(localized: "Direction"), selection: Bindable(model).direction) {
            Text(String(localized: "Upload to the Server")).tag(SyncDirection.upload)
            Text(String(localized: "Download to This Mac")).tag(SyncDirection.download)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .help("⌘→  ⌘←")
    }

    // MARK: What there is

    @ViewBuilder
    private var content: some View {
        switch model.state {
        case .idle:
            // Before it starts there is nothing to say, for an instant.
            if comparison.runs > 0 {
                ComparisonMessage(symbol: "stop.circle", title: String(localized: "The comparison was cancelled."))
            }
        case .running(let progress):
            VStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(String(localized: "Comparing…"))
                Text(Texts.seen(files: progress.files, folders: progress.folders))
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Button(String(localized: "Cancel")) {
                    model.cancel()
                }
                .keyboardShortcut(".", modifiers: .command)
                .padding(.top, 4)
            }
        case .checking(let reading):
            VStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(String(localized: "Comparing contents…"))
                Text(Texts.reading(reading))
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Button(String(localized: "Cancel")) {
                    model.cancel()
                }
                .keyboardShortcut(".", modifiers: .command)
                .padding(.top, 4)
            }
        case .done(let result) where result.differences.isEmpty:
            ComparisonMessage(
                symbol: "checkmark.circle", title: String(localized: "No Differences"), detail: Texts.sameFiles(result.sameFiles)
            )
        case .done:
            VStack(alignment: .leading, spacing: 8) {
                filterPicker
                DifferenceTable(
                    model: model, key: .init(run: comparison.runs, direction: model.direction, filter: comparison.filter),
                    close: context.closeComparison
                )
            }
        case .failed(let failure):
            ComparisonMessage(
                symbol: "exclamationmark.triangle", title: Texts.comparisonFailure(failure).title, detail: Texts.comparisonFailure(failure).detail
            )
        }
    }

    private var filterPicker: some View {
        Picker(String(localized: "Show"), selection: $comparison.filter) {
            ForEach(ComparisonFilter.allCases, id: \.self) { filter in
                Text(Texts.filter(filter, count: model.count(filter))).tag(filter)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .help("⌘1 – ⌘5")
    }

    // The keys of the two pickers, which Tab does not reach unless macOS is told to: buttons nobody sees.
    private var keys: some View {
        Group {
            Button("") { model.direction = .upload }
                .keyboardShortcut(.rightArrow, modifiers: .command)
            Button("") { model.direction = .download }
                .keyboardShortcut(.leftArrow, modifiers: .command)
            ForEach(Array(ComparisonFilter.allCases.enumerated()), id: \.element) { index, filter in
                Button("") { comparison.filter = filter }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
            }
        }
        .opacity(0)
        .accessibilityHidden(true)
    }

    // MARK: Under the table

    private var footer: some View {
        HStack(spacing: 6) {
            if case .done(let result) = model.state {
                if !result.differences.isEmpty {
                    Text(Texts.sameFiles(result.sameFiles))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Text(verbatim: "·")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                excluded
                    .help(Texts.excluded(result.excluded))
            } else {
                excluded
            }
            Button(String(localized: "Change…")) {
                editsExclusions = true
            }
            .buttonStyle(.link)
            .accessibilityLabel(String(localized: "Change what is left out"))
            .popover(isPresented: $editsExclusions, arrowEdge: .top) {
                ExclusionEditor(text: model.exclusions.text, canCompare: isConnected) { list in
                    editsExclusions = false
                    context.compareAgain(leavingOut: list)
                }
            }
            Spacer(minLength: 12)
            Button(String(localized: "Compare Again")) {
                comparison.compare()
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(isRunning || !isConnected, help: isConnected ? "⌘R" : String(localized: "There is no connection to the server."))
            Button(String(localized: "Close"), action: context.closeComparison)
                .keyboardShortcut(.cancelAction)
        }
    }

    private var excluded: some View {
        Text(Texts.leftOut(model.exclusions))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
    }
}

/// What there is to say when there is no table.
private struct ComparisonMessage: View {
    let symbol: String
    let title: String
    var detail: String?

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.largeTitle)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(title)
                .font(.headline)
            if let detail {
                Text(detail)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 460)
    }
}

/// Says that the queue is copying, which may change what was compared; apart, so that only it follows the queue.
private struct CopiesNotice: View {
    let model: ComparisonModel

    var body: some View {
        if model.hasCopiesUnderway {
            Label {
                Text(String(localized: "Files are being copied: the result may no longer be up to date."))
            } icon: {
                Image(systemName: "exclamationmark.circle")
                    .foregroundStyle(.orange)
            }
            .font(.callout)
        }
    }
}

/// The names left out, to type over, and a button that compares again without them.
private struct ExclusionEditor: View {
    @State var text: String
    let canCompare: Bool
    let compare: (ExclusionList) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "Leave Out"))
                .font(.headline)
            TextField(String(localized: "Leave Out"), text: $text)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
            Text(String(localized: "Names separated by spaces. * stands for any text."))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(String(localized: "Compare Again")) {
                    compare(ExclusionList(typed: text))
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canCompare)
            }
        }
        .padding(16)
        .frame(width: 340)
    }
}
