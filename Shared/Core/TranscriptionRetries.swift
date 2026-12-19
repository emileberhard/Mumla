import DictationLibrary
import Foundation
import Observation
import SpeechKit

@MainActor
@Observable
final class TranscriptionRetries {
    private(set) var transcribing: Set<UUID> = []
    @ObservationIgnored private var scheduled: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private let sleep: @MainActor (Duration) async throws -> Void
    @ObservationIgnored private let needsTranscript: @MainActor (UUID) -> Bool
    @ObservationIgnored private let attempt: @MainActor (UUID) async throws -> Void

    init(
        sleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        needsTranscript: @escaping @MainActor (UUID) -> Bool,
        attempt: @escaping @MainActor (UUID) async throws -> Void
    ) {
        self.sleep = sleep
        self.needsTranscript = needsTranscript
        self.attempt = attempt
    }

    func transcribe(_ id: UUID) async throws {
        guard transcribing.insert(id).inserted else { return }
        defer { transcribing.remove(id) }
        try await attempt(id)
    }

    func captureFailed(_ id: UUID, error: any Error) {
        guard Self.canRecover(from: error) else { return }
        retryLater(id)
    }

    func retryLater(_ id: UUID) {
        guard let delay = DictationRetrySchedule.delay(afterFailures: 1) else { return }
        schedule(id, failures: 1, after: delay, until: .now + Self.lateWake)
    }

    private nonisolated static var lateWake: TimeInterval {
        2 * Double(DictationRetrySchedule.delays.reduce(.zero, +).components.seconds)
    }

    nonisolated static func canRecover(from error: any Error) -> Bool {
        switch TranscriptionRecovery(after: error) {
        case .canceled: return false
        case .refused(let failure): return failure == .allowanceBusy || failure == .serviceUnavailable
        case .resendArchived, .keepForRetry: break
        }
        switch error {
        case AudioArchiveError.noSpeech, AudioArchiveError.invalidRecording, AudioArchiveError.corruptAudio,
             DictationLibraryError.accountUnavailable, DictationLibraryError.noAudio, DictationLibraryError.archiveDisabled,
             is AccessTranscriptionError:
            return false
        default:
            return true
        }
    }

    private func schedule(_ id: UUID, failures: Int, after delay: Duration, until deadline: Date) {
        guard scheduled[id] == nil else { return }
        scheduled[id] = Task {
            defer { scheduled[id] = nil }
            var failures = failures
            var wait = delay
            while true {
                do { try await sleep(wait) } catch { return }
                guard Date.now <= deadline, needsTranscript(id) else { return }
                if transcribing.insert(id).inserted {
                    defer { transcribing.remove(id) }
                    do {
                        try await attempt(id)
                        return
                    } catch {
                        guard Self.canRecover(from: error) else { return }
                    }
                }
                failures += 1
                guard let next = DictationRetrySchedule.delay(afterFailures: failures) else { return }
                wait = next
            }
        }
    }
}
