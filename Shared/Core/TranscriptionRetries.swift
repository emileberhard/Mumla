import DictationLibrary
import Foundation
import Observation
import SpeechKit

@MainActor
@Observable
final class TranscriptionRetries {
    private(set) var transcribing: Set<UUID> = []
    @ObservationIgnored private let sleep: @MainActor (Duration) async throws -> Void
    @ObservationIgnored private let pass: @MainActor () async -> Bool
    @ObservationIgnored private var next: Duration?
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var pause: Task<Void, any Error>?
    @ObservationIgnored private var waiters: [CheckedContinuation<Void, Never>] = []

    init(
        sleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        pass: @escaping @MainActor () async -> Bool
    ) {
        self.sleep = sleep
        self.pass = pass
    }

    func claim(_ id: UUID) -> Bool {
        transcribing.insert(id).inserted
    }

    func release(_ id: UUID) {
        transcribing.remove(id)
    }

    func retryNow() {
        failures = 0
        schedule(.zero)
    }

    func retryLater() {
        guard next != .zero else { return }
        failures = 1
        schedule(Self.delay(afterFailures: failures))
    }

    func retryAndWait() async {
        await withCheckedContinuation { waiter in
            waiters.append(waiter)
            retryNow()
        }
    }

    nonisolated static func delay(afterFailures failures: Int) -> Duration {
        DictationRetrySchedule.delay(afterFailures: failures) ?? .seconds(600)
    }

    private func schedule(_ delay: Duration) {
        next = delay
        pause?.cancel()
        guard loop == nil else { return }
        loop = Task {
            while let delay = next {
                next = nil
                guard await waited(delay) else { continue }
                let stillWaiting = await pass()
                guard next != .zero else { continue }
                if stillWaiting, next == nil {
                    failures += 1
                    next = Self.delay(afterFailures: failures)
                }
                let finished = waiters
                waiters = []
                finished.forEach { $0.resume() }
            }
            loop = nil
        }
    }

    private func waited(_ delay: Duration) async -> Bool {
        guard delay > .zero else { return true }
        let pause = Task { try await sleep(delay) }
        self.pause = pause
        defer { self.pause = nil }
        do { try await pause.value } catch { return false }
        return next != .zero
    }
}
