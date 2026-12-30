import AVFAudio
import CloudKit
@testable import DictationLibrary
import Foundation
import SpeechKit
import SpeakerRecognition
import Testing

@Suite("Unified dictation archive")
struct UnifiedDictationArchiveTests {
    @Test @MainActor func archivedJournalYieldsAMeasurableOriginalAndMergesResultVersions() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("UnifiedAppIntegration-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = ArchiveFixtureCloud()
        let library = try DictationLibraryStore(directory: directory, source: "synthetic-app-integration", capacityBytes: 16 * 1_024 * 1_024, cloud: cloud)
        _ = try await library.refresh()
        var profile = DictationProfile(languages: ["en", "sv"], dictionary: ["Mumla"])
        profile.archiveEnabled = true
        let plan = DictationPlan(unverifiedProfile: profile, context: .prose, capabilities: try UnifiedDictationLibrary.capabilities(style: .clean))
        let capture = try await library.beginCapture(plan: plan)
        let host = UnifiedDictationLibrary(store: library,
            makeArchive: { try DictationArchive(directory: $0.appending(path: "archive"), capacityBytes: 16 * 1_024 * 1_024, cloud: cloud) },
            rootDirectory: directory, background: TestDictationBackgroundExecution(), languages: { [] }, vocabulary: { [] }, transcriptStyle: { .clean },
            onAccountChange: { _ in }, onCapturesChanged: {})
        let writer = try OriginalAudioWriter(capture)
        let file = try AVAudioFile(forReading: SyntheticSpeechFixture.url)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        writer.write(buffer)
        _ = try await writer.finish()
        await host.refresh()
        #expect(try await host.voiceHistory().isEmpty)
        let text = "Synthetic transcript."
        let raw = DictationResultVersion(id: UUID(), captureID: capture.id, createdAt: Date(timeIntervalSince1970: 1_000), kind: .providerOutput,
            text: text, model: TranscriptionProviderType.dictationBatchResultModelID, contextWasUsed: false, parentResultID: nil, plan: plan)
        try await library.addResult(raw)
        let local = try #require(try await library.entry(for: capture.id))
        #expect(local.capture.account?.accountIdentifier == "synthetic-account")
        let original = try #require(local.originalURL)
        #expect(try OriginalAudioReader(url: original).sampleCount > 0)
        #expect(try await host.voiceHistory().count == 1)

        let retranscribed = DictationResultVersion(id: UUID(), captureID: capture.id, createdAt: raw.createdAt + 1, kind: .providerOutput,
            text: text, model: TranscriptionProviderType.dictationBatchResultModelID, contextWasUsed: false, parentResultID: nil, plan: plan)
        let merged = try DictationLibraryReceiver.merge(
            local: local,
            remote: DictationArchiveEntry(capture: local.capture, results: [retranscribed], originalURL: nil, published: true)
        )
        #expect(merged.results.map(\.id) == [raw.id, retranscribed.id])
        #expect(merged.originalURL == original)
        #expect(merged.published)
    }
}

private actor ArchiveFixtureCloud: LibraryCloud {
    func accountIdentifier() -> String? { "synthetic-account" }
    func profile() -> DictationProfile? { nil }
    func saveProfile(_ profile: DictationProfile) throws { throw DictationLibraryError.profileUnavailable }
    func create(_ records: [CKRecord]) throws { throw DictationLibraryError.heldCapture(UUID()) }
    func missing(_ ids: [CKRecord.ID]) -> Set<CKRecord.ID> { Set(ids) }
    func records(_ ids: [CKRecord.ID], desiredKeys: [String]) -> [CKRecord.ID: CKRecord] { [:] }
    func changes(since token: Data?, desiredKeys: [String]) -> LibraryCloudPage { LibraryCloudPage(records: [], deletedCount: 0, token: Data(), moreComing: false) }
    func originalChunk(_ id: CKRecord.ID) throws -> Data { throw DictationLibraryError.invalidRecord(id.recordName) }
}
