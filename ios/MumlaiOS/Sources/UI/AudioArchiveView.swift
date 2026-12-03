import QuickLook
import SwiftData
import SwiftUI

struct AudioArchiveView: View {
    let dataStore: MumlaDataStore
    @State private var limit = HistoryPaging.pageSize

    var body: some View {
        RecordingPage(dataStore: dataStore, limit: limit) { [limit] in self.limit = limit + HistoryPaging.pageSize }
            .task(id: dataStore.partitionID) { await dataStore.refreshRemoteChangesWhileVisible() }
    }
}

private struct RecordingPage: View {
    let dataStore: MumlaDataStore
    let limit: Int
    let loadMore: () -> Void
    @Query private var recordings: [AudioRecording]

    init(dataStore: MumlaDataStore, limit: Int, loadMore: @escaping () -> Void) {
        self.dataStore = dataStore
        self.limit = limit
        self.loadMore = loadMore
        _recordings = Query(HistoryPaging.newestRecordings(limit: limit))
    }

    var body: some View {
        RecordingList(dataStore: dataStore, recordings: recordings, limit: limit,
                      loadMore: recordings.count == limit ? loadMore : nil)
    }
}

private struct RecordingList: View {
    let dataStore: MumlaDataStore
    let recordings: [AudioRecording]
    let loadMore: (() -> Void)?
    @Query private var history: [HistoryEntry]

    init(dataStore: MumlaDataStore, recordings: [AudioRecording], limit: Int, loadMore: (() -> Void)?) {
        self.dataStore = dataStore
        self.recordings = recordings
        self.loadMore = loadMore
        _history = Query(HistoryPaging.transcripts(of: recordings, limit: limit))
    }

    var body: some View {
        let transcripts = HistoryPaging.latestTranscripts(history)
        let prefetch = HistoryPaging.prefetchIDs(recordings)
        List {
            Section {
                ForEach(recordings) { recording in
                    RecordingRow(recording: recording, transcript: transcripts[recording.id], dataStore: dataStore)
                        .onAppear { if prefetch.contains(recording.id) { loadMore?() } }
                }
            } header: {
                Text("Original Recordings")
            } footer: {
                Text("Deleting transcript history keeps its original audio.")
            }
        }
        .overlay {
            if recordings.isEmpty {
                ContentUnavailableView("No Recordings", systemImage: "waveform", description: Text("Your original audio will appear here as you dictate."))
            }
        }
    }
}

private struct RecordingRow: View {
    let recording: AudioRecording
    let transcript: String?
    let dataStore: MumlaDataStore

    var body: some View {
        VStack(alignment: .leading) {
            if let info = recording.info {
                VStack(alignment: .leading, spacing: 8) {
                    Text(info.createdAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.headline)
                    Text(transcript ?? String(localized: "Audio saved without a transcript"))
                        .lineLimit(3)
                        .textSelection(.enabled)
                    Text("\(info.deviceName) · \(info.byteCount.formatted(.byteCount(style: .file)))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let error = recording.syncError {
                        Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                    }
                    AudioAttachmentControls(recordingID: info.id, dataStore: dataStore)
                        .buttonStyle(.borderless)
                }
                .padding(.vertical, 4)
            } else {
                Label("Recording metadata could not be read", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
            }
        }
    }
}

struct AudioAttachmentControls: View {
    let recordingID: UUID
    let dataStore: MumlaDataStore
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(alignment: .top))
        layout {
            ListenButton(recordingID: recordingID, dataStore: dataStore)
            ExportAudioLink(recordingID: recordingID, dataStore: dataStore)
        }
    }
}

struct ListenButton: View {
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
                Text(downloadError).font(.caption).foregroundStyle(.red).textSelection(.enabled)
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
            downloadError = error.localizedDescription
        }
    }
}
