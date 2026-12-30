import CloudKit
import SwiftData
import SwiftUI
import DictationLibrary
import UniformTypeIdentifiers

@main
struct MumlaApp: App {
    @NSApplicationDelegateAdaptor(MumlaAppDelegate.self) private var appDelegate
    @State private var coordinator: FlowCoordinator

    // Keep Settings window smaller than typical display height.
    private let settingsWindowWidth: CGFloat = 520
    private let settingsWindowHeight: CGFloat = 650

    init() {
        if ProcessInfo.processInfo.arguments.contains("--dictation-library") {
            DictationLibraryCommand.runAndExit()
        }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--loss-test") {
            LossTest.runAndExit()
        }
        if ProcessInfo.processInfo.environment["MUMLA_LIBRARY_PROBE"] == "1" {
            DictationLibraryCloudProbe.runAndExit()
        }
        if ProcessInfo.processInfo.environment["MUMLA_ACCESS_PROBE"] == "1" {
            AccessProbe.runAndExit()
        }
        if ProcessInfo.processInfo.environment["MUMLA_INIT_CLOUDKIT_SCHEMA"] == "1" {
            AppCloudKitSchemaBootstrap.runAndExit()
        }
        #endif
        Self.handleTestStateArguments()
        _coordinator = State(initialValue: FlowCoordinator.shared)
        FlowCoordinator.shared.startInterface()
        AppDiagnostics.bootstrap()
    }

    /// `--delete-credentials` deletes this Mac's access session and retired
    /// keys, then exits without showing UI. The data-protection keychain is
    /// invisible to the `security` CLI, so test-state scripts
    /// (mac-fresh-user.sh) invoke the app binary with this flag instead.
    private static func handleTestStateArguments() {
        guard ProcessInfo.processInfo.arguments.contains("--delete-credentials") else { return }
        try? KeychainAccessSessionStore().delete()
        KeychainStore.deleteRetiredAPIKeys()
        exit(0)
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarContent(coordinator: coordinator)
                .modelContainer(coordinator.dataStore.container)
        } label: {
            MenuBarStatusLabel(coordinator: coordinator)
        }
        .menuBarExtraStyle(.menu)

        Settings {
            SettingsView(coordinator: coordinator)
                .frame(
                    minWidth: settingsWindowWidth,
                    maxWidth: settingsWindowWidth,
                    minHeight: settingsWindowHeight,
                    maxHeight: settingsWindowHeight
                )
                .modelContainer(coordinator.dataStore.container)
                .id(coordinator.dataStore.partitionID)
        }
        .windowResizability(.contentSize)
    }
}

// MARK: - Menu Bar

struct MenuBarStatusLabel: View {
    @Bindable var coordinator: FlowCoordinator
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Image(systemName: "waveform")
            .font(.system(size: 16, weight: .semibold))
            .onReceive(NotificationCenter.default.publisher(for: .mumlaOpenSettingsRequested)) { _ in
                openSettingsWindow()
            }
            .task(id: coordinator.settings.voiceUpkeepTrigger, priority: .utility) { await coordinator.settings.keepVoiceCurrent() }
    }

    private func openSettingsWindow() {
        showSettings(.general, coordinator: coordinator, openSettings: openSettings)
    }
}

@MainActor
private func showSettings(_ tab: SettingsTab, coordinator: FlowCoordinator, openSettings: OpenSettingsAction) {
    coordinator.settingsTab = tab
    NSApp.activate()
    openSettings()
}

struct MenuBarContent: View {
    @Bindable var coordinator: FlowCoordinator
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        AllowanceMenuItem(access: coordinator.access)

        Toggle("Press Return After Pasting", isOn: $coordinator.autoSend)

        Picker("Shortcut Mode", selection: $coordinator.keyboardShortcutMode) {
            ForEach(KeyboardShortcutMode.allCases) { mode in
                Text(mode.displayName).tag(mode)
            }
        }
        .pickerStyle(.inline)

        Divider()

        PendingWordSuggestions(coordinator.dataStore.wordSuggestions.all) { suggestions in
            if !suggestions.isEmpty {
                Button("New Words…") {
                    showSettings(.dictionary, coordinator: coordinator, openSettings: openSettings)
                }
                .badge(suggestions.count)
            }
        }

        Button("Transcripts…") {
            showSettings(.transcripts, coordinator: coordinator, openSettings: openSettings)
        }

        Button("Settings…") {
            showSettings(.general, coordinator: coordinator, openSettings: openSettings)
        }
        .keyboardShortcut(",", modifiers: .command)

        Menu("Diagnostics") {
            Button("Copy Diagnostics") {
                coordinator.copyDiagnostics()
            }
            Button("Open Logs Folder") {
                coordinator.openDiagnosticsLogsFolder()
            }
        }

