import QuickLook
import SwiftData
import SwiftUI

struct TranscriptsView: View {
    let open: (UUID) -> Void
    @Environment(DictationCoordinator.self) private var coordinator
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VisibleHistoryPages(query: "") { entries, loadMore in
            TranscriptList(entries: entries, loadMore: loadMore, open: open)
        }
        .safeAreaInset(edge: .top, spacing: 0) { OfflineDictationsView(unfinished: coordinator.unfinished) }
        .navigationTitle("Transcripts")
        .navigationSubtitle(coordinator.dataStore.activity.status?.text ?? Text(verbatim: ""))
        .toolbarTitleDisplayMode(.inlineLarge)
        .task(id: RemoteChangePolling(scenePhase: scenePhase, partitionID: coordinator.dataStore.partitionID)) {
            guard scenePhase == .active else { return }
            await coordinator.dataStore.refreshRemoteChangesWhileVisible()
        }
    }
}

private struct RemoteChangePolling: Hashable {
    let scenePhase: ScenePhase
    let partitionID: UUID
}

private struct TranscriptList: View {
    let entries: [HistoryEntry]
    let loadMore: (() -> Void)?
    let open: (UUID) -> Void
    @Environment(DictationCoordinator.self) private var coordinator
    @Query private var recordings: [AudioRecording]
    @Query private var hidden: [HistoryEntry]
    @State private var previewURL: URL?
    @State private var loadingAudioID: UUID?
    @State private var failure: String?

    init(entries: [HistoryEntry], loadMore: (() -> Void)?, open: @escaping (UUID) -> Void) {
        self.entries = entries
        self.loadMore = loadMore
        self.open = open
        let start = HistoryPaging.timelineStart(of: entries, hasMore: loadMore != nil)
        _recordings = Query(HistoryPaging.recordings(since: start))
        _hidden = Query(HistoryPaging.hiddenTranscripts(since: start))
    }

