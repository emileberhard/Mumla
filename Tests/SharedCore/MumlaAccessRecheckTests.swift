import Foundation
import Testing

@MainActor
private final class CancellableSleeper {
    private(set) var requested: [Duration] = []
    private var sleepers: [(UUID, CheckedContinuation<Void, any Error>)] = []

    func sleep(_ duration: Duration) async throws {
        requested.append(duration)
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { sleepers.append((id, $0)) }
        } onCancel: {
            Task { @MainActor in self.cancel(id) }
        }
    }

    func advance() { sleepers.removeFirst().1.resume() }

    var waiting: Int { sleepers.count }

    private func cancel(_ id: UUID) {
        guard let index = sleepers.firstIndex(where: { $0.0 == id }) else { return }
        sleepers.remove(at: index).1.resume(throwing: CancellationError())
    }
}

@MainActor
@Suite("Access rechecks")
struct MumlaAccessRecheckTests {
    private static func until(_ condition: () -> Bool) async {
        while !condition() { await Task.yield() }
    }

    private static func access(_ service: StubAccessService, _ sleeper: CancellableSleeper) -> MumlaAccess {
        let store = MemoryAccessSessionStore(.init(token: "s0", expiresAt: .now + 20 * 86_400, account: FakeAccessIdentity.account, subject: FakeAccessIdentity.subject))
        return MumlaAccess(client: service.client(store: store), sleep: { try await sleeper.sleep($0) })
    }

    @Test func anUnreachableServiceIsCheckedAgainOnTheSchedule() async {
        let service = StubAccessService()
        let sleeper = CancellableSleeper()
        let access = Self.access(service, sleeper)
        await Self.until { sleeper.waiting == 1 }
        #expect(access.state == .serviceUnavailable)
        #expect(sleeper.requested == [.seconds(10)])

        sleeper.advance()
        await Self.until { sleeper.waiting == 1 && sleeper.requested.count == 2 }
        #expect(sleeper.requested.last == .seconds(30))

        service.reply("GET /v1/access", 200, StubAccessService.allowance)
        sleeper.advance()
        await Self.until { if case .available = access.state { true } else { false } }
        #expect(sleeper.waiting == 0)
    }

    @Test func aRefreshDuringTheWaitChecksAtOnceAndRestartsTheSchedule() async {
        let service = StubAccessService()
        let sleeper = CancellableSleeper()
        let access = Self.access(service, sleeper)
        await Self.until { sleeper.waiting == 1 }
        let checks = { service.requests.filter { $0.route == "GET /v1/access" }.count }
        #expect(checks() == 1)

        access.refreshInBackground()
        await Self.until { sleeper.requested.count == 2 && sleeper.waiting == 1 }
        #expect(checks() == 2)
        #expect(sleeper.requested == [.seconds(10), .seconds(10)])
        #expect(access.state == .serviceUnavailable)
    }
}
