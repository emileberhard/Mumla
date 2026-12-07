import AVFAudio
import CloudKit
@testable import DictationLibrary
import Foundation
import SpeechKit
import Testing

@Suite("Unified dictation archive")
struct UnifiedDictationArchiveTests {
    @Test @MainActor func archivedJournalYieldsAMeasurableWAVAndMergesResultVersions() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("UnifiedAppIntegration-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = try DictationLibraryStore(directory: directory, source: "synthetic-app-integration", capacityBytes: 16 * 1_024 * 1_024, cloud: ArchiveFixtureCloud())
        _ = try await library.refresh()
        var profile = DictationProfile(languages: ["en", "sv"], dictionary: ["Mumla"])
        profile.archiveEnabled = true
        let plan = DictationPlan(unverifiedProfile: profile, context: .prose, capabilities: try UnifiedDictationLibrary.capabilities(style: .clean))
        let capture = try await library.beginCapture(plan: plan)
        let host = UnifiedDictationLibrary(store: library, rootDirectory: directory, background: TestDictationBackgroundExecution(), languages: { [] }, vocabulary: { [] }, transcriptStyle: { .clean },
            onAccountChange: { _ in }, onCapturesChanged: {})
        let writer = try OriginalAudioWriter(dictation: .init(id: capture.id, plan: plan, writer: capture, library: host))
        let file = try AVAudioFile(forReading: SyntheticSpeechFixture.url)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        writer.write(buffer)
        _ = try await writer.finishArchived()
        _ = try await host.publish()
        let local = try #require(try await library.entries().first { $0.id == capture.id })
        #expect(local.capture.account?.accountIdentifier == "synthetic-account")
        let original = try #require(local.originalURL)
        let wav = try await OriginalAudio.providerWAV(from: original, fileType: .caf)
        #expect(PCM16WAVHeader.sampleCount(of: wav, sampleRate: AccessGrant.sampleRate) != nil)
        let text = "Synthetic transcript."
        let raw = DictationResultVersion(id: UUID(), captureID: capture.id, createdAt: .now, kind: .providerOutput,
            text: text, model: TranscriptionProviderType.dictation.batchResultModelID, contextWasUsed: false, parentResultID: nil, plan: plan)
        try await library.addResult(raw)
        let retranscribed = DictationResultVersion(id: UUID(), captureID: capture.id, createdAt: .now, kind: .providerOutput,
            text: text, model: TranscriptionProviderType.dictation.batchResultModelID, contextWasUsed: false, parentResultID: nil, plan: plan)
        try await library.addResult(retranscribed)
        let sealed = local.capture
        let merged = try DictationLibraryReceiver.merge(
            local: DictationArchiveEntry(capture: sealed, results: [raw], originalURL: original, published: false),
            remote: DictationArchiveEntry(capture: sealed, results: [raw, retranscribed], originalURL: nil, published: true)
        )
        #expect(Set(merged.results.map(\.id)) == [raw.id, retranscribed.id])
        #expect(merged.originalURL == original)
        #expect(merged.published)
    }
}

private actor ArchiveFixtureCloud: LibraryCloud {
    func accountIdentifier() -> String? { "synthetic-account" }
    func profile() -> DictationProfile? { nil }
    func saveProfile(_ profile: DictationProfile) throws { throw DictationLibraryError.profileUnavailable }
    func create(_ record: CKRecord) throws { throw DictationLibraryError.heldCapture(UUID()) }
    func missing(_ ids: [CKRecord.ID]) -> Set<CKRecord.ID> { Set(ids) }
    func records(_ ids: [CKRecord.ID], desiredKeys: [String]) -> [CKRecord.ID: CKRecord] { [:] }
    func changes(since token: Data?, desiredKeys: [String]) -> LibraryCloudPage { LibraryCloudPage(records: [], deletedCount: 0, token: Data(), moreComing: false) }
    func originalChunk(_ id: CKRecord.ID) throws -> Data { throw DictationLibraryError.invalidRecord(id.recordName) }
}