    var body: some View {
        let items = TranscriptTimeline.items(visible: entries, hidden: hidden, recordings: recordings)
        let prefetch = HistoryPaging.prefetchIDs(items)
        List {
            if !coordinator.lastErrorMessage.isEmpty {
                Section {
                    HStack(spacing: 4) {
                        WarningLabel(text: Text(coordinator.lastErrorMessage))
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button(action: coordinator.dismissError) {
                            Label("Dismiss", systemImage: "xmark")
                                .labelStyle(.iconOnly)
                                .frame(width: 44, height: 44)
                                .contentShape(.rect)
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                    }
                }
            }
            if let notice = coordinator.savedNotice {
                Section {
                    Label(notice, systemImage: "waveform.badge.checkmark")
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(TranscriptDay.grouping(items, by: \.createdAt)) { day in
                Section {
                    ForEach(day.entries) { item in
                        Group {
                            switch item {
                            case .transcript(let entry):
                                TranscriptRow(entry: entry) { open(entry.id) }
                            case .untranscribed(let recording):
                                UntranscribedRow(recording: recording, isLoadingAudio: loadingAudioID == recording.id,
                                                 transcribe: transcribe, listen: listen)
                            }
                        }
                        .onAppear {
#if DEBUG
                            RecentHandoffProbe.presented(item.id)
#endif
                            if prefetch.contains(item.id) { loadMore?() }
                        }
                    }
                } header: {
                    Text(day.title)
                        .font(.headline)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.plain)
        .animation(.smooth, value: items.first?.id)
        .overlay {
            if items.isEmpty {
                ContentUnavailableView("No Transcripts", systemImage: "waveform")
            }
        }
        .quickLookPreview($previewURL)
        .alert(failure ?? "", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {}
    }

    private func transcribe(_ recordingID: UUID) {
        Task { failure = await coordinator.transcribeAgain(recordingID) }
    }

    private func listen(_ recordingID: UUID) {
        Task {
            loadingAudioID = recordingID
            defer { loadingAudioID = nil }
            do { previewURL = try await coordinator.dataStore.audioFile(for: recordingID) }
            catch { failure = TranscriptionFailureMessage.listening(for: error) }
        }
    }
}

private struct UntranscribedRow: View {
    let recording: AudioRecording
    let isLoadingAudio: Bool
    let transcribe: (UUID) -> Void
    let listen: (UUID) -> Void
    @Environment(DictationCoordinator.self) private var coordinator

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Not transcribed")
                    .foregroundStyle(.secondary)
                Text(recording.createdAt, format: .dateTime.hour().minute())
                    .monospacedDigit()
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if isLoadingAudio || coordinator.retries.transcribing.contains(recording.id) {
                ProgressView()
                    .frame(width: 44, height: 44)
            } else {
                Button("Transcribe") { transcribe(recording.id) }
                    .buttonStyle(.bordered)
            }
        }
        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
        .padding(.vertical, 4)
        .contextMenu {
            Button("Transcribe", systemImage: "text.badge.plus") { transcribe(recording.id) }
                .disabled(coordinator.retries.transcribing.contains(recording.id))
            Button("Listen", systemImage: "play.circle") { listen(recording.id) }
            ExportAudioLink(recordingID: recording.id, dataStore: coordinator.dataStore)
            Button("Delete", systemImage: "trash", role: .destructive, action: delete)
        }
        .swipeActions {
            Button("Delete", systemImage: "trash", role: .destructive, action: delete)
        }
    }

    private func delete() {
        coordinator.dataStore.hideRecording(recording.id)
    }
}

struct VisibleHistoryPages<Content: View>: View {
    let query: String
    @ViewBuilder let content: (_ entries: [HistoryEntry], _ loadMore: (() -> Void)?) -> Content
    @State private var limit = HistoryPaging.pageSize

    var body: some View {
        VisibleHistoryPage(query: query, limit: limit, content: content) { [limit] in self.limit = limit + HistoryPaging.pageSize }
    }
}

private struct VisibleHistoryPage<Content: View>: View {
    let limit: Int
    let content: (_ entries: [HistoryEntry], _ loadMore: (() -> Void)?) -> Content
    let loadMore: () -> Void
    @Query private var entries: [HistoryEntry]

    init(query: String, limit: Int, content: @escaping (_ entries: [HistoryEntry], _ loadMore: (() -> Void)?) -> Content,
         loadMore: @escaping () -> Void) {
        self.limit = limit
        self.content = content
        self.loadMore = loadMore
        _entries = Query(HistoryPaging.newestVisible(matching: query, limit: limit))
    }

    var body: some View {
        content(entries, entries.count == limit ? loadMore : nil)
    }
}

struct TranscriptRow: View {
    let entry: HistoryEntry
    let open: () -> Void
    @Environment(DictationCoordinator.self) private var coordinator
    @State private var copies = 0

    private var isCopied: Bool { coordinator.copiedTranscript?.isCopy(of: entry) == true }

    var body: some View {
        HStack(spacing: 4) {
            Button(action: open) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(entry.text)
                        .lineLimit(3)
                        .foregroundStyle(.primary)
                    HStack(spacing: 6) {
                        Text(entry.createdAt, format: .dateTime.hour().minute())
                            .monospacedDigit()
                        if entry.unfilteredText != nil {
                            Image(systemName: "person.2.slash")
                                .accessibilityLabel("Other voices left out")
                        }
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(accessibilityLabel)
            Button(action: copy) {
                Label(isCopied ? "Copied" : "Copy", systemImage: isCopied ? "checkmark" : "doc.on.doc")
                    .labelStyle(.iconOnly)
                    .font(.body.weight(.medium))
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.tint)
            .animation(.smooth(duration: 0.3), value: isCopied)
            .sensoryFeedback(.impact(weight: .light), trigger: copies)
        }
        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
        .padding(.vertical, 4)
        .contextMenu {
            Button("Copy", systemImage: "doc.on.doc", action: copy)
            ShareLink(item: entry.text)
            Button("Delete", systemImage: "trash", role: .destructive, action: delete)
        }
        .swipeActions {
            Button("Delete", systemImage: "trash", role: .destructive, action: delete)
        }
    }

    private var accessibilityLabel: Text {
        let preview = entry.text.count > 120 ? String(entry.text.prefix(120)) + "…" : entry.text
        let time = entry.createdAt.formatted(date: .omitted, time: .shortened)
        return Text("\(preview), \(time)")
    }

    private func copy() {
        coordinator.copy(entry)
        copies += 1
        AccessibilityNotification.Announcement("Copied").post()
    }

    private func delete() {
        coordinator.dataStore.deleteAllVersions(of: entry)
    }
}

struct TranscriptView: View {
    @Environment(DictationCoordinator.self) private var coordinator
    @Environment(\.dismiss) private var dismiss
    @Query private var matches: [HistoryEntry]
    @State private var copies = 0
    @State private var showsEveryone = false
    @State private var failure: String?

    init(id: UUID) {
        _matches = Query(filter: #Predicate<HistoryEntry> { $0.id == id })
    }

    var body: some View {
        if let opened = matches.first {
            LatestVersion(of: opened) { entry in
                RecordingAvailability(recordingID: entry.audioRecordingID) { recording in
                    content(entry, recording: recording)
                }
            }
            .alert(failure ?? "", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {}
        } else {
            ContentUnavailableView("Transcript Deleted", systemImage: "trash")
        }
    }

    private func content(_ entry: HistoryEntry, recording: AudioRecording?) -> some View {
        let recordingID = recording?.id
        let isCopied = coordinator.copiedTranscript?.isCopy(of: entry) == true
        let shown = showsEveryone ? entry.unfilteredText ?? entry.text : entry.text
        let isTranscribing = recordingID.map { coordinator.retries.transcribing.contains($0) } ?? false
        return ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text(shown)
                    .font(shown.count > 280 ? .body : .title2)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentTransition(.opacity)
                    .animation(.smooth, value: showsEveryone)
                HStack {
                    if let recordingID {
                        ListenButton(recordingID: recordingID, dataStore: coordinator.dataStore)
                    } else if entry.isShared, entry.audioRecordingID != nil {
                        Label("Waiting for Audio", systemImage: "waveform")
                            .foregroundStyle(.secondary)
                            .accessibilityAddTraits(.updatesFrequently)
                    }
                    if isTranscribing {
                        ProgressView()
                    }
                    if entry.unfilteredText != nil {
                        Toggle(isOn: $showsEveryone) {
                            Label("Show Everyone", systemImage: "person.2")
                        }
                        .toggleStyle(.button)
                        .onChange(of: showsEveryone) { _, shows in
                            if shows { CrashReporting.warning("Showed everyone's words", category: "voice_filter") }
                        }
                    }
                }
                .buttonStyle(.bordered)
                Text(details(entry))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .navigationTitle(String(localized: "\(entry.createdAt.transcriptDayTitle()), \(entry.createdAt.formatted(date: .omitted, time: .shortened))"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu("More", systemImage: "ellipsis") {
                    ShareLink(item: entry.text)
                    if let everyone = entry.unfilteredText {
                        Button("Copy Everything", systemImage: "doc.on.doc") {
                            UIPasteboard.general.string = everyone
                            CrashReporting.warning("Copied everyone's words", category: "voice_filter")
                        }
                    }
                    if let recordingID {
                        ExportAudioLink(recordingID: recordingID, dataStore: coordinator.dataStore)
                        Button("Transcribe Again", systemImage: "arrow.clockwise") {
                            Task { failure = await coordinator.transcribeAgain(recordingID) }
                        }
                        .disabled(isTranscribing || (recording?.info?.source == "unified/RemoteCoder" && recording?.uploaded == false))
                    }
                    Button("Delete", systemImage: "trash", role: .destructive) {
                        coordinator.dataStore.deleteAllVersions(of: entry)
                        dismiss()
                    }
                }
            }
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    coordinator.copy(entry)
                    copies += 1
                    AccessibilityNotification.Announcement("Copied").post()
                } label: {
                    Label(isCopied ? "Copied" : "Copy", systemImage: isCopied ? "checkmark" : "doc.on.doc")
                        .labelStyle(.titleOnly)
                }
                .buttonStyle(.glassProminent)
                .sensoryFeedback(.impact(weight: .light), trigger: copies)
            }
        }
    }

    private func details(_ entry: HistoryEntry) -> String {
        let words = entry.text.split(whereSeparator: \.isWhitespace).count
        var parts = [String(localized: "\(words) words")]
        if !entry.deviceName.isEmpty {
            parts.append(DictationSource.name(entry.deviceName))
        }
        return parts.joined(separator: " · ")
    }
}

private struct LatestVersion<Content: View>: View {
    let opened: HistoryEntry
    @Query private var versions: [HistoryEntry]
    @ViewBuilder let content: (HistoryEntry) -> Content

    init(of opened: HistoryEntry, @ViewBuilder content: @escaping (HistoryEntry) -> Content) {
        self.opened = opened
        self.content = content
        let recordingID = opened.audioRecordingID
        var query = FetchDescriptor<HistoryEntry>(
            predicate: recordingID.map { id in #Predicate<HistoryEntry> { $0.audioRecordingID == id && !$0.isHidden } }
                ?? #Predicate<HistoryEntry> { _ in false },
            sortBy: [SortDescriptor(\HistoryEntry.createdAt, order: .reverse)]
        )
        query.fetchLimit = 1
        _versions = Query(query)
    }

    var body: some View {
        content(versions.first ?? opened)
    }
}

private struct RecordingAvailability<Content: View>: View {
    @Query private var recordings: [AudioRecording]
    @ViewBuilder let content: (AudioRecording?) -> Content

    init(recordingID: UUID?, @ViewBuilder content: @escaping (AudioRecording?) -> Content) {
        self.content = content
        var query = FetchDescriptor<AudioRecording>(
            predicate: recordingID.map { id in #Predicate<AudioRecording> { $0.id == id } } ?? #Predicate<AudioRecording> { _ in false }
        )
        query.fetchLimit = 1
        _recordings = Query(query)
    }

    var body: some View {
        content(recordings.first)
    }
}

private struct ListenButton: View {
    let recordingID: UUID
    let dataStore: MumlaDataStore
    @State private var previewURL: URL?
    @State private var isDownloading = false
    @State private var downloadError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Button("Listen", systemImage: "play.circle") { Task { await listen() } }
                    .disabled(isDownloading)
                if isDownloading { ProgressView().controlSize(.small) }
            }
            if let downloadError {
                WarningLabel(text: Text(downloadError)).font(.subheadline)
            }
        }
        .quickLookPreview($previewURL)
    }

    private func listen() async {
        isDownloading = true
        defer { isDownloading = false }
        do {
            previewURL = try await dataStore.audioFile(for: recordingID)
            downloadError = nil
        } catch {
            downloadError = TranscriptionFailureMessage.listening(for: error)
        }
    }
}
