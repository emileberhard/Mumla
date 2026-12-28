nonisolated final class SingleFlight<Success: Sendable> {
    private var running: Task<Success, any Error>?

    var isRunning: Bool { running != nil }

    func value(starting start: () -> Task<Success, any Error>) async throws -> Success {
        let task = running ?? start()
        running = task
        defer { if running == task { running = nil } }
        return try await task.value
    }

    func cancel() {
        running?.cancel()
        running = nil
    }
}
