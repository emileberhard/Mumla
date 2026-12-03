import CloudKit
import DictationLibrary
import Foundation
import SpeechKit
import Testing

@MainActor
private final class ManualClock {
    private(set) var requested: [Duration] = []
    private var sleepers: [CheckedContinuation<Void, any Error>] = []
    private var sleepWaiters: [CheckedContinuation<Void, Never>] = []

    func sleep(_ duration: Duration) async throws {
        requested.append(duration)
        try await withCheckedThrowingContinuation { continuation in
            sleepers.append(continuation)
            sleepWaiters.forEach { $0.resume() }
            sleepWaiters = []
        }
    }

    func untilSleeping(_ count: Int) async {
        while requested.count < count { await withCheckedContinuation { sleepWaiters.append($0) } }
    }

    func advance() { sleepers.removeFirst().resume() }
}

@MainActor
private final class Attempts {
    private(set) var count = 0
    private var outcomes: [(any Error)?]
    private var holds = false
    private var held: [CheckedContinuation<Void, Never>] = []
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []

    init(_ outcomes: [(any Error)?]) { self.outcomes = outcomes }

    func hold() { holds = true }

    func release() {
        holds = false
        held.forEach { $0.resume() }
        held = []
    }

    func run(_ id: UUID) async throws {
        count += 1
        let ready = waiters.filter { $0.0 <= count }
        waiters.removeAll { $0.0 <= count }
        ready.forEach { $0.1.resume() }
        if holds { await withCheckedContinuation { held.append($0) } }
        if let error = outcomes.isEmpty ? URLError(.notConnectedToInternet) : outcomes.removeFirst() { throw error }
    }

    func until(_ target: Int) async {
        guard count < target else { return }
        await withCheckedContinuation { waiters.append((target, $0)) }
    }
}

@MainActor
@Suite("Automatic transcription retries")
struct TranscriptionRetriesTests {
    private let id = UUID()

    private func retries(_ clock: ManualClock, _ attempts: Attempts, needsTranscript: Bool = true) -> TranscriptionRetries {
        TranscriptionRetries(sleep: { try await clock.sleep($0) }, needsTranscript: { _ in needsTranscript }, attempt: { try await attempts.run($0) })
    }

    @Test func aFailedCaptureRetriesOnTheScheduleAndGivesUpAfterTheLastDelay() async {
        let clock = ManualClock()
        let attempts = Attempts([])
        let retries = retries(clock, attempts)
        retries.captureFailed(id, error: URLError(.timedOut))
        for (index, delay) in [Duration.seconds(10), .seconds(30), .seconds(60), .seconds(300), .seconds(600)].enumerated() {
            await clock.untilSleeping(index + 1)
            #expect(clock.requested.last == delay)
            clock.advance()
            await attempts.until(index + 1)
        }
        await Task.yield()
        #expect(attempts.count == 5)
        #expect(clock.requested == DictationRetrySchedule.delays)
        #expect(retries.transcribing.isEmpty)
    }

    @Test func aSuccessfulRetryEndsTheSchedule() async {
        let clock = ManualClock()
        let attempts = Attempts([URLError(.timedOut), nil])
        let retries = retries(clock, attempts)
        retries.captureFailed(id, error: AccessStreamFailure.refused(status: 502))
        await clock.untilSleeping(1)
        clock.advance()
        await clock.untilSleeping(2)
        clock.advance()
        await attempts.until(2)
        await Task.yield()
        #expect(clock.requested == [.seconds(10), .seconds(30)])
    }

    @Test(arguments: [
        AudioArchiveError.noSpeech, AccessFailure.allowanceExhausted, AccessFailure.iCloudUnavailable(.noAccount),
        DictationLibraryError.accountUnavailable, DictationLibraryError.noAudio, AccessTranscriptionError.recordingTooLong,
        RealtimeDictationError.connectionFailed(AccessFailure.allowanceExhausted), CancellationError(),
    ] as [any Error & Sendable])
    func failuresARetryCannotFixAreNeverRetried(error: any Error & Sendable) async {
        #expect(!TranscriptionRetries.canRecover(from: error))
        let clock = ManualClock()
        let attempts = Attempts([error])
        let retries = retries(clock, attempts)
        retries.captureFailed(id, error: error)
        await Task.yield()
        #expect(clock.requested.isEmpty)

        retries.captureFailed(id, error: URLError(.timedOut))
        await clock.untilSleeping(1)
        clock.advance()
        await attempts.until(1)
        await Task.yield()
        #expect(clock.requested == [.seconds(10)])
    }

    @Test(arguments: [URLError(.notConnectedToInternet), AccessFailure.allowanceBusy, AccessFailure.serviceUnavailable,
                      AccessStreamFailure.refused(status: 503)] as [any Error & Sendable])
    func transientFailuresAreRetried(error: any Error & Sendable) {
        #expect(TranscriptionRetries.canRecover(from: error))
    }

    @Test func aManualAttemptAndAnAutomaticOneNeverRunTogether() async throws {
        let clock = ManualClock()
        let attempts = Attempts([nil])
        attempts.hold()
        let retries = retries(clock, attempts)
        let manual = Task { try await retries.transcribe(id) }
        await attempts.until(1)
        #expect(retries.transcribing == [id])
        try await retries.transcribe(id)

        retries.captureFailed(id, error: URLError(.timedOut))
        await clock.untilSleeping(1)
        clock.advance()
        await clock.untilSleeping(2)
        #expect(attempts.count == 1)

        attempts.release()
        try await manual.value
        #expect(retries.transcribing.isEmpty)
    }

    @Test func aRecordingThatNoLongerNeedsATranscriptIsLeftAlone() async {
        let clock = ManualClock()
        let attempts = Attempts([])
        let retries = retries(clock, attempts, needsTranscript: false)
        retries.captureFailed(id, error: URLError(.timedOut))
        await clock.untilSleeping(1)
        clock.advance()
        await Task.yield()
        #expect(attempts.count == 0)
        #expect(clock.requested.count == 1)
    }
}
