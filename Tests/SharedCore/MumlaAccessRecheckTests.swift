import Foundation
import Testing

@MainActor
@Suite("Access rechecks")
struct MumlaAccessRecheckTests {
    private static func until(_ condition: () -> Bool) async {
        while !condition() { await Task.yield() }
    }

    private static func access(_ service: StubAccessService, _ sleeper: ManualClock) -> MumlaAccess {
        let store = MemoryAccessSessionStore(.init(token: "s0", expiresAt: .now + 20 * 86_400, account: FakeAccessIdentity.account, subject: FakeAccessIdentity.subject))
        return MumlaAccess(client: service.client(store: store), sleep: { try await sleeper.sleep($0) })
    }

    @Test func anUnreachableServiceIsCheckedAgainOnTheSchedule() async {
        let service = StubAccessService()
        let sleeper = ManualClock()
        let access = Self.access(service, sleeper)
        await sleeper.untilSleeping(1)
        #expect(access.state == .serviceUnavailable)
        #expect(sleeper.requested == [.seconds(10)])

        sleeper.advance()
        await sleeper.untilSleeping(2)
        #expect(sleeper.requested.last == .seconds(30))

        service.reply("GET /v1/access", 200, StubAccessService.allowance)
        sleeper.advance()
        await Self.until { if case .available = access.state { true } else { false } }
        #expect(sleeper.waiting == 0)
    }

    @Test func aRefreshDuringTheWaitChecksAtOnceAndRestartsTheSchedule() async {
        let service = StubAccessService()
        let sleeper = ManualClock()
        let access = Self.access(service, sleeper)
        await sleeper.untilSleeping(1)
        let checks = { service.requests.filter { $0.route == "GET /v1/access" }.count }
        #expect(checks() == 1)

        access.refreshInBackground()
        await sleeper.untilSleeping(2)
        await Self.until { sleeper.waiting == 1 }
        #expect(checks() == 2)
        #expect(sleeper.requested == [.seconds(10), .seconds(10)])
        #expect(access.state == .serviceUnavailable)

        service.reply("GET /v1/access", 200, StubAccessService.allowance)
        sleeper.advance()
        await Self.until { if case .available = access.state { true } else { false } }
    }
}
