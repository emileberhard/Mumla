import Foundation
import Testing

@Suite("Keyboard command authentication")
struct DictationCommandTests {
    @Test(arguments: [DictationBridge.Command.start, .stop, .cancel])
    func consumesEachNewRecordOnce(command: DictationBridge.Command) {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let now = Date(timeIntervalSince1970: 1_000)

        let missingRecord = DictationBridge.consumeCommand(command, defaults: fixture.defaults, now: now)
        #expect(missingRecord == nil)
        DictationBridge.writeCommand(command, attempt: UUID(), documentIdentifier: nil, defaults: fixture.defaults, now: now)
        let firstDelivery = DictationBridge.consumeCommand(command, defaults: fixture.defaults, now: now.addingTimeInterval(4))
        #expect(firstDelivery != nil)
        let repeatedDelivery = DictationBridge.consumeCommand(command, defaults: fixture.defaults, now: now.addingTimeInterval(4))
        #expect(repeatedDelivery == nil)

        DictationBridge.writeCommand(command, attempt: UUID(), documentIdentifier: nil, defaults: fixture.defaults, now: now)
        let newRecord = DictationBridge.consumeCommand(command, defaults: fixture.defaults, now: now.addingTimeInterval(4))
        #expect(newRecord != nil)
    }

    @Test func aConsumedRecordStaysConsumedAfterTheAppRelaunches() {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let now = Date(timeIntervalSince1970: 1_000)

        DictationBridge.writeCommand(.start, attempt: UUID(), documentIdentifier: nil, defaults: fixture.defaults, now: now)
        let firstLaunch = DictationBridge.consumeCommand(.start, defaults: fixture.defaults, now: now.addingTimeInterval(1))
        #expect(firstLaunch != nil)
        let relaunchedDefaults = UserDefaults(suiteName: fixture.suite)!
        let replayAfterRelaunch = DictationBridge.consumeCommand(.start, defaults: relaunchedDefaults, now: now.addingTimeInterval(2))
        #expect(replayAfterRelaunch == nil)
    }

    @Test(arguments: [-1.0, 5.0, 60.0])
    func rejectsRecordsOutsideTheFreshnessWindow(age: TimeInterval) {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let writtenAt = Date(timeIntervalSince1970: 1_000)

        DictationBridge.writeCommand(.start, attempt: UUID(), documentIdentifier: nil, defaults: fixture.defaults, now: writtenAt)

        let outsideWindow = DictationBridge.consumeCommand(.start, defaults: fixture.defaults, now: writtenAt.addingTimeInterval(age))
        #expect(outsideWindow == nil)
    }

    @Test func backToBackStartAndStopRemainIndependentlyConsumable() {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let now = Date(timeIntervalSince1970: 1_000)

        DictationBridge.writeCommand(.start, attempt: UUID(), documentIdentifier: nil, defaults: fixture.defaults, now: now)
        DictationBridge.writeCommand(.stop, attempt: UUID(), documentIdentifier: nil, defaults: fixture.defaults, now: now.addingTimeInterval(0.1))

        let start = DictationBridge.consumeCommand(.start, defaults: fixture.defaults, now: now.addingTimeInterval(1))
        #expect(start != nil)
        let stop = DictationBridge.consumeCommand(.stop, defaults: fixture.defaults, now: now.addingTimeInterval(1))
        #expect(stop != nil)
        let repeatedStart = DictationBridge.consumeCommand(.start, defaults: fixture.defaults, now: now.addingTimeInterval(1))
        #expect(repeatedStart == nil)
        let repeatedStop = DictationBridge.consumeCommand(.stop, defaults: fixture.defaults, now: now.addingTimeInterval(1))
        #expect(repeatedStop == nil)
    }

    @Test func aStartCarriesItsAttemptAndDocument() throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let now = Date(timeIntervalSince1970: 1_000)
        let document = UUID()
        let attempt = UUID()

        DictationBridge.writeCommand(.start, attempt: attempt, documentIdentifier: document, defaults: fixture.defaults, now: now)
        let start = try #require(DictationBridge.consumeCommand(.start, defaults: fixture.defaults, now: now.addingTimeInterval(1)))

        #expect(start.id == attempt)
        #expect(start.documentIdentifier == document)
        #expect(start.createdAt == now)
        #expect(fixture.defaults.string(forKey: "dictation.command.start.consumed") == start.id.uuidString)
    }

    private struct Fixture {
        let suite = "test.Mumla.commands.\(UUID().uuidString)"
        let defaults: UserDefaults

        init() {
            defaults = UserDefaults(suiteName: suite)!
        }

        func cleanUp() {
            defaults.removePersistentDomain(forName: suite)
        }
    }
}
