import Foundation
import Testing

@Suite("Archived original recovery")
struct ArchivedOriginalRecoveryTests {
    @Test @MainActor
    func aSavedOriginalDecodesToTheAudioTheAccessServiceMeasures() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ArchivedOriginalRecovery-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MumlaDataStore(directoryURL: root, cloudSyncEnabled: false)
        let encoded = try await OriginalAudioWriter.encode(contentsOf: SyntheticSpeechFixture.url)
        defer { try? FileManager.default.removeItem(at: encoded.deletingLastPathComponent()) }
        let id = try await store.saveAudio(
            .file(encoded), providerRawValue: "synthetic", providerDisplayName: "Synthetic",
            source: "realtime", durationMilliseconds: nil, fileType: .caf
        )
        #expect(try store.recordingInfo(for: id).fileType == .caf)

        let original = try await store.audioFile(for: id)
        let samples = try await OriginalAudio.pcm16(from: original).count / 2

        #expect(try OriginalAudioReader(url: original).sampleCount == samples)
        let expected = SyntheticSpeechFixture.durationSeconds * Double(AccessGrant.sampleRate)
        #expect(abs(Double(samples) - expected) < 0.1 * Double(AccessGrant.sampleRate))
    }
}
