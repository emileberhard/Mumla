import Testing

@MainActor
@Suite("Single flight")
struct SingleFlightTests {
    @Test(arguments: [2, 3, 16])
    func repeatedCallersNeverRunTheWorkSideBySide(callers: Int) async throws {
        let flight = SingleFlight<Void>()
        let load = Load()

        let calling = (0..<callers).map { caller in
            Task {
                for round in 0..<20 {
                    try? await flight.value { Task { await load.run(yielding: (caller + round) % 5) } }
                }
            }
        }
        for task in calling { await task.value }

        #expect(load.mostActive == 1)
        #expect(load.runs < callers * 20)
        #expect(!flight.isRunning)
    }

    private final class Load {
        private var active = 0
        private(set) var mostActive = 0
        private(set) var runs = 0

        func run(yielding yields: Int) async {
            active += 1
            runs += 1
            mostActive = max(mostActive, active)
            for _ in 0..<yields { await Task.yield() }
            active -= 1
        }
    }

    @Test func aCanceledFlightDoesNotEndItsReplacement() async throws {
        let flight = SingleFlight<Int>()
        let (gate, open) = AsyncStream.makeStream(of: Void.self)
        let first = Task { try await flight.value { Task { try await Task.sleep(for: .seconds(3_600)); return 1 } } }
        while !flight.isRunning { await Task.yield() }

        flight.cancel()
        let second = Task { try await flight.value { Task { for await _ in gate { break }; return 2 } } }
        while !flight.isRunning { await Task.yield() }
        await #expect(throws: CancellationError.self) { try await first.value }

        #expect(flight.isRunning)
        open.yield()
        #expect(try await second.value == 2)
        #expect(!flight.isRunning)
    }
}
