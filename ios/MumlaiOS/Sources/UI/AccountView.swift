import SwiftUI

struct AccountView: View {
    @Environment(DictationCoordinator.self) private var coordinator
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ProPlanRows { AllowanceView(access: coordinator.access) }
                }

                Section {
                    NavigationLink {
                        LanguagesView()
                    } label: {
                        row("Languages", systemImage: "globe", color: .blue, value: languageSummary)
                    }
                    NavigationLink {
                        VoicesView()
                    } label: {
                        row("Voices", systemImage: "person.wave.2.fill", color: .indigo, value: String(localized: coordinator.settings.voices.title))
                    }
                    Toggle(isOn: Binding(get: { coordinator.settings.transcriptStyle == .verbatim }, set: { coordinator.settings.transcriptStyle = $0 ? .verbatim : .clean })) {
                        Label {
                            Text("Transcribe Word for Word")
                        } icon: {
                            SettingsIcon(systemImage: "text.quote", color: .purple)
                        }
                    }
                    NavigationLink {
                        KeyboardSessionView()
                    } label: {
                        row("Keyboard", systemImage: "keyboard", color: .gray, value: sessionSummary)
                    }
                    NavigationLink {
                        StatisticsView()
                    } label: {
                        row("Statistics", systemImage: "chart.bar.fill", color: .orange, value: nil)
                    }
                    let library = coordinator.dataStore.library
                    Toggle(isOn: Binding(get: { library?.sharesDictations ?? true }, set: { library?.setSharesDictations($0) })) {
                        Label {
                            Text("Sync Dictations Between Apps")
                        } icon: {
                            SettingsIcon(systemImage: "icloud.fill", color: .cyan)
                        }
                    }
                    .disabled(library?.accountSession == nil)
                    CloudLibraryRestorationView(dataStore: coordinator.dataStore)
                }

                Section {
                    NavigationLink {
                        AboutView()
                    } label: {
                        row("About", systemImage: "info", color: .gray, value: nil)
                    }
                }
            }
            .navigationTitle("Account")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .close) { dismiss() }
                }
            }
        }
    }

    private func row(_ title: LocalizedStringKey, systemImage: String, color: Color, value: String?) -> some View {
        LabeledContent {
            if let value {
                Text(value)
            }
        } label: {
            Label {
                Text(title)
            } icon: {
                SettingsIcon(systemImage: systemImage, color: color)
            }
        }
    }

    private var languageSummary: String {
        let names = coordinator.settings.spokenLanguages.map(DictationLanguages.displayName(for:))
        return names.isEmpty ? String(localized: "Automatic") : names.formatted(.list(type: .and, width: .narrow))
    }

    private var sessionSummary: String? {
        guard coordinator.sessionActive else { return nil }
        guard let end = coordinator.sessionEndDate else { return String(localized: "On") }
        return String(localized: "Until \(end.formatted(date: .omitted, time: .shortened))")
    }
}

private struct SettingsIcon: View {
    let systemImage: String
    let color: Color

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 29, height: 29)
            .background(color.gradient, in: .rect(cornerRadius: 7))
    }
}

private struct KeyboardSessionView: View {
    @Environment(DictationCoordinator.self) private var coordinator