        Divider()

        Button("Quit") {
            NSApplication.shared.terminate(nil)
        }
        .keyboardShortcut("q", modifiers: .command)
    }
}

private struct AllowanceMenuItem: View {
    let access: MumlaAccess
    @Environment(\.openURL) private var openURL

    var body: some View {
        switch access.state {
        case .checking:
            EmptyView()
        case .available(let allowance):
            if allowance.showsProBadge {
                Text("Mumla Pro")
            } else if allowance.isExhausted {
                Text("No minutes left until \(allowance.resetsAt, format: .dateTime.month(.wide).day())")
            } else {
                Text("\(allowance.remaining.wholeMinutes) of \(allowance.limit.wholeMinutes) min left")
            }
            Divider()
        case .iCloudUnavailable(.noAccount):
            Button("Sign In to iCloud to Dictate…") {
                openURL(URL(string: "x-apple.systempreferences:com.apple.systempreferences.AppleIDSettings")!)
            }
            Divider()
        case .iCloudUnavailable:
            Text("iCloud is unavailable")
            Divider()
        case .serviceUnavailable:
            Text("Can't reach Mumla")
            Divider()
        }
    }
}

// MARK: - Settings Window

struct SettingsView: View {
    @Bindable var coordinator: FlowCoordinator

    var body: some View {
        TabView(selection: $coordinator.settingsTab) {
            Tab("Transcripts", systemImage: "text.quote", value: .transcripts) {
                TranscriptsTab(coordinator: coordinator)
            }
            Tab("Dictionary", systemImage: "character.book.closed", value: .dictionary) {
                PendingWordSuggestions(coordinator.dataStore.wordSuggestions.all) {
                    DictionarySettingsTab(coordinator: coordinator, suggestions: $0)
                }
            }
            Tab("General", systemImage: "gear", value: .general) {
                GeneralSettingsTab(coordinator: coordinator)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct GeneralSettingsTab: View {
    @Bindable var coordinator: FlowCoordinator
    @State private var showThirdPartyNotices = false
    @State private var confirmsClearing = false
    @State private var stats: HistoryStats?

    var body: some View {
        Form {
            Section {
                AllowanceView(access: coordinator.access)
                ProStatusRow(access: coordinator.access)
            }

            MissingPermissionsSection(coordinator: coordinator)

            ShortcutSettingsSection(coordinator: coordinator)

            SpokenLanguagesSection(coordinator: coordinator)

            VoicesSection(coordinator: coordinator)

            Section {
                Toggle("Transcribe Word for Word", isOn: Binding(get: { coordinator.settings.transcriptStyle == .verbatim }, set: { coordinator.settings.transcriptStyle = $0 ? .verbatim : .clean }))
                Toggle("Launch at Login", isOn: $coordinator.launchAtLogin)
            }

            Section {
                let library = coordinator.dataStore.library
                Toggle("Sync Dictations Between Apps", isOn: Binding(get: { library?.sharesDictations ?? true }, set: { library?.setSharesDictations($0) }))
                    .disabled(library?.accountSession == nil)
                CloudLibraryRestorationView(dataStore: coordinator.dataStore)
            }

            Section {
                Button("Clear Transcripts…", systemImage: "trash", role: .destructive) { confirmsClearing = true }
                    .confirmationDialog("Clear All Transcripts?", isPresented: $confirmsClearing) {
                        Button("Clear Transcripts", role: .destructive) {
                            coordinator.dataStore.clear()
                            Task { await loadStats() }
                        }
                    } message: {
                        Text("Original recordings are kept.")
                    }
            }

            HistoryStatisticsSections(stats: stats)

            Section {
                Button("Third-party Notices", systemImage: "doc.text") { showThirdPartyNotices = true }
            }
        }
        .formStyle(.grouped)
        .task(id: coordinator.dataStore.partitionID) { await loadStats() }
        .sheet(isPresented: $showThirdPartyNotices) {
            NavigationStack {
                ThirdPartyNoticesView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showThirdPartyNotices = false }
                        }
                    }
            }
            .frame(minWidth: 520, minHeight: 500)
        }
    }

    private func loadStats() async {
        stats = await coordinator.dataStore.historyStats()
    }
}

private struct ShortcutSettingsSection: View {
    @Bindable var coordinator: FlowCoordinator

