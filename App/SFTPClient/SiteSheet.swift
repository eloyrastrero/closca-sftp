// Copyright (C) 2026 Eloy Rastrero
// SPDX-License-Identifier: GPL-3.0-only

import Browser
import SwiftUI
import UniformTypeIdentifiers

/// The fields of a site: a new one, one saved, a copy of one, or a row of the list saved as one.
///
/// The fields go in groups, as in System Settings, all in the font of the system. What is wrong with a field is said
/// under it, as `SiteDraft` finds it, once the field has something or was changed; Save stays off while anything is
/// wrong. The key and the jump server are under Advanced, folded unless the site has one of them.
struct SiteSheet: View {
    /// What a file panel of the sheet is choosing.
    private enum Choice {
        case localFolder, key
    }

    let request: SiteSheetRequest
    let context: WindowContext

    // What the person typed is of the window, and not of this view: the sheet goes away while a question of ssh shows.
    @Bindable private var form: SiteForm
    @State private var choosing: Choice?
    @State private var isSaving = false
    @FocusState private var focused: SiteDraft.Field?

    private let home = SFTPClientApp.accountHome()

    init(request: SiteSheetRequest, context: WindowContext) {
        self.request = request
        self.context = context
        form = request.form
    }

    private var draft: SiteDraft {
        form.draft
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.headline)
                .padding([.horizontal, .top], 20)
            // The look of System Settings: the fields in groups, each name on the left and what it holds on the right.
            ScrollViewReader { scroll in
                fields
                    .onChange(of: form.showsAdvanced) { _, shows in
                        // In a window with no room for them, they would open out of sight. There is nothing to go to until they have opened.
                        guard shows else {
                            return
                        }
                        Task {
                            try? await Task.sleep(for: .milliseconds(300))
                            withAnimation {
                                scroll.scrollTo(SiteDraft.Field.jump, anchor: .bottom)
                            }
                        }
                    }
            }
            HStack {
                if isSaving {
                    ProgressView()
                        .controlSize(.small)
                }
                Spacer()
                Button(String(localized: "Cancel")) {
                    close()
                }
                .keyboardShortcut(.cancelAction)
                // A new one is usually made to go to it now.
                if case .new = request.purpose, context.hasHelper {
                    Button(String(localized: "Save")) {
                        save()
                    }
                    .disabled(!canSave)
                    Button(String(localized: "Save and Connect")) {
                        save(thenConnects: true)
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
                } else {
                    Button(String(localized: "Save")) {
                        save()
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
                }
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 520)
        .onAppear {
            focused = .name
        }
        .onChange(of: draft) { old, new in
            for field in Self.changedFields(from: old, to: new) {
                form.touched.insert(field)
            }
        }
        .fileImporter(
            isPresented: Binding(get: { choosing != nil }, set: { if !$0 { choosing = nil } }),
            allowedContentTypes: choosing == .key ? [.item] : [.folder]
        ) { result in
            guard case .success(let url) = result else {
                return
            }
            switch choosing {
            case .key:
                form.draft.identityFile = url.path(percentEncoded: false)
            case .localFolder, nil:
                form.draft.localFolder = url.path(percentEncoded: false)
            }
        }
        // Keys live in a folder that is hidden.
        .fileDialogBrowserOptions(choosing == .key ? [.includeHiddenFiles] : [])
        .fileDialogDefaultDirectory(choosing == .key ? URL(filePath: home).appending(path: ".ssh", directoryHint: .isDirectory) : nil)
    }

    private var fields: some View {
        Form {
            Section {
                row(String(localized: "Name"), .name) {
                    TextField(String(localized: "Name"), text: $form.draft.name, prompt: Text(namePrompt))
                }
                row(String(localized: "Server"), .host) {
                    TextField(String(localized: "Server"), text: $form.draft.host, prompt: Text(String(localized: "Host name or address")))
                }
                row(String(localized: "Port"), .port) {
                    TextField(String(localized: "Port"), text: $form.draft.port, prompt: Text(String(localized: "~/.ssh/config or 22")))
                }
                row(String(localized: "User"), .user) {
                    TextField(String(localized: "User"), text: $form.draft.user, prompt: Text(String(localized: "~/.ssh/config or \(NSUserName())")))
                }
            }
            Section {
                row(String(localized: "Folder on the server"), .remoteFolder) {
                    TextField(
                        String(localized: "Folder on the server"), text: $form.draft.remoteFolder,
                        prompt: Text(String(localized: "The one the server starts in"))
                    )
                }
                row(String(localized: "Folder on this Mac"), .localFolder) {
                    HStack(spacing: 6) {
                        TextField(
                            String(localized: "Folder on this Mac"), text: $form.draft.localFolder,
                            prompt: Text(String(localized: "The one the pane shows now"))
                        )
                        Button(String(localized: "Choose…")) {
                            choosing = .localFolder
                        }
                    }
                }
            }
            Section {
                LabeledContent(String(localized: "Color")) {
                    ColorChoice(color: $form.draft.color)
                }
            }
            Section {
                DisclosureGroup(isExpanded: $form.showsAdvanced) {
                    // Apart as the rows of the other sections are, which inside a group they are not.
                    Divider()
                        .padding(.top, 8)
                    row(String(localized: "Private Key"), .identityFile) {
                        HStack(spacing: 6) {
                            TextField(String(localized: "Private Key"), text: $form.draft.identityFile, prompt: Text(String(localized: "The keys ssh offers")))
                            Button(String(localized: "Choose…")) {
                                choosing = .key
                            }
                        }
                    }
                    Divider()
                    row(String(localized: "Jump server"), .jump) {
                        TextField(String(localized: "Jump server"), text: $form.draft.jump, prompt: Text(String(localized: "bastion1, bastion2")))
                    }
                    .id(SiteDraft.Field.jump)
                } label: {
                    // The title opens and folds the section too, not only its arrow.
                    Button {
                        withAnimation {
                            form.showsAdvanced.toggle()
                        }
                    } label: {
                        Text(String(localized: "Advanced"))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .formStyle(.grouped)
    }

    // What the site is called when it is left without a name.
    private var namePrompt: String {
        let host = draft.host.trimmingCharacters(in: .whitespacesAndNewlines)
        return host.isEmpty ? String(localized: "The one of the server") : host
    }

    private var title: String {
        switch request.purpose {
        case .new, .duplicate, .saveAs:
            String(localized: "New Server")
        case .edit:
            String(localized: "Edit Server")
        }
    }

    private var problems: [SiteDraft.Field: SiteDraft.FieldProblem] {
        draft.problems(home: home)
    }

    // A field says its problem once it has something in it or the person changed it.
    private func shownProblem(_ field: SiteDraft.Field) -> String? {
        guard let problem = problems[field], form.touched.contains(field) || !text(of: field).isEmpty else {
            return nil
        }
        return Texts.fieldProblem(problem)
    }

    private func text(of field: SiteDraft.Field) -> String {
        switch field {
        case .name: draft.name
        case .host: draft.host
        case .port: draft.port
        case .user: draft.user
        case .identityFile: draft.identityFile
        case .jump: draft.jump
        case .remoteFolder: draft.remoteFolder
        case .localFolder: draft.localFolder
        }
    }

    private static func changedFields(from old: SiteDraft, to new: SiteDraft) -> [SiteDraft.Field] {
        let fields: [(SiteDraft.Field, KeyPath<SiteDraft, String>)] = [
            (.name, \.name), (.host, \.host), (.port, \.port), (.user, \.user), (.identityFile, \.identityFile),
            (.jump, \.jump), (.remoteFolder, \.remoteFolder), (.localFolder, \.localFolder),
        ]
        return fields.filter { old[keyPath: $0.1] != new[keyPath: $0.1] }.map(\.0)
    }

    // A field with its name on the left and, under the field, what is wrong with it, small and in red.
    private func row(_ label: String, _ field: SiteDraft.Field, @ViewBuilder content: () -> some View) -> some View {
        LabeledContent {
            VStack(alignment: .trailing, spacing: 3) {
                content()
                    .labelsHidden()
                    .focused($focused, equals: field)
                if let problem = shownProblem(field) {
                    Text(problem)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } label: {
            Text(label)
        }
    }

    // MARK: Saving

    /// Returns what saves the site the fields make and gives its id, or `nil` if it was not written; `nil` while a field has a problem.
    ///
    /// A saved site keeps its id when edited; one edited or copied keeps the server on the way the sheet
    /// does not show, and its last account while it connects to the same place.
    private func saving(in catalog: ServerCatalog) -> (@MainActor () async -> UUID?)? {
        switch request.purpose {
        case .new:
            guard let site = draft.site(id: nil, keeping: nil, home: home) else {
                return nil
            }
            return { await catalog.save(site) ? site.id : nil }
        case .saveAs(let entry):
            guard let site = draft.site(id: nil, keeping: nil, home: home) else {
                return nil
            }
            return { await catalog.save(site, from: entry) ? site.id : nil }
        case .edit(let entry):
            guard case .site(let old) = entry.kind, let site = draft.site(id: old.id, keeping: old, home: home) else {
                return nil
            }
            return { await catalog.save(site) ? site.id : nil }
        case .duplicate(let entry):
            guard case .site(let old) = entry.kind, let site = draft.site(id: nil, keeping: old, home: home) else {
                return nil
            }
            return { await catalog.save(site) ? site.id : nil }
        }
    }

    private var canSave: Bool {
        !isSaving && context.model.catalog.canAddSites && saving(in: context.model.catalog) != nil
    }

    private func save(thenConnects connects: Bool = false) {
        let catalog = context.model.catalog
        guard canSave, let write = saving(in: catalog) else {
            return
        }
        isSaving = true
        Task {
            // What could not be written is said above the list, which the sheet goes back to.
            let saved = await write()
            isSaving = false
            // Cancelled meanwhile, it is saved all the same, but it goes nowhere.
            guard context.shownSiteSheet?.id == request.id else {
                return
            }
            close()
            if connects, let entry = saved.flatMap(catalog.entry(ofSite:)) {
                context.closeFloatingServers()
                context.connect(entry)
            }
        }
    }

    private func close() {
        context.shownSiteSheet = nil
    }
}

/// The colours a site can take, and none, as a row of buttons.
private struct ColorChoice: View {
    @Binding var color: SiteDraft.Color?

    var body: some View {
        HStack(spacing: 6) {
            swatch(nil)
            ForEach(SiteDraft.Color.allCases, id: \.self) { choice in
                swatch(choice)
            }
        }
    }

    private func swatch(_ choice: SiteDraft.Color?) -> some View {
        let name = choice.map(SiteColorDot.name) ?? String(localized: "No Color")
        let isChosen = color == choice
        return Button {
            color = choice
        } label: {
            Group {
                if let choice {
                    Circle()
                        .fill(SiteColorDot.paint(choice))
                } else {
                    Image(systemName: "circle.slash")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 16, height: 16)
            .padding(3)
            .overlay(Circle().strokeBorder(isChosen ? Color.accentColor : .clear, lineWidth: 2))
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(name)
        .accessibilityLabel(name)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }
}
