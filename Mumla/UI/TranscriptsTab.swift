import QuickLook
import SwiftData
import SwiftUI

struct TranscriptsTab: View {
    @Bindable var coordinator: FlowCoordinator
    @Environment(\.appearsActive) private var appearsActive
    @State private var searchText = ""
    @State private var query = ""
    @State private var limit = HistoryPaging.pageSize

    var body: some View {
        VStack(spacing: 0) {
            TextField("Search Transcripts", text: $searchText)
                .textFieldStyle(.roundedBorder)
                .padding([.horizontal, .top])
                .padding(.bottom, 8)
            OfflineDictationsView(unfinished: coordinator.unfinished)
            if let error = coordinator.recoveryError {
                HStack(alignment: .firstTextBaseline) {
                    WarningLabel(text: Text(error))
                        .textSelection(.enabled)
                    Spacer()
                    Button("Dismiss", systemImage: "xmark") { coordinator.recoveryError = nil }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                }
                .padding(.horizontal)
                .padding(.bottom, 8)
            }
            TranscriptPage(coordinator: coordinator, query: query, limit: limit) { [limit] in self.limit = limit + HistoryPaging.pageSize }
        }
        .navigationSubtitle(coordinator.dataStore.activity.status?.text ?? Text(verbatim: ""))
        .task(id: RemoteChangePolling(appearsActive: appearsActive, partitionID: coordinator.dataStore.partitionID)) {
            guard appearsActive else { return }
            await coordinator.dataStore.refreshRemoteChangesWhileVisible()
        }
        .task(id: searchText) {
            guard searchText != query else { return }
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            query = searchText
            limit = HistoryPaging.pageSize
        }
    }
}

private struct RemoteChangePolling: Hashable {
    let appearsActive: Bool
    let partitionID: UUID
}

private struct TranscriptPage: View {
    let coordinator: FlowCoordinator
    let query: String
    let limit: Int
    let loadMore: () -> Void
    @Query private var visible: [HistoryEntry]

    init(coordinator: FlowCoordinator, query: String, limit: Int, loadMore: @escaping () -> Void) {
        self.coordinator = coordinator
        self.query = query
        self.limit = limit
        self.loadMore = loadMore
        _visible = Query(HistoryPaging.newestVisible(matching: query, limit: limit))
    }

    var body: some View {
        let hasMore = visible.count == limit
        let windowStart = query.isEmpty ? HistoryPaging.timelineStart(of: visible, hasMore: hasMore) : .distantFuture
        TranscriptList(coordinator: coordinator, visible: visible, windowStart: windowStart, query: query,
                       loadMore: hasMore ? loadMore : nil)
            .id(query)
    }
}

private struct TranscriptList: View {
    let coordinator: FlowCoordinator
    let visible: [HistoryEntry]
    let query: String
    let loadMore: (() -> Void)?
    let windowStart: Date
    @Query private var recordings: [AudioRecording]
    @Query private var hidden: [HistoryEntry]
    @State private var previewURL: URL?
    @State private var loadingAudioID: UUID?

    init(coordinator: FlowCoordinator, visible: [HistoryEntry], windowStart: Date, query: String, loadMore: (() -> Void)?) {
        self.coordinator = coordinator
        self.visible = visible
        self.query = query
        self.loadMore = loadMore
        self.windowStart = windowStart
        _recordings = Query(HistoryPaging.recordings(since: windowStart.addingTimeInterval(-HistoryPaging.captureLead)))
        _hidden = Query(HistoryPaging.hiddenTranscripts(since: windowStart))
    }

    var body: some View {
        let items = TranscriptTimeline.items(visible: visible, hidden: hidden, recordings: recordings.filter { $0.createdAt >= windowStart })
        let recordingsByID = Dictionary(recordings.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let prefetch = HistoryPaging.prefetchIDs(items)
        List {
            ForEach(TranscriptDay.grouping(items, by: \.createdAt)) { day in
                Section(day.title) {
                    ForEach(day.entries) { item in
                        TimelineRow(item: item, recordingsByID: recordingsByID, coordinator: coordinator,
                                    loadingAudioID: loadingAudioID, listen: listen)
                            .onAppear { if prefetch.contains(item.id) { loadMore?() } }
                    }
                }
            }
        }
        .overlay {
            if items.isEmpty {
                if query.isEmpty {
                    ContentUnavailableView {
                        Label("No Transcripts", systemImage: "waveform")
                    } description: {
                        DictateInstruction(mode: coordinator.keyboardShortcutMode)
                    }
                } else {
                    ContentUnavailableView.search(text: query)
                }
            }
        }
        .quickLookPreview($previewURL)
    }

    private func listen(_ recordingID: UUID) {
        Task {
            loadingAudioID = recordingID
            defer { loadingAudioID = nil }
            do { previewURL = try await coordinator.dataStore.audioFile(for: recordingID) }
            catch { coordinator.recoveryError = TranscriptionFailureMessage.listening(for: error) }
        }
    }
}

private struct TimelineRow: View {
    let item: TranscriptTimelineItem
    let recordingsByID: [UUID: AudioRecording]
    let coordinator: FlowCoordinator
    let loadingAudioID: UUID?
    let listen: (UUID) -> Void

