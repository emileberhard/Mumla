import DictationLibrary
import Foundation
import SpeechKit

@MainActor
struct KeyboardCaptureAdoption {
    let dataStore: MumlaDataStore
    let retries: TranscriptionRetries

    func run() async {
        guard let inbox = KeyboardInbox.shared else { return }
        for attempt in inbox.attempts().sorted(by: { $0.startedAt < $1.startedAt }) where KeyboardInbox.isAdoptable(attempt) {
            do {
                try await adopt(attempt, from: inbox)
                try inbox.remove(attempt.id)
            } catch is CancellationError {
                return
            } catch {
                CrashReporting.capture(message: "Keyboard capture adoption failed", context: "keyboard_capture", error: error,
                                       metadata: ["attempt": attempt.id.uuidString, "state": attempt.state.rawValue])
            }
        }
    }

    private func adopt(_ attempt: KeyboardAttempt, from inbox: KeyboardInbox) async throws {
        let folder = inbox.captureFolder(attempt.id)
        if FileManager.default.fileExists(atPath: folder.path) {
            try await dataStore.importKeyboardCapture(id: attempt.id, folder: folder, archive: attempt.archive,
                                                      durationMilliseconds: attempt.durationMilliseconds)
        }
        guard dataStore.hasRecording(attempt.id) else { return }
        CrashReporting.breadcrumb("Keyboard capture adopted", category: "keyboard_capture",
                                  metadata: ["attempt": attempt.id.uuidString, "disposition": attempt.disposition?.rawValue ?? "none"])
        switch attempt.disposition {
        case .complete?:
            guard let result = attempt.result, dataStore.needsTranscript(attempt.id) else {
                if attempt.result == nil { dataStore.hideRecording(attempt.id) }
                return
            }
            if let library = dataStore.library, attempt.archive == .library {
                try await library.recordProviderOutput(result.text, captureID: attempt.id, model: result.model)
            }
            dataStore.record(text: result.text, audioRecordingID: attempt.id, unfilteredText: result.unfilteredText, createdAt: attempt.startedAt)
        case .neverDispatched?, .uncertainDispatch?, nil:
            retries.retryLater(attempt.id)
        case .canceled?:
            break
        }
    }
}
