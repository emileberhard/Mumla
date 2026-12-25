import Foundation
import SwiftData

struct LegacyRecordingImport {
    private nonisolated struct Recording: Decodable {
        let id: UUID
        let createdAt: Date
        let source: String
        let providerRawValue: String
        let providerDisplayName: String
        let durationMilliseconds: Int?
        let audioFileName: String
        let transcript: String?
    }

    let dataStore: MumlaDataStore

    /// Import old recovery files once. Keep the source files as a rollback copy;
    /// stable recording IDs make an interrupted migration safe to repeat.
    func run() async throws {
        let target = dataStore.legacyDataStore
        let folder = target.audioArchive.directory.deletingLastPathComponent()
            .appendingPathComponent("RecoverableRecordings")
        let metadata = folder.appendingPathComponent("recordings.json")
        let marker = folder.appendingPathComponent("audio-archive-imported")
        guard !FileManager.default.fileExists(atPath: marker.path),
              FileManager.default.fileExists(atPath: metadata.path) else { return }
        let legacy = try await Self.readLegacy(metadata)
        for recording in legacy {
            let id = try await target.saveAudio(
                .file(folder.appendingPathComponent(recording.audioFileName)),
                id: recording.id, createdAt: recording.createdAt,
                providerRawValue: recording.providerRawValue,
                providerDisplayName: recording.providerDisplayName,
                source: recording.source,
                durationMilliseconds: recording.durationMilliseconds,
                fileType: .wav
            )
            if let text = recording.transcript, !text.isEmpty {
                let linked = try target.container.mainContext.fetch(FetchDescriptor<HistoryEntry>(
                    predicate: #Predicate { $0.audioRecordingID == id }
                ))
                if linked.isEmpty {
                    guard target.record(
                        text: text, audioRecordingID: id, createdAt: recording.createdAt
                    ) != nil else { throw AudioArchiveError.transcriptNotSaved }
                }
            }
        }
        try Data().write(to: marker, options: .atomic)
    }

    @concurrent
    private static func readLegacy(_ url: URL) async throws -> [Recording] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([Recording].self, from: Data(contentsOf: url))
    }
}
