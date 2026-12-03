import Foundation
import Testing

@Suite("Transcript timeline")
@MainActor
struct TranscriptTimelineTests {
    private func recording(at seconds: TimeInterval, hidden: Bool = false) throws -> AudioRecording {
        let info = AudioRecordingInfo(id: UUID(), createdAt: Date(timeIntervalSince1970: seconds), providerRawValue: "synthetic",
            providerDisplayName: "Synthetic", deviceName: "Test", source: "unified/Test", durationMilliseconds: nil,
            byteCount: 1_024, sha256: "synthetic", fileType: .caf)
        let recording = try AudioRecording(info: info)
        recording.isHidden = hidden
        return recording
    }

    private func transcript(_ text: String, at seconds: TimeInterval, of recording: AudioRecording?, hidden: Bool = false) -> HistoryEntry {
        let entry = HistoryEntry(text: text, createdAt: Date(timeIntervalSince1970: seconds), providerDisplayName: "Synthetic",
                                 deviceName: "Test", audioRecordingID: recording?.id)
        entry.isHidden = hidden
        return entry
    }

    @Test func mergesUntranscribedRecordingsNewestFirstWithOneRowPerRecording() throws {
        let failed = try recording(at: 30)
        let retranscribed = try recording(at: 10)
        let older = transcript("first version", at: 11, of: retranscribed)
        let newer = transcript("second version", at: 40, of: retranscribed)
        let textOnly = transcript("legacy text", at: 20, of: nil)

        let items = TranscriptTimeline.items(visible: [newer, textOnly, older], hidden: [], recordings: [failed, retranscribed])

        #expect(items.map(\.id) == [newer.id, failed.id, textOnly.id])
    }

    @Test func deletedTranscriptsNeverComeBackAsUntranscribed() throws {
        let unified = try recording(at: 10)
        let legacy = try recording(at: 20, hidden: true)
        let hiddenTranscript = transcript("deleted", at: 11, of: unified, hidden: true)

        let items = TranscriptTimeline.items(visible: [], hidden: [hiddenTranscript], recordings: [legacy, unified])

        #expect(items.isEmpty)
    }

    @Test func groupsDaysByTheItemDate() throws {
        let calendar = Calendar(identifier: .gregorian)
        let now = Date(timeIntervalSince1970: 1_000_000)
        let today = transcript("today", at: 999_000, of: nil)
        let earlier = transcript("earlier", at: 800_000, of: nil)

        let days = TranscriptDay.grouping([today, earlier], by: \.createdAt, calendar: calendar, now: now)

        #expect(days.map(\.entries.count) == [1, 1])
        #expect(days.first?.title == String(localized: "Today"))
    }
}
