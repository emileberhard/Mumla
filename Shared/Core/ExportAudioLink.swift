import SwiftUI
import UniformTypeIdentifiers

struct ExportAudioLink: View {
    let recordingID: UUID
    let dataStore: MumlaDataStore

    var body: some View {
        ShareLink(
            item: ArchivedAudioFile(recordingID: recordingID, dataStore: dataStore),
            preview: SharePreview("Recording")
        ) { Label("Export Audio", systemImage: "waveform") }
    }
}

nonisolated struct ArchivedAudioFile: Transferable {
    let recordingID: UUID
    let dataStore: MumlaDataStore

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .audio) { file in
            SentTransferredFile(try await file.dataStore.audioFile(for: file.recordingID))
        }
    }
}
