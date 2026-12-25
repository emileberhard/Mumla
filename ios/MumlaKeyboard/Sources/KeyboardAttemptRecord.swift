import Foundation
import SpeechKit

@MainActor
final class KeyboardAttemptRecord {
    private var attempt: DictationEntry
    private let inbox: DictationInbox

    init(_ attempt: DictationEntry, in inbox: DictationInbox) throws {
        self.attempt = attempt
        self.inbox = inbox
        try inbox.save(attempt)
    }

    func beat() {
        guard attempt.state == .writing else { return }
        attempt.lease.beat = ProcessInfo.processInfo.systemUptime
        save()
    }

    func cancel() {
        guard attempt.result == nil else { return }
        attempt.disposition = .canceled
        save()
    }

    func complete(with outcome: DictationOutcome, duration: Duration, sealing: Task<Bool, Never>, deliver: (String) -> Void) async {
        attempt.durationMilliseconds = Int(duration / .milliseconds(1))
        guard attempt.disposition != .canceled else {
            await settle(sealing: sealing)
            return
        }
        attempt.apply(outcome)
        if let text = outcome.text, TranscriptSoundEvents.containsSpeech(text) {
            attempt.result = .init(text: text, unfilteredText: outcome.transcript?.unfilteredText, model: outcome.model)
            save()
            deliver(text)
        }
        await settle(sealing: sealing)
    }

    func settle(sealing: Task<Bool, Never>) async {
        let hasAudio = await sealing.value
        attempt.state = .ready
        guard hasAudio else {
            try? inbox.remove(attempt.id)
            return
        }
        save()
        DarwinNotifications.post(DictationBridge.Event.captureReady)
    }

    private func save() {
        do { try inbox.save(attempt) } catch {
            CrashReporting.capture(message: "Keyboard attempt could not be saved", context: "keyboard_capture", error: error,
                                   metadata: ["attempt": attempt.id.uuidString])
        }
    }
}