    var body: some View {
        Section("Shortcut") {
            Picker("Mode", selection: $coordinator.keyboardShortcutMode) {
                ForEach(KeyboardShortcutMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            switch coordinator.keyboardShortcutMode {
            case .holdToTalk:
                LabeledContent("Talk") {
                    KeyGesture(action: "Hold", key: "fn")
                }
                LabeledContent("Keep listening") {
                    KeyGesture(action: "Double-tap", key: "fn")
                }
            case .toggleOnly:
                LabeledContent("Start or stop") {
                    KeyGesture(action: "Press", key: "fn")
                }
            }
        }
    }
}

private struct VoicesSection: View {
    let coordinator: FlowCoordinator
    @State private var confirmsForgetting = false
    @State private var status: VoiceProfileStatus?

    var body: some View {
        @Bindable var settings = coordinator.settings
        Section("Voices") {
            Picker("Transcribe", selection: $settings.voices) {
                ForEach(VoiceSelection.allCases) { selection in
                    Label { Text(selection.title) } icon: { Image(systemName: selection.systemImage) }
                        .tag(selection)
                }
            }
            .pickerStyle(.segmented)
            LabeledContent("Your Voice") {
                HStack {
                    if let status { Text(status.title) }
                    Button("Forget My Voice", role: .destructive) { confirmsForgetting = true }
                        .disabled(status == nil)
                }
            }
            .confirmationDialog("Mumla will learn your voice again from your next dictations.", isPresented: $confirmsForgetting) {
                Button("Forget My Voice", role: .destructive) {
                    Task {
                        await coordinator.forgetMyVoice()
                        status = await coordinator.settings.voiceProfileStatus()
                    }
                }
            }
        }
        .task(id: coordinator.settings.voiceChangedAt) { status = await coordinator.settings.voiceProfileStatus() }
    }
}

private struct SpokenLanguagesSection: View {
    @Bindable var coordinator: FlowCoordinator

    private var addableLanguageCodes: [String] {
        let enabled = Set(coordinator.settings.spokenLanguages)
        return DictationLanguages.selectableCodes().filter { !enabled.contains($0) }
    }

    private var isSaving: Bool {
        if case .saving = coordinator.dataStore.library?.languagesSave { true } else { false }
    }

    private var canRemoveLanguage: Bool {
        !isSaving && (coordinator.settings.spokenLanguagesOwner != .local || coordinator.settings.spokenLanguages.count > 1)
    }

    var body: some View {
        Section("Spoken Languages") {
            if let library = coordinator.dataStore.library {
                SpokenLanguagesStatus(owner: coordinator.settings.spokenLanguagesOwner, library: library)
            }

            switch coordinator.settings.spokenLanguagesOwner {
            case .unavailable:
                EmptyView()
            case .local, .profile:
                if coordinator.settings.spokenLanguages.isEmpty {
                    Text("Automatic")
                }
                ForEach(coordinator.settings.spokenLanguages, id: \.self) { code in
                    LabeledContent(DictationLanguages.displayName(for: code)) {
                        Button("Remove", systemImage: "minus.circle.fill") {
                            coordinator.settings.removeSpokenLanguages([code])
                        }
                        .labelStyle(.iconOnly)
                        .foregroundStyle(.secondary)
                        .buttonStyle(.borderless)
                        .disabled(!canRemoveLanguage)
                    }
                }

                Menu {
                    ForEach(addableLanguageCodes, id: \.self) { code in
                        Button(DictationLanguages.displayName(for: code)) {
                            coordinator.settings.addSpokenLanguage(code)
                        }
                    }
                } label: {
                    Label("Add Language", systemImage: "plus")
                }
                .disabled(isSaving)
            }
        }
    }
}

private struct MissingPermissionsSection: View {
    let coordinator: FlowCoordinator

    var body: some View {
        if coordinator.shortcutStatus != .running || !coordinator.inputMonitoringPermissionGranted || !coordinator.accessibilityPermissionGranted {
            Section("Permissions") {
                if !coordinator.inputMonitoringPermissionGranted {
                    LabeledContent("Dictation Shortcut") {
                        Button("Allow") { Task { await coordinator.guideInputMonitoringAccess() } }
                            .accessibilityLabel("Allow \(String(localized: "Dictation Shortcut"))")
                    }
                }
                if coordinator.shortcutStatus == .needsRestart {
                    LabeledContent("Dictation Shortcut") {
                        Button("Restart Mumla") { OnboardingController.relaunchApp() }
                    }
                }
                if coordinator.shortcutStatus == .unavailable {
                    WarningLabel(text: Text("Mumla couldn't turn on the fn shortcut."))
                }
                if !coordinator.accessibilityPermissionGranted {
                    LabeledContent("Auto-Paste") {
                        Button("Allow") { Task { await coordinator.guideAccessibilityAccess() } }
                            .accessibilityLabel("Allow \(String(localized: "Auto-Paste"))")
                    }
                }
            }
            .buttonStyle(.borderedProminent)
        }
    }
}

// MARK: - Dictionary Tab
struct DictionarySettingsTab: View {
    @Bindable var coordinator: FlowCoordinator
    let suggestions: [WordSuggestion]
    @Query(
        filter: #Predicate<VocabularyEntry> { !$0.isTombstone },
        sort: [SortDescriptor(\VocabularyEntry.text, comparator: .localizedStandard), SortDescriptor(\VocabularyEntry.id)],
        animation: .snappy
    ) private var entries: [VocabularyEntry]
    @State private var selection = Set<String>()
    @State private var newWord = ""
    @State private var isAddingWord = false
    @State private var editingID: String?
    @State private var editingText = ""
    @FocusState private var isNewWordFocused: Bool
    @FocusState private var isEditingFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            List(selection: $selection) {
                WordSuggestionsSection(suggestions: suggestions) {
                    coordinator.dataStore.addVocabularyTerm($0.term)
                } refuse: {
                    coordinator.dataStore.refuseVocabularyTerm($0.term)
                }
                .selectionDisabled()
                Section {
                    ForEach(entries, id: \.id) { entry in
                        HStack {
                            if editingID == entry.id {
                                TextField("Word or phrase", text: $editingText)
                                    .textFieldStyle(.plain)
                                    .focused($isEditingFocused)
                                    .onSubmit { saveEdit(entry) }
                                    .onExitCommand { editingID = nil }
                            } else {
                                Text(entry.text)
                            }
                        }
                    }
                } header: {
                    if !suggestions.isEmpty { Text("Dictionary") }
                }
            }
            .contextMenu(forSelectionType: String.self) { ids in
                if ids.count == 1, let id = ids.first {
                    Button("Edit", systemImage: "pencil") { startEditing(id) }
                }
                Button("Delete", systemImage: "trash", role: .destructive) { delete(ids) }
            } primaryAction: { ids in
                if ids.count == 1, let id = ids.first { startEditing(id) }
            }
            .onDeleteCommand { delete(selection) }
            .overlay {
                if entries.isEmpty && suggestions.isEmpty && !isAddingWord {
                    ContentUnavailableView("No Words", systemImage: "character.book.closed")
                }
            }

            Divider()

            // Add new word section
            HStack {
                if isAddingWord {
                    TextField("Word or phrase", text: $newWord)
                        .textFieldStyle(.roundedBorder)
                        .focused($isNewWordFocused)
                        .onSubmit { addWord() }
                        .onExitCommand { cancelAdding() }

                    Button("Add") { addWord() }
                        .buttonStyle(.borderedProminent)
                        .disabled(VocabularyTerm.displayText(from: newWord) == nil)

                    Button("Cancel") { cancelAdding() }
                } else {
                    Button("Add Word", systemImage: "plus") {
                        isAddingWord = true
                        isNewWordFocused = true
                    }

                    Spacer()

                    Menu("More", systemImage: "ellipsis") {
                        Button("Import…", systemImage: "square.and.arrow.down") { importVocabulary() }
                        Button("Export…", systemImage: "square.and.arrow.up") { exportVocabulary() }
                            .disabled(entries.isEmpty)
                    }
                    .menuIndicator(.hidden)
                    .labelStyle(.iconOnly)
                    .fixedSize()
                }
            }
            .padding()
        }
    }

