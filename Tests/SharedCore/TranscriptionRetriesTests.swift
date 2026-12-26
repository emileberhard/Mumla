import Foundation
import Testing

@MainActor
final class ManualClock {
    private(set) var requested: [Duration] = []
    private var sleepers: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []
    private var sleepWaiters: [CheckedContinuation<Void, Never>] = []

    func sleep(_ duration: Duration) async throws {
        let id = UUID()
        requested.append(duration)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                sleepers.append((id, continuation))
                sleepWaiters.forEach { $0.resume() }
                sleepWaiters = []
            }
        } onCancel: {
            Task { @MainActor in self.cancel(id) }
        }
    }

    private func cancel(_ id: UUID) {
        guard let index = sleepers.firstIndex(where: { $0.id == id }) else { return }
        sleepers.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    func untilSleeping(_ count: Int) async {
        while requested.count < count { await withCheckedContinuation { sleepWaiters.append($0) } }
    }

    var waiting: Int { sleepers.count }

    func advance() { sleepers.removeFirst().continuation.resume() }
}

@MainActor
private final class Passes {
    private(set) var count = 0
    private var stillWaiting: [Bool]
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []

    init(_ stillWaiting: [Bool]) { self.stillWaiting = stillWaiting }

    func run() -> Bool {
        count += 1
        let ready = waiters.filter { $0.0 <= count }
        waiters.removeAll { $0.0 <= count }
        ready.forEach { $0.1.resume() }
        return stillWaiting.isEmpty ? true : stillWaiting.removeFirst()
    }

    func until(_ target: Int) async {
        guard count < target else { return }
        await withCheckedContinuation { waiters.append((target, $0)) }
    }
}

@MainActor
@Suite("Automatic transcription retries")
struct TranscriptionRetriesTests {
    private func retries(_ clock: ManualClock, _ passes: Passes) -> TranscriptionRetries {
        TranscriptionRetries(sleep: { try await clock.sleep($0) }, pass: { passes.run() })
    }

    @Test func waitingDictationsAreRetriedOnTheScheduleAndThenEveryTenMinutes() async {
        let clock = ManualClock()
        let delays: [Duration] = [.seconds(10), .seconds(30), .seconds(60), .seconds(300), .seconds(600), .seconds(600), .seconds(600)]
        let passes = Passes(Array(repeating: true, count: delays.count) + [false])
        let retries = retries(clock, passes)
        retries.retryNow()
        for (index, delay) in delays.enumerated() {
            await clock.untilSleeping(index + 1)
            #expect(clock.requested.last == delay)
            #expect(passes.count == index + 1)
            clock.advance()
        }
        await passes.until(delays.count + 1)
    }

    @Test func aPassThatLeavesNothingWaitingEndsTheSchedule() async {
        let clock = ManualClock()
        let passes = Passes([true, false, false])
        let retries = retries(clock, passes)
        retries.retryNow()
        await clock.untilSleeping(1)
        clock.advance()
        await passes.until(2)
        await retries.retryAndWait()
        #expect(passes.count == 3)
        #expect(clock.requested == [.seconds(10)])
    }

    @Test func aNewFailureWaitsBeforeItsFirstRetry() async {
        let clock = ManualClock()
        let passes = Passes([false])
        let retries = retries(clock, passes)
        retries.retryLater()
        await clock.untilSleeping(1)
        #expect(clock.requested == [.seconds(10)])
        #expect(passes.count == 0)
        clock.advance()
        await passes.until(1)
    }

    @Test func aTriggerCutsThePauseShortAndStartsTheScheduleOver() async {
        let clock = ManualClock()
        let passes = Passes([true, true, true, false])
        let retries = retries(clock, passes)
        retries.retryNow()
        await clock.untilSleeping(1)
        clock.advance()
        await clock.untilSleeping(2)
        retries.retryNow()
        await clock.untilSleeping(3)
        #expect(passes.count == 3)
        #expect(clock.requested == [.seconds(10), .seconds(30), .seconds(10)])
        clock.advance()
        await passes.until(4)
    }

    @Test func aManualAttemptAndAnAutomaticOneNeverRunTogether() {
        let retries = retries(ManualClock(), Passes([]))
        let id = UUID()
        #expect(retries.claim(id))
        #expect(!retries.claim(id))
        #expect(retries.transcribing == [id])
        retries.release(id)
        #expect(retries.claim(id))
    }
}
