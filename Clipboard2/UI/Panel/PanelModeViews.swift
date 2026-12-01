import SwiftUI

/// ⌘K menu: paste variants, transforms, Claude actions and item actions for the selection.
struct ActionMenuView: View {
    @Bindable var model: PanelViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var filterFocused: Bool

    var body: some View {
        let actions = model.filteredActions

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "command")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Filter actions", text: $model.actionQuery, prompt: Text("Filter actions or ask \(model.aiName)"))
                    .textFieldStyle(.plain)
                    .focused($filterFocused)
                    .accessibilityLabel("Filter actions")
                ModelPickerMenu()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider()

            if actions.isEmpty {
                ContentUnavailableView("No Matching Actions", systemImage: "magnifyingglass")
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(Array(actions.enumerated()), id: \.element.id) { index, action in
                                if index == 0 || actions[index - 1].section(aiName: model.aiName) != action.section(aiName: model.aiName) {
                                    Text(action.section(aiName: model.aiName))
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 8)
                                        .padding(.top, index == 0 ? 2 : 10)
                                        .padding(.bottom, 2)
                                        .accessibilityAddTraits(.isHeader)
                                }
                                ActionRow(action: action, title: model.title(for: action),
                                          isSelected: index == model.actionSelection)
                                    .id(action.id)
                                    .onTapGesture { model.perform(action) }
                            }
                        }
                        .padding(8)
                    }
                    .onChange(of: model.actionSelection) { _, index in
                        guard actions.indices.contains(index) else { return }
                        if reduceMotion { proxy.scrollTo(actions[index].id) } else {
                            withAnimation(.snappy(duration: 0.12)) { proxy.scrollTo(actions[index].id) }
                        }
                    }
                }
            }
        }
        .onAppear { filterFocused = true }
    }
}

private struct ActionRow: View {
    let action: PanelAction
    let title: String
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: action.symbol)
                .frame(width: 20)
                .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                .accessibilityHidden(true)
            Text(title)
                .foregroundStyle(isSelected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            Spacer()
            if let shortcut = action.shortcutHint {
                Text(shortcut)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(isSelected ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(.tertiary))
                    .accessibilityLabel("Shortcut \(shortcut)")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isSelected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.clear))
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}

