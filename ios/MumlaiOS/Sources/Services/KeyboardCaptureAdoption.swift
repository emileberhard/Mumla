import DictationLibrary
import Foundation
import SpeechKit

@MainActor
struct KeyboardCaptureAdoption {
    let dataStore: MumlaDataStore
    var inbox = DictationInbox.keyboard

    func run() async -> [UUID] {
        guard let inbox, let owner = dataStore.partitionOwner else { return [] }
        var undispatched: [UUID] = []
        for attempt in inbox.entries().sorted(by: { $0.startedAt < $1.startedAt })
        where attempt.owner == owner && DictationInbox.isAdoptable(attempt) {
            do {
                if try await adopt(attempt, from: inbox) { undispatched.append(attempt.id) }
                try inbox.remove(attempt.id)
            } catch is CancellationError {
                return undispatched
            } catch DictationLibraryError.noAudio {
                try? inbox.remove(attempt.id)
            } catch {
                CrashReporting.capture(message: "Keyboard capture adoption failed", context: "keyboard_capture", error: error,
                                       metadata: ["attempt": attempt.id.uuidString, "state": attempt.state.rawValue])
            }
        }
        return undispatched
    }

    private func adopt(_ attempt: DictationEntry, from inbox: DictationInbox) async throws -> Bool {
        let folder = inbox.captureFolder(attempt.id)
        if FileManager.default.fileExists(atPath: folder.path) { _ = try await Self.seal(folder) }
        try await dataStore.importKeyboardCapture(id: attempt.id, folder: folder, archive: attempt.archive, createdAt: attempt.startedAt,
                                                  durationMilliseconds: attempt.durationMilliseconds)
        CrashReporting.breadcrumb("Keyboard capture adopted", category: "keyboard_capture",
                                  metadata: ["attempt": attempt.id.uuidString, "disposition": attempt.disposition?.rawValue ?? "none"])
        switch attempt.disposition {
        case .complete?:
            guard let result = attempt.result else {
                dataStore.hideRecording(attempt.id)
                return false
            }
            guard dataStore.needsTranscript(attempt.id) else { return false }
            if let library = dataStore.library, attempt.archive == .library {
                try await library.recordProviderOutput(result.text, captureID: attempt.id, model: result.model)
            }
            guard dataStore.record(text: result.text, audioRecordingID: attempt.id, unfilteredText: result.unfilteredText,
                                   createdAt: attempt.startedAt) != nil else { throw KeyboardAdoptionError.notRecorded }
            return false
        case .neverDispatched?:
            return true
        case .uncertainDispatch?, .canceled?, nil:
            return false
        }
    }

    @concurrent private static func seal(_ folder: URL) async throws -> URL {
        try DictationCaptureWriter.sealedOriginal(in: folder)
    }
}

private nonisolated enum KeyboardAdoptionError: Error {
    case notRecorded
}
