// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Browser
import SwiftUI

/// What is not the same in the folders the two panes show, and what it means to make one like the other.
///
/// It writes nothing by itself: a button that says what it does hands what is marked to the queue of copies.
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
            accomplished
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if model.carrying == nil {
                CopiesNotice(model: model)
            }
            footer
        }
        .padding(20)
        .frame(minWidth: 720, idealWidth: Self.firstSize.width, maxWidth: .infinity, minHeight: 420, idealHeight: Self.firstSize.height, maxHeight: .infinity)
        .background(WindowReader { window in
            window.styleMask.insert(.resizable)
            comparison.question.window = window
            // A sheet takes the smallest width its view allows, which cuts what each row says: it is made wider once it is laid out.
            DispatchQueue.main.async {
                window.setContentSize(Self.firstSize)
            }
        })
        .background(keys)
        .onAppear {
            comparison.start()
        }
        // Something else takes the place of the sheet, or it closes: a question over it would keep it there.
        .onChange(of: context.shownSheet?.id) { _, id in
            if id != WindowSheet.comparison(comparison).id {
                comparison.question.cancel()
            }
        }
        .onDisappear {
            comparison.question.cancel()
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
        .help(Text(verbatim: "⌘→  ⌘←"))
        .disabled(model.carrying != nil)
    }

    // MARK: What there is

    // What was just carried out, over what is left.
    @ViewBuilder
    private var accomplished: some View {
        if case .done = model.state, let accomplishment = model.accomplished {
            Label {
                Text(Texts.accomplished(accomplishment))
                    .monospacedDigit()
            } icon: {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if model.carrying != nil {
            CarryingView(model: model, context: context)
        } else {
            found
        }
    }

    @ViewBuilder
    private var found: some View {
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
            VStack(spacing: 12) {
                ComparisonMessage(
                    symbol: "checkmark.circle", title: String(localized: "No Differences"),
                    detail: result.sameFiles > 0 ? Texts.sameFiles(result.sameFiles) : nil
                )
                if result.sameFiles > 0 {
                    CompareContentsButton(model: model, isConnected: isConnected)
                }
            }
        case .done:
            VStack(alignment: .leading, spacing: 8) {
                filterPicker
                DifferenceTable(
                    model: model, key: .init(result: model.resultID, direction: model.direction, filter: comparison.filter), revision: model.revision,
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
        .help(Text(verbatim: "⌘1 – ⌘5"))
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
        VStack(alignment: .leading, spacing: 10) {
            if case .done(let result) = model.state, model.carrying == nil {
                if model.hasMoved, !result.differences.isEmpty {
                    ComparisonNotice(text: String(localized: "The folder is no longer the one compared before: check what is marked."))
                }
                if model.isBehindLink, !result.differences.isEmpty || !result.identical.isEmpty {
                    ComparisonNotice(text: Texts.behindLink)
                }
                ContentsLine(model: model, isConnected: isConnected)
            }
            summary
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button(String(localized: "Compare Again")) {
                    comparison.compare()
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(!canCompare, help: isConnected ? "⌘R" : String(localized: "There is no connection to the server."))
                Button(String(localized: "Close")) {
                    guard !RepeatedPress.isOne else {
                        return
                    }
                    context.closeComparison()
                }
                .keyboardShortcut(.cancelAction)
                .help(model.isCarryingOut ? String(localized: "It goes on in Transfers.") : "")
                // Never the button of Return: only a click, or its own keys.
                Button(actions) {
                    guard !RepeatedPress.isOne else {
                        return
                    }
                    carryOut()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(
                    !canCarryOut,
                    help: !isConnected ? String(localized: "There is no connection to the server.") : model.isBehindLink ? Texts.behindLink : "⌘↩"
                )
            }
        }
    }

    private var canCompare: Bool {
        !isRunning && isConnected && !model.isCarryingOut
    }

    // What the button does, from what is marked.
    private var actions: String {
        Texts.synchronize(model.marks?.totals.actions ?? [], model.direction)
    }

    private var canCarryOut: Bool {
        guard case .done = model.state, isConnected, model.carrying == nil, !model.isBehindLink, let marks = model.marks else {
            return false
        }
        return !marks.totals.isEmpty
    }

    // Carries out what is marked, asking before when something would be lost: it goes on only with what was marked then.
    private func carryOut() {
        guard canCarryOut, let marks = model.marks else {
            return
        }
        guard let question = SyncQuestion(marks) else {
            model.synchronize(marks)
            return
        }
        comparison.question.ask(question, doing: actions, server: comparison.server) { [model] in
            model.synchronize(marks)
        }
    }

    private var summary: some View {
        HStack(spacing: 6) {
            if case .done(let result) = model.state, model.carrying == nil {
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
            .disabled(model.isCarryingOut)
            .accessibilityLabel(String(localized: "Change what is left out"))
            .popover(isPresented: $editsExclusions, arrowEdge: .top) {
                ExclusionEditor(text: model.exclusions.text, canCompare: isConnected) { list in
                    editsExclusions = false
                    context.compareAgain(leavingOut: list)
                }
            }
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
struct ComparisonMessage: View {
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
            ComparisonNotice(text: String(localized: "Files are being copied: the result may no longer be up to date."))
        }
    }
}

/// Something to know of a result before doing anything with it.
private struct ComparisonNotice: View {
    let text: String

    var body: some View {
        Label {
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.circle")
                .foregroundStyle(.orange)
        }
        .font(.callout)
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
            Text(problem.map(Texts.exclusionProblem) ?? String(localized: "Names separated by spaces. * stands for any text."))
                .font(.callout)
                .foregroundStyle(problem == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(String(localized: "Compare Again")) {
                    compare(ExclusionList(typed: text))
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canCompare || problem != nil)
            }
        }
        .padding(16)
        .frame(width: 340)
    }

    private var problem: ExclusionList.Problem? {
        ExclusionList.problem(typed: text)
    }
}