    var body: some View {
        @Bindable var coordinator = coordinator
        Form {
            Section {
                Picker("End Session After", selection: $coordinator.sessionDuration) {
                    ForEach(SessionDuration.allCases) { duration in
                        Text(duration.displayName).tag(duration)
                    }
                }
            } footer: {
                Text("A session keeps Mumla ready to record when the keyboard can't record by itself.")
            }
            if coordinator.sessionActive {
                Section {
                    Button("End Session Now", role: .destructive) {
                        coordinator.requestSessionEnd()
                    }
                }
            }
        }
        .navigationTitle("Keyboard")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct VoicesView: View {
    @Environment(DictationCoordinator.self) private var coordinator
    @State private var confirmsForgetting = false
    @State private var status: VoiceProfileStatus?

    var body: some View {
        @Bindable var settings = coordinator.settings
        Form {
            Section {
                Picker("Voices", selection: $settings.voices) {
                    ForEach(VoiceSelection.allCases) { selection in
                        Label { Text(selection.title) } icon: { Image(systemName: selection.systemImage) }
                            .tag(selection)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            Section {
                if let status {
                    LabeledContent("Your Voice") { Text(status.title) }
                }
                Button("Forget My Voice", role: .destructive) { confirmsForgetting = true }
                    .disabled(status == nil)
                    .confirmationDialog("Mumla will learn your voice again from your next dictations.",
                                        isPresented: $confirmsForgetting, titleVisibility: .visible) {
                        Button("Forget My Voice", role: .destructive) {
                            Task {
                                await coordinator.forgetMyVoice()
                                status = await coordinator.settings.voiceProfileStatus()
                            }
                        }
                    }
            }
        }
        .task(id: coordinator.settings.voiceChangedAt) { status = await coordinator.settings.voiceProfileStatus() }
        .navigationTitle("Voices")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct StatisticsView: View {
    @Environment(DictationCoordinator.self) private var coordinator
    @State private var stats: HistoryStats?

    var body: some View {
        Form {
            HistoryStatisticsSections(stats: stats)
        }
        .overlay {
            if stats?.entryCount == 0 {
                ContentUnavailableView("No Transcripts", systemImage: "waveform")
            }
        }
        .task(id: coordinator.dataStore.partitionID) { stats = await coordinator.dataStore.historyStats() }
        .navigationTitle("Statistics")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct AboutView: View {
    var body: some View {
        Form {
            Section {
                LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                Link("Privacy Policy", destination: MumlaPro.privacyPolicyURL)
                NavigationLink("Third-party Notices") {
                    ThirdPartyNoticesView()
                }
            }
        }
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct LanguagesView: View {
    @Environment(DictationCoordinator.self) private var coordinator

    private var isSaving: Bool {
        if case .saving = coordinator.dataStore.library?.languagesSave { true } else { false }
    }

    private var canRemoveLanguage: Bool {
        !isSaving && (coordinator.settings.spokenLanguagesOwner != .local || coordinator.settings.spokenLanguages.count > 1)
    }

    var body: some View {
        Form {
            if let library = coordinator.dataStore.library {
                SpokenLanguagesStatus(owner: coordinator.settings.spokenLanguagesOwner, library: library)
            }

            switch coordinator.settings.spokenLanguagesOwner {
            case .unavailable:
                EmptyView()
            case .local, .profile:
                Section {
                    if coordinator.settings.spokenLanguages.isEmpty {
                        Text("Automatic")
                    }
                    ForEach(coordinator.settings.spokenLanguages, id: \.self) { code in
                        Text(DictationLanguages.displayName(for: code))
                    }
                    .onDelete { offsets in
                        coordinator.settings.removeSpokenLanguages(Set(offsets.map { coordinator.settings.spokenLanguages[$0] }))
                    }
                    .deleteDisabled(!canRemoveLanguage)

                    NavigationLink {
                        AddDictationLanguageView()
                    } label: {
                        Label("Add Language", systemImage: "plus")
                    }
                    .disabled(isSaving)
                }
            }
        }
        .navigationTitle("Languages")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct AddDictationLanguageView: View {
    @Environment(DictationCoordinator.self) private var coordinator
    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""

    private var candidates: [String] {
        let enabled = Set(coordinator.settings.spokenLanguages)
        let available = DictationLanguages.selectableCodes().filter { !enabled.contains($0) }
        guard !searchText.isEmpty else { return available }
        return available.filter {
            DictationLanguages.displayName(for: $0).localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        List(candidates, id: \.self) { code in
            Button {
                coordinator.settings.addSpokenLanguage(code)
                dismiss()
            } label: {
                Text(DictationLanguages.displayName(for: code))
                    .foregroundStyle(Color.primary)
            }
        }
        .searchable(text: $searchText)
        .overlay {
            if candidates.isEmpty {
                ContentUnavailableView.search(text: searchText)
            }
        }
        .navigationTitle("Add Language")
        .navigationBarTitleDisplayMode(.inline)
    }
}