/// Small form for custom snippet placeholders like {name}.
struct SnippetFormView: View {
    @Bindable var form: SnippetFormState
    let onSubmit: () -> Void
    @FocusState private var focused: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(form.snippet.name.isEmpty ? "Snippet" : form.snippet.name, systemImage: "text.badge.star")
                .font(.headline)
            Text("Fill in the fields, then press Return to paste.")
                .font(.callout)
                .foregroundStyle(.secondary)
            Form {
                ForEach(form.fields, id: \.self) { field in
                    TextField(field.capitalized, text: binding(for: field))
                        .focused($focused, equals: field)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            HStack {
                Spacer()
                Button("Paste", action: onSubmit)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .onAppear { focused = form.fields.first }
    }

    private func binding(for field: String) -> Binding<String> {
        Binding(
            get: { form.values[field] ?? "" },
            set: { form.values[field] = $0 }
        )
    }
}

/// Names a history item and moves it into the keychain-backed Secrets vault.
struct SaveSecretView: View {
    @Bindable var form: SaveSecretState
    let onSubmit: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Save as Secret", systemImage: "key.fill")
                .font(.headline)
            Text("Stores the value in your Keychain and removes it from clipboard history. Pasting it asks for Touch ID, and the clipboard is cleared again afterwards.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Form {
                TextField("Name", text: $form.name, prompt: Text("e.g. Prod DB password"))
                    .focused($focused)
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            HStack {
                Spacer()
                Button("Save", action: onSubmit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(form.name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(16)
        .onAppear { focused = true }
    }
}

/// New Password…, New Secret…, New Wi-Fi Network… and Edit, in the right pane (an existing value
/// shows only after Touch ID).
struct EditSecretView: View {
    @Bindable var form: EditSecretState
    let onSubmit: () -> Void
    @FocusState private var focus: Field?

    private enum Field: Hashable { case name, site(Int), username, value, ssid }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(form.title, systemImage: symbol)
                .font(.headline)
            Form {
                if form.kind == .wifi {
                    TextField("Network name", text: $form.ssid, prompt: Text("SSID, exactly as the router shows it"))
                        .focused($focus, equals: .ssid)
                    Picker("Security", selection: $form.security) {
                        ForEach(WiFiSecurity.allCases) { Text($0.title).tag($0) }
                    }
                    Toggle("Hidden network", isOn: $form.hidden)
                }
                if form.showsPasswordFields {
                    sites
                    TextField("Username", text: $form.username, prompt: Text("Optional"))
                        .focused($focus, equals: .username)
                }
                if form.kind != .wifi || form.security.needsPassword { passwordField }
                TextField("Name", text: $form.name, prompt: Text(namePrompt))
                    .focused($focus, equals: .name)
                if form.showsPasswordFields || !form.notes.isEmpty {
                    TextField("Notes", text: $form.notes, prompt: Text("Optional"), axis: .vertical)
                        .lineLimit(1...4)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            if let error = form.error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
            HStack {
                Text("Saved to your Keychain.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Save", action: onSubmit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!form.canSave)
            }
        }
        .padding(16)
        .onAppear {
            focus = form.kind == .wifi ? .ssid : form.isNew ? (form.showsPasswordFields ? .site(0) : .name) : .value
        }
    }

    private var symbol: String {
        switch form.kind {
        case .password: "person.badge.key.fill"
        case .secret: "key.fill"
        case .wifi: "wifi"
        }
    }

    private var namePrompt: String {
        switch form.kind {
        case .wifi: "Optional, e.g. Home"
        case _ where form.showsPasswordFields: "Optional, e.g. Work account"
        default: "e.g. Prod DB password"
        }
    }

    @ViewBuilder
    private var sites: some View {
        ForEach(Array(form.sites.enumerated()), id: \.offset) { index, _ in
            HStack(spacing: 6) {
                TextField(index == 0 ? "Website" : "", text: Binding(
                    get: { form.sites.indices.contains(index) ? form.sites[index] : "" },
                    set: { if form.sites.indices.contains(index) { form.sites[index] = $0 } }
                ), prompt: Text(index == 0 ? "e.g. google.com" : "Another site"))
                .focused($focus, equals: .site(index))
                if form.sites.count > 1 {
                    Button {
                        form.removeSite(at: index)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Remove this site")
                    .accessibilityLabel("Remove site")
                }
                if index == form.sites.count - 1 {
                    Button {
                        form.addSite()
                        focus = .site(form.sites.count - 1)
                    } label: {
                        Image(systemName: "plus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Add another site")
                    .accessibilityLabel("Add site")
                }
            }
        }
    }

    @ViewBuilder
    private var passwordField: some View {
        HStack(spacing: 6) {
            TextField(form.kind == .secret ? "Value" : "Password", text: $form.value)
                .font(.body.monospaced())
                .focused($focus, equals: .value)
            if form.showsPasswordFields {
                Button("Generate") { form.generate() }
                    .help("Suggests two strong passwords")
            }
        }
        if form.showsPasswordFields, let suggestions = form.suggestions {
            PasswordSuggestionsView(suggestions: suggestions) { form.use($0) }
        }
    }
}

/// Two strong passwords side by side, one without and one with symbols; clicking one uses it.
struct PasswordSuggestionsView: View {
    let suggestions: PasswordGenerator.Suggestions
    var compact = false
    let onPick: (String) -> Void

    var body: some View {
        HStack(spacing: 8) {
            option("Letters & digits", suggestions.plain)
            option("With symbols", suggestions.symbols)
        }
    }

    private func option(_ title: String, _ password: String) -> some View {
        Button { onPick(password) } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(password)
                    .font(.system(size: compact ? 10.5 : 12, design: .monospaced))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .foregroundStyle(.primary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .help("Use this password")
        .accessibilityLabel("Use password, \(title.lowercased())")
    }
}

/// Chooses the sync group the selected items are copied into.
struct ShareToGroupView: View {
    @Bindable var form: ShareGroupState
    let onSubmit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Share to Group", systemImage: "person.2.fill")
                .font(.headline)
            Text(form.folder != nil
                 ? "Copies this folder and its \(form.items.count == 1 ? "item" : "\(form.items.count) items") into the group. Every member sees them, end-to-end encrypted. Your folder stays as it is."
                 : form.secret != nil
                 ? "Sends a copy of this secret to the group, end-to-end encrypted. Members paste it after their own Touch ID or password. Changing yours later won't change theirs."
                 : form.items.count == 1
                 ? "Copies this item into the group. Every member sees it, end-to-end encrypted."
                 : "Copies \(form.items.count) items into the group. Every member sees them, end-to-end encrypted.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let kind = form.sensitiveKind {
                Label("This looks like \(kind.description). Everyone in the group will be able to see it.",
                      systemImage: "exclamationmark.shield.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: 2) {
                ForEach(Array(form.groups.enumerated()), id: \.element.id) { index, group in
                    let selected = index == form.selection
                    HStack(spacing: 10) {
                        Image(systemName: "person.2.fill")
                            .frame(width: 20)
                            .foregroundStyle(selected ? AnyShapeStyle(.white) : AnyShapeStyle(.tint))
                        Text(group.name)
                            .foregroundStyle(selected ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                        Spacer()
                        Text("\(group.memberCount) \(group.memberCount == 1 ? "member" : "members")")
                            .font(.caption)
                            .foregroundStyle(selected ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(.secondary))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(selected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.clear))
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        // A group with folders is picked first, so its "Into" menu can be used.
                        let hasFolders = !(form.foldersByGroup[group.id] ?? []).isEmpty
                        form.selection = index
                        if !hasFolders || selected { onSubmit() }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
                }
            }
            if !form.destinations.isEmpty, let group = form.selectedGroup {
                // The chosen group's folders: the copies can go straight into one.
                Picker("Into", selection: $form.destinationID) {
                    Label("\(group.name) · Saved", systemImage: "bookmark").tag(UUID?.none)
                    Divider()
                    ForEach(form.destinations) { folder in
                        // The group's tree, each folder by its path ("Work › Clients").
                        Label(FolderTree(form.destinations).pathName(of: folder.id), systemImage: "folder")
                            .tag(UUID?.some(folder.id))
                    }
                }
                .pickerStyle(.menu)
                .fixedSize()
                .help("Where the copies go in \(group.name) (← → to change)")
            }
            Spacer(minLength: 0)
            HStack {
                Spacer()
                Button(form.sensitiveKind == nil ? "Share" : "Share Anyway", action: onSubmit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(form.selectedGroup == nil)
            }
        }
        .padding(16)
    }
}

/// Label for a history item (labelled items are kept), or the name of a secret. Shows the value it belongs to.
struct LabelFormView: View {
    @Bindable var form: LabelFormState
    let onSubmit: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(form.isSecret ? "Rename Secret" : "Label", systemImage: "tag")
                .font(.headline)
            Text(form.isSecret
                 ? "The name shown for this secret in the panel and in search."
                 : form.isFolder
                 ? "A tag shown on the folder in Saved and searchable. Leave empty to remove it."
                 : "Shown instead of the content in lists and searchable. Labelled items never expire and are listed under Saved. Leave empty to remove the label and let it expire again.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Form {
                TextField("Label", text: $form.text, prompt: Text("e.g. Staging DB host"))
                    .focused($focused)
                LabeledContent("Value") {
                    Text(form.valuePreview)
                        .lineLimit(2)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            HStack {
                Spacer()
                Button("Save", action: onSubmit)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .onAppear { focused = true }
    }
}

/// Streaming AI output with Paste / Copy / Replace actions.
struct AIResultView: View {
    let run: AIRun
    let model: PanelViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: run.action.symbol)
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                Text(run.action.title).font(.headline)
                Spacer()
                ModelPickerMenu { model.rerunAI() }
                if run.isStreaming {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel("Waiting for the response")
                }
            }
            .padding(14)

            Divider()

            ScrollView {
                Group {
                    if let error = run.errorMessage {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.secondary)
                    } else if run.output.isEmpty {
                        Text("Thinking…").foregroundStyle(.secondary)
                    } else {
                        Text(run.output)
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
            }
            .accessibilityLabel("AI result")

            Divider()

            HStack {
                if run.error?.needsSettings == true {
                    Button("Open Settings…") {
                        model.onClose()
                        SettingsOpener.open()
                    }
                }
                Spacer()
                if !run.item.isTransient {
                    Button("Replace Item") { model.replaceItemWithAIOutput() }
                        .disabled(!run.isFinished)
                        .help("⌘R")
                }
                Button("Copy") { model.copyAIOutput() }
                    .disabled(run.output.isEmpty)
                    .help("⌘C")
                Button(run.item.isTransient ? "Replace Selection" : "Paste") { model.pasteAIOutput() }
                    .disabled(!run.isFinished)
                    .buttonStyle(.borderedProminent)
                    .help("Return")
            }
            .padding(12)
        }
    }
}

/// Compact menu showing the active provider's models; changing it updates Settings → Actions too.
struct ModelPickerMenu: View {
    @Environment(AppEnvironment.self) private var env
    var onChange: (() -> Void)?

    var body: some View {
        let prefs = env.prefs
        let provider = prefs.aiProvider
        let catalog = env.modelCatalog
        let models = catalog.models(for: provider, current: prefs.aiModel)

        Menu {
            Section(provider.title) {
                ForEach(models, id: \.self) { id in
                    Button {
                        prefs.aiModel = id
                        onChange?()
                    } label: {
                        if id == prefs.aiModel {
                            Label(AIModelCatalog.displayName(id), systemImage: "checkmark")
                        } else {
                            Text(AIModelCatalog.displayName(id))
                        }
                    }
                }
                if catalog.loading.contains(provider) {
                    Text("Loading models…")
                } else if let error = catalog.errors[provider], !provider.isSubscription {
                    Text(error)
                }
            }
            Divider()
            if !provider.isSubscription {
                Button("Refresh Models") { catalog.reload(provider, customBaseURL: prefs.customBaseURL) }
            }
            Button("Change Provider…") {
                env.panel.close()
                SettingsOpener.open()
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "sparkles")
                Text(prefs.aiModel.isEmpty ? "Choose model" : AIModelCatalog.displayName(prefs.aiModel))
                    .lineLimit(1)
            }
            .font(.caption)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("\(provider.title) model")
        .accessibilityLabel("Model: \(prefs.aiModel)")
        .onAppear { catalog.loadIfNeeded(provider, customBaseURL: prefs.customBaseURL) }
    }
}
