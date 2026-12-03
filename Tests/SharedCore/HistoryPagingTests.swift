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

    init() throws {
        container = try ModelContainer(for: HistoryEntry.self, AudioRecording.self,
                                       configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        oldest = try Self.recording(at: 100)
        middle = try Self.recording(at: 200)
        newest = try Self.recording(at: 300)
        for recording in [oldest, middle, newest] { context.insert(recording) }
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

    private func latestTranscripts(limit: Int) throws -> (page: [UUID], texts: [UUID: String]) {
        let context = container.mainContext
        let page = try context.fetch(HistoryPaging.newestRecordings(limit: limit))
        let history = try context.fetch(HistoryPaging.transcripts(of: page, limit: limit))
        return (page.map(\.id), HistoryPaging.latestTranscripts(history))
    }

    @Test func aFullPageWindowsTranscriptsToItsOldestRecording() throws {
        let (page, texts) = try latestTranscripts(limit: 2)

        #expect(page == [newest.id, middle.id])
        #expect(texts == [newest.id: "newest", middle.id: "middle again"])
    }

    @Test func theLastPageReachesEveryTranscript() throws {
        let (page, texts) = try latestTranscripts(limit: 5)

        #expect(page == [newest.id, middle.id, oldest.id])
        #expect(texts == [newest.id: "newest", middle.id: "middle again", oldest.id: "oldest"])
    }
}
