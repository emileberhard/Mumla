import DictationLibrary
import Foundation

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

    func reserveResend(after sent: Int) throws {
        try attempt.reserveSend(after: sent, in: inbox)
    }

    func cancel() {
        guard attempt.result == nil else { return }
        attempt.disposition = .canceled
        save()
    }

    func complete(with outcome: DictationOutcome, duration: Duration, sealing: Task<Void, any Error>, deliver: (String) -> Void) async {
        attempt.durationMilliseconds = Int(duration / .milliseconds(1))
        guard attempt.disposition != .canceled else {
            await settle(sealing: sealing)
            return
        }
        attempt.apply(outcome)
        if let result = attempt.result, save() { deliver(result.text) }
        await settle(sealing: sealing)
    }

    func settle(sealing: Task<Void, any Error>) async {
        do { try await sealing.value } catch DictationLibraryError.noAudio where attempt.result == nil {
            attempt.state = .ready
            try? inbox.remove(attempt.id)
            return
        } catch {
            if error is IncompleteLibraryCapture, attempt.disposition != .canceled, attempt.result == nil { attempt.disposition = .incomplete }
            CrashReporting.capture(message: "Keyboard original could not be sealed", context: "keyboard_capture", error: error,
                                   metadata: ["attempt": attempt.id.uuidString])
        }
        attempt.state = .ready
        save()
        DarwinNotifications.post(DictationBridge.Event.captureReady)
    }

    @discardableResult private func save() -> Bool {
        do { try inbox.save(attempt); return true } catch {
            CrashReporting.capture(message: "Keyboard attempt could not be saved", context: "keyboard_capture", error: error,
                                   metadata: ["attempt": attempt.id.uuidString])
            return false
        }
    }
}