    private func addWord() {
        coordinator.dataStore.addVocabularyTerm(newWord)
        cancelAdding()
    }

    private func cancelAdding() {
        newWord = ""
        isAddingWord = false
    }

    private func startEditing(_ id: String) {
        guard let entry = entries.first(where: { $0.id == id }) else { return }
        editingID = entry.id
        editingText = entry.text
        isEditingFocused = true
    }

    private func saveEdit(_ entry: VocabularyEntry) {
        coordinator.dataStore.updateVocabularyTerm(entry, to: editingText)
        editingID = nil
    }

    private func delete(_ ids: Set<String>) {
        for entry in entries where ids.contains(entry.id) {
            coordinator.dataStore.removeVocabularyTerm(entry)
        }
        selection.subtract(ids)
    }

    private func importVocabulary() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = String(localized: "The words in the file replace your whole dictionary.")
        panel.prompt = String(localized: "Replace Dictionary")

        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            let data = try Data(contentsOf: url)
            let decoded = try JSONDecoder().decode(VocabularyFile.self, from: data)
            coordinator.dataStore.replaceVocabulary(with: decoded.words)
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    private func exportVocabulary() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "vocabulary.json"
        panel.message = String(localized: "Choose where to save your dictionary")

        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            let file = VocabularyFile(words: entries.map(\.text))
            let data = try JSONEncoder().encode(file)
            try data.write(to: url)
        } catch {
            NSAlert(error: error).runModal()
        }
    }
}

private struct VocabularyFile: Codable {
    let words: [String]
}
