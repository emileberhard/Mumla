import Foundation
import SwiftData
import Testing

@Suite("History paging")
@MainActor
struct HistoryPagingTests {
    private let container: ModelContainer
    private let oldest: AudioRecording
    private let middle: AudioRecording
    private let newest: AudioRecording
    private let untranscribed: AudioRecording
    private let olderUntranscribed: AudioRecording

    init() throws {
        container = try ModelContainer(for: HistoryEntry.self, AudioRecording.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        oldest = try Self.recording(at: 100)
        middle = try Self.recording(at: 200)
        newest = try Self.recording(at: 300)
        untranscribed = try Self.recording(at: 400)
        olderUntranscribed = try Self.recording(at: 50)
        for recording in [oldest, middle, newest, untranscribed, olderUntranscribed] { context.insert(recording) }
        context.insert(Self.transcript("oldest", at: 101, of: oldest))
        context.insert(Self.transcript("middle first", at: 201, of: middle))
        context.insert(Self.transcript("middle again", at: 500, of: middle))
        context.insert(Self.transcript("middle deleted", at: 600, of: middle, hidden: true))
        context.insert(Self.transcript("newest", at: 301, of: newest))
        context.insert(Self.transcript("text only", at: 250, of: nil))
        try context.save()
    }

    private static func recording(at seconds: TimeInterval) throws -> AudioRecording {
        try AudioRecording(info: AudioRecordingInfo(id: UUID(), createdAt: Date(timeIntervalSince1970: seconds), providerRawValue: "synthetic",
            providerDisplayName: "Synthetic", deviceName: "Test", source: "unified/Test", durationMilliseconds: nil,
            byteCount: 1_024, sha256: "synthetic", fileType: .caf))
    }

    private static func transcript(_ text: String, at seconds: TimeInterval, of recording: AudioRecording?, hidden: Bool = false) -> HistoryEntry {
        let entry = HistoryEntry(text: text, createdAt: Date(timeIntervalSince1970: seconds), providerDisplayName: "Synthetic",
                                 deviceName: "Test", audioRecordingID: recording?.id)
        entry.isHidden = hidden
        return entry
    }

    private func timeline(limit: Int) throws -> [UUID] {
        let context = container.mainContext
        let page = try context.fetch(HistoryPaging.newestVisible(matching: "", limit: limit))
        let start = HistoryPaging.timelineStart(of: page, hasMore: page.count == limit)
        let items = TranscriptTimeline.items(visible: page, hidden: try context.fetch(HistoryPaging.hiddenTranscripts(since: start)),
                                             recordings: try context.fetch(HistoryPaging.recordings(since: start)))
        return items.map { item in
            switch item {
            case .transcript(let entry): entry.audioRecordingID ?? entry.id
            case .untranscribed(let recording): recording.id
            }
        }
    }

    @Test func commandSearchPagesSavedTextWithoutRepeatingProjectedRecordings() async throws {
        let context = container.mainContext
        context.insert(Self.transcript("Téxt later", at: 350, of: nil))
        context.insert(Self.transcript("Text hidden", at: 450, of: nil, hidden: true))
        context.insert(Self.transcript("Text projected", at: 550, of: oldest))
        try context.save()
        let request = LibraryAgentRequest(formatVersion: 1, createdAt: .now, operation: "search", accountHash: nil,
                                          text: "text", limit: 1, offset: 1, id: nil, terms: nil)
        let reader = LibraryHistoryReader()
        let page = try await reader.page(in: container, catalog: ([], []), request: request)
        #expect(page.total == 2)
        #expect(page.rows.map(\.text) == ["text only"])
        let info = try #require(oldest.info)
        let legacy = AudioRecordingInfo(id: info.id, createdAt: info.createdAt, providerRawValue: info.providerRawValue,
            providerDisplayName: info.providerDisplayName, deviceName: info.deviceName, source: "local", durationMilliseconds: nil,
            byteCount: info.byteCount, sha256: info.sha256, fileType: .caf)
        oldest.metadata = try JSONEncoder().encode(legacy)
        try context.save()
        let changed = try await reader.page(in: container, catalog: ([], []), request: request)
        #expect(changed.total == 3)
        #expect(changed.rows.map(\.text) == ["Téxt later"])
    }

    @Test func aFullPageShowsOnlyTheUntranscribedRecordingsWithinItsDates() throws {
        #expect(try timeline(limit: 2) == [middle.id, untranscribed.id, newest.id])
    }

    @Test func theLastPageReachesEveryUntranscribedRecording() throws {
        let ids = try timeline(limit: 10)
        #expect(ids.filter { [untranscribed.id, olderUntranscribed.id].contains($0) } == [untranscribed.id, olderUntranscribed.id])
        #expect(ids.count == 6)
    }
}