    var body: some View {
        VStack(alignment: .leading) {
            switch item {
            case .transcript(let entry):
                TranscriptRow(entry: entry, recording: entry.audioRecordingID.flatMap { recordingsByID[$0] },
                              coordinator: coordinator, isLoadingAudio: loadingAudioID != nil && loadingAudioID == entry.audioRecordingID,
                              listen: listen)
            case .untranscribed(let recording):
                UntranscribedRow(recording: recording, coordinator: coordinator,
                                 isLoadingAudio: loadingAudioID == recording.id, listen: listen)
            }
        }
        .padding(.vertical, 4)
    }
}

private struct TranscriptRow: View {
    let entry: HistoryEntry
    let recording: AudioRecording?
    let coordinator: FlowCoordinator
    let isLoadingAudio: Bool
    let listen: (UUID) -> Void
    @State private var showsEveryone = false
    @State private var isCopied = false

    private var shown: String { showsEveryone ? entry.unfilteredText ?? entry.text : entry.text }
    private var isRetranscribing: Bool {
        entry.audioRecordingID.map { coordinator.retries.transcribing.contains($0) } ?? false
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(shown)
                    .lineLimit(4)
                    .textSelection(.enabled)
                RowDetails(date: entry.createdAt, device: DictationSource.name(entry.deviceName), leftOthersOut: entry.unfilteredText != nil,
                           syncError: recording?.syncError)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if isRetranscribing || isLoadingAudio {
                ProgressView().controlSize(.small)
            } else {
                Button(isCopied ? "Copied" : "Copy", systemImage: isCopied ? "checkmark" : "doc.on.doc", action: copy)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .contentTransition(.symbolEffect(.replace))
            }
        }
        .contextMenu {
            Button("Copy", systemImage: "doc.on.doc", action: copy)
            if entry.unfilteredText != nil {
                Toggle("Show Everyone", systemImage: "person.2", isOn: $showsEveryone)
            }
            if let recordingID = entry.audioRecordingID, recording != nil || !entry.isShared {
                Divider()
                Button("Listen", systemImage: "play.circle") { listen(recordingID) }
                ExportAudioLink(recordingID: recordingID, dataStore: coordinator.dataStore)
                Button("Transcribe Again", systemImage: "arrow.clockwise") {
                    coordinator.transcribeAgain(recordingID)
                }
                .disabled(isRetranscribing)
            } else if entry.audioRecordingID != nil {
                Divider()
                Button("Waiting for Audio", systemImage: "waveform") {}
                    .disabled(true)
            }
            Divider()
            Button("Delete", systemImage: "trash", role: .destructive) {
                coordinator.dataStore.deleteAllVersions(of: entry)
            }
        }
        .onChange(of: showsEveryone) { _, shows in
            if shows { AppDiagnostics.warning("Showed everyone's words", category: "voice_filter") }
        }
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(shown, forType: .string)
        isCopied = true
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            isCopied = false
        }
    }
}

private struct UntranscribedRow: View {
    let recording: AudioRecording
    let coordinator: FlowCoordinator
    let isLoadingAudio: Bool
    let listen: (UUID) -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Not transcribed")
                    .foregroundStyle(.secondary)
                RowDetails(date: recording.createdAt, device: DictationSource.name(recording.info?.deviceName ?? ""), leftOthersOut: false,
                           syncError: recording.syncError)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if isTranscribing || isLoadingAudio {
                ProgressView().controlSize(.small)
            } else {
                Button("Transcribe", action: transcribe)
            }
        }
        .contextMenu {
            Button("Transcribe", systemImage: "text.badge.plus", action: transcribe)
                .disabled(isTranscribing)
            Button("Listen", systemImage: "play.circle") { listen(recording.id) }
            ExportAudioLink(recordingID: recording.id, dataStore: coordinator.dataStore)
            Divider()
            Button("Delete", systemImage: "trash", role: .destructive) {
                coordinator.dataStore.hideRecording(recording.id)
            }
        }
    }

    private var isTranscribing: Bool { coordinator.retries.transcribing.contains(recording.id) }

    private func transcribe() {
        coordinator.transcribeAgain(recording.id)
    }
}

private struct RowDetails: View {
    let date: Date
    let device: String
    let leftOthersOut: Bool
    let syncError: String?

    var body: some View {
        HStack(spacing: 6) {
            Text(date, format: .dateTime.hour().minute())
                .monospacedDigit()
            if !device.isEmpty {
                Text(device)
            }
            if leftOthersOut {
                Image(systemName: "person.2.slash")
                    .help("Other voices left out")
                    .accessibilityLabel("Other voices left out")
            }
            if let syncError {
                WarningLabel(text: Text("Not in iCloud"), systemImage: "exclamationmark.icloud")
                    .help(syncError)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}
