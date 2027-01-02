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

    private static let firstSize = NSSize(width: 1120, height: 600)
    /// The narrowest that shows every column whole.
    private static let leastWidth: CGFloat = 1_020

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

    // What was just copied and deleted, which takes the place of the table until the person asks for what is left.
    private var ending: ComparisonModel.Accomplishment? {
        guard case .done = model.state, model.carrying == nil, !comparison.showsRest, case .synchronized? = model.accomplished else {
            return nil
        }
        return model.accomplished
    }

    // Nothing is left to do: the button of Return closes the sheet.
    private var isFinished: Bool {
        guard case .done(let result) = model.state, model.carrying == nil else {
            return false
        }
        return ending != nil || result.differences.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            accomplished
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if model.carrying == nil {
                CopiesNotice(model: model)
            }
            footer
        }
        .padding(20)
        .frame(minWidth: Self.leastWidth, idealWidth: Self.firstSize.width, maxWidth: .infinity, minHeight: 420, idealHeight: Self.firstSize.height, maxHeight: .infinity)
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

    // The two folders with the direction between them: it points to the side that would be written.
    private var header: some View {
        HStack(spacing: 16) {
            folder(String(localized: "This Mac"), "laptopcomputer", model.local.displayText)
                .frame(maxWidth: .infinity, alignment: .leading)
            if ending == nil {
                directionPicker
            } else {
                // Nothing more is chosen: it only says which way things went.
                Image(systemName: model.direction == .upload ? "arrow.right" : "arrow.left")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            folder(comparison.server.map(Formatting.isolated) ?? String(localized: "Server"), "server.rack", model.remote.displayText)
                .frame(maxWidth: .infinity, alignment: .trailing)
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
        .accessibilityElement(children: .combine)
    }

    private var directionPicker: some View {
        Picker(String(localized: "Direction"), selection: Bindable(model).direction) {
            Text(verbatim: "← " + Texts.verb(.download)).tag(SyncDirection.download)
            Text(verbatim: Texts.verb(.upload) + " →").tag(SyncDirection.upload)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .help(Text(verbatim: "⌘←  ⌘→"))
        .disabled(model.carrying != nil)
    }

    // MARK: What there is

    // What was just carried out, over what is left.
    @ViewBuilder
    private var accomplished: some View {
        if case .done = model.state, ending == nil, let accomplishment = model.accomplished {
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
                VStack(spacing: 12) {
                    ComparisonMessage(symbol: "stop.circle", title: String(localized: "The comparison was cancelled."))
                    compareAgain
                }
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
        case .done(let result):
            if let ending {
                EndingView(
                    accomplishment: ending, left: result.differences.isEmpty ? 0 : model.count(.all), sameText: result.sameText.count,
                    newer: result.differences.count { $0.isNewerAtDestination(model.direction) }, direction: model.direction
                ) {
                    comparison.showsRest = true
                }
            } else if result.differences.isEmpty {
                VStack(spacing: 12) {
                    ComparisonMessage(
                        symbol: "checkmark.circle", title: result.sameText.isEmpty ? String(localized: "No Differences") : String(localized: "Only Line Endings Differ"),
                        detail: Texts.allTheSame(result), tint: .green
                    )
                    if result.sameFiles > 0 {
                        CompareContentsButton(model: model, isConnected: isConnected)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    scopeBar
                    DifferenceTable(
                        model: model, key: .init(result: model.resultID, direction: model.direction, filter: scope.filter(model.direction)),
                        revision: model.revision, close: context.closeComparison, leaveOut: canCompare ? { context.compareAgain(leavingOut: $0) } : nil
                    )
                }
            }
        case .failed(let failure):
            VStack(spacing: 12) {
                ComparisonMessage(
                    symbol: "exclamationmark.triangle", title: Texts.comparisonFailure(failure).title, detail: Texts.comparisonFailure(failure).detail
                )
                compareAgain
            }
        }
    }

    // The kinds of differences there are, and all of them: one that has none only takes room.
    private var scopes: [ComparisonScope] {
        ComparisonScope.allCases.filter { $0 == .all || model.count($0.filter(model.direction)) > 0 }
    }

    // What the person chose to see, while there is any.
    private var scope: ComparisonScope {
        scopes.contains(comparison.scope) ? comparison.scope : .all
    }

    // What to see, as in the bar of a search of the Finder: lighter than the direction, which decides what is written.
    private var scopeBar: some View {
        HStack(spacing: 2) {
            // With one kind, all of it is that kind.
            if scopes.count > 2 {
                ForEach(scopes, id: \.self) { each in
                    Toggle(isOn: Binding(get: { scope == each }, set: { _ in comparison.scope = each })) {
                        Text(Texts.scope(each, count: model.count(each.filter(model.direction))))
                            .monospacedDigit()
                    }
                    .help(Text(verbatim: "⌘\((ComparisonScope.allCases.firstIndex(of: each) ?? 0) + 1)"))
                }
                .toggleStyle(.button)
                .buttonStyle(.accessoryBar)
            }
            Spacer(minLength: 0)
            Group {
                // Those with the same size and date are not read unless asked for: with any, the button offers it too.
                if case .done(let result) = model.state, result.sameFiles > 0 {
                    Menu {
                        Button(String(localized: "Compare Again")) {
                            comparison.compare()
                        }
                        Button(String(localized: "Compare Again, Reading Every File")) {
                            model.checkContents(includingSame: true)
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    } primaryAction: {
                        comparison.compare()
                    }
                    .menuStyle(.button)
                    .fixedSize()
                } else {
                    Button {
                        comparison.compare()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                }
            }
            .buttonStyle(.accessoryBar)
            .accessibilityLabel(String(localized: "Compare Again"))
            .disabled(!canCompare, help: isConnected ? String(localized: "Compare Again") + " (⌘R)" : String(localized: "There is no connection to the server."))
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "Show"))
    }

    private var compareAgain: some View {
        Button(String(localized: "Compare Again")) {
            comparison.compare()
        }
        .disabled(!canCompare, help: isConnected ? "⌘R" : String(localized: "There is no connection to the server."))
    }

    // The keys of what Tab does not reach unless macOS is told to, or is not always there: buttons nobody sees.
    private var keys: some View {
        Group {
            Button("") { model.direction = .upload }
                .keyboardShortcut(.rightArrow, modifiers: .command)
                .disabled(model.carrying != nil || ending != nil)
            Button("") { model.direction = .download }
                .keyboardShortcut(.leftArrow, modifiers: .command)
                .disabled(model.carrying != nil || ending != nil)
            ForEach(Array(ComparisonScope.allCases.enumerated()), id: \.element) { index, each in
                Button("") { comparison.scope = each }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
                    .disabled(!scopes.contains(each))
            }
            Button("") { comparison.compare() }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(!canCompare)
            // With nothing left to do Return closes, and Escape as ever.
            Button("") { context.closeComparison() }
                .keyboardShortcut(.cancelAction)
                .disabled(!isFinished)
        }
        .opacity(0)
        .accessibilityHidden(true)
    }

    // MARK: Under the table

    private var footer: some View {
        VStack(alignment: .leading, spacing: 12) {
            if case .done(let result) = model.state, model.carrying == nil, ending == nil {
                if model.hasMoved, !result.differences.isEmpty {
                    ComparisonNotice(text: String(localized: "The folder is no longer the one compared before: check what is marked."))
                }
                if model.isBehindLink, !result.differences.isEmpty {
                    ComparisonNotice(text: Texts.behindLink)
                }
                if result.datesSayNothing, result.differences.contains(where: { $0.newerSide != nil }) {
                    ComparisonNotice(text: String(localized: "The date does not say which one is the latest: most of them were the same. Check the different ones before you mark them."))
                }
                ContentsLine(model: model, isConnected: isConnected)
            }
            HStack(spacing: 8) {
                if ending == nil {
                    summary
                }
                Spacer(minLength: 16)
                if isFinished {
                    Button(String(localized: "Close")) {
                        guard !RepeatedPress.isOne else {
                            return
                        }
                        context.closeComparison()
                    }
                    .keyboardShortcut(.defaultAction)
                } else {
                    amount
                    Button(String(localized: "Close")) {
                        guard !RepeatedPress.isOne else {
                            return
                        }
                        context.closeComparison()
                    }
                    .keyboardShortcut(.cancelAction)
                    .help(model.isCarryingOut ? String(localized: "It goes on in Transfers.") : "")
                    // Never the button of Return: only a click, or its own keys. With nothing marked it calls for nothing.
                    Group {
                        if model.marks?.totals.isEmpty == false {
                            carryOutButton
                                .buttonStyle(.borderedProminent)
                        } else {
                            carryOutButton
                        }
                    }
                    .disabled(
                        !canCarryOut,
                        help: !isConnected ? String(localized: "There is no connection to the server.") : model.isBehindLink ? Texts.behindLink
                            : model.marks?.totals.isEmpty == true ? String(localized: "Nothing is marked.") : "⌘↩"
                    )
                }
            }
        }
    }

    private var carryOutButton: some View {
        Button(actions) {
            guard !RepeatedPress.isOne else {
                return
            }
            carryOut()
        }
        .keyboardShortcut(.return, modifiers: .command)
    }

    // How much would be copied, which the buttons count in files.
    @ViewBuilder
    private var amount: some View {
        if case .done = model.state, let totals = model.marks?.totals, model.carrying == nil {
            let bytes = totals.new.bytes.addingReportingOverflow(totals.replaced.bytes)
            if bytes.partialValue > 0 || bytes.overflow {
                Text(Texts.toCopy(bytes.overflow ? .max : bytes.partialValue))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.trailing, 4)
            }
        }
    }

    private var canCompare: Bool {
        !isRunning && isConnected && !model.isCarryingOut
    }

    // What the button does, from what is marked; while the contents are read, that may still change.
    private var actions: String {
        guard case .done = model.state else {
            return Texts.synchronize([], model.direction)
        }
        return Texts.synchronize(model.marks?.totals.actions ?? [], model.direction)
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
            context.keepDirection()
            comparison.synchronize(marks)
            return
        }
        comparison.question.ask(question, doing: actions, replaces: !marks.totals.replaced.isEmpty, server: comparison.server) { [comparison, context] in
            context.keepDirection()
            comparison.synchronize(marks)
        }
    }

    private var summary: some View {
        HStack(spacing: 6) {
            if case .done(let result) = model.state, model.carrying == nil {
                if !result.differences.isEmpty {
                    // In a narrow window what is left out is cut first, and then the line endings are told by the help only.
                    ViewThatFits(in: .horizontal) {
                        counts(Texts.unchanged(result))
                        counts(Texts.unchangedFiles(result))
                    }
                    .layoutPriority(1)
                    .help(Texts.unchangedDetail(result))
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

    private func counts(_ text: String) -> some View {
        Text(text)
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .fixedSize()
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
    var tint: Color?

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.largeTitle)
                .foregroundStyle(tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(.secondary))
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

/// What was copied and deleted, once all of it is: the end of the work, with what is left a click away.
private struct EndingView: View {
    let accomplishment: ComparisonModel.Accomplishment
    /// How many differences there still are.
    let left: Int
    /// How many files only differ in their line endings, which are not among them.
    let sameText: Int
    /// How many of them are newer on the side that was written.
    let newer: Int
    let direction: SyncDirection
    let showRest: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    @State private var hasCome = false

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 52))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.green)
                .symbolEffect(.bounce, value: hasCome)
                .accessibilityHidden(true)
            VStack(spacing: 6) {
                Text(Texts.ending(accomplishment))
                    .font(.title2.weight(.semibold))
                    .monospacedDigit()
                Group {
                    Text(Texts.left(left, sameText: sameText))
                    if newer > 0 {
                        Text(Texts.leftNewer(newer, direction))
                    }
                }
                .monospacedDigit()
                .foregroundStyle(.secondary)
            }
            if left > 0 {
                Button(String(localized: "Show What Is Left"), action: showRest)
                    .padding(.top, 2)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 520)
        .onAppear {
            hasCome = !reducesMotion
            AccessibilityNotification.Announcement(Texts.accomplished(accomplishment)).post()
        }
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
