import Foundation
import Testing

@Suite("Keyboard dictation routing")
struct KeyboardDictationRoutingTests {
    @Test(arguments: [
        (nil, false, false, .keyboard),
        (nil, true, true, .app),
        (.noSnapshot, true, false, .app),
        (.noSnapshot, false, false, .launch(.noSnapshot)),
        (.microphone, false, true, .launch(.microphone)),
    ] as [(DictationRoute.LaunchReason?, Bool, Bool, DictationRoute)])
    func routeFollowsTheBlockerAndTheAppsState(blocker: DictationRoute.LaunchReason?, appIsLive: Bool, appInForeground: Bool,
                                               route: DictationRoute) {
        #expect(DictationRoute.resolve(blocker: blocker, appIsLive: appIsLive, appInForeground: appInForeground) == route)
    }

    @Test func aCaptureFromAnotherLaunchIsAbandonedOnlyOnceItsBeatIsStale() {
        let lease = CaptureLease(bootSession: "boot", launch: UUID(), beat: 100)

        #expect(!lease.isAbandoned(by: lease.launch, bootSession: "boot", uptime: 1_000))
        #expect(!lease.isAbandoned(by: UUID(), bootSession: "boot", uptime: 100 + CaptureLease.staleBeat))
        #expect(lease.isAbandoned(by: UUID(), bootSession: "boot", uptime: 101 + CaptureLease.staleBeat))
    }

    @Test(arguments: [("boot", "boot", false), ("boot", "other", true), (nil, "boot", false), ("boot", nil, false)] as [(String?, String?, Bool)])
    func onlyTwoKnownDifferentBootsCountAsAReboot(recorded: String?, current: String?, rebooted: Bool) {
        let lease = CaptureLease(bootSession: recorded, launch: UUID(), beat: 100)

        #expect(lease.isFromEarlierBoot(than: current) == rebooted)
        #expect(lease.isAbandoned(by: UUID(), bootSession: current, uptime: 0) == rebooted)
    }

    @Test func onlyARequestedLaunchCanBeClaimedAndStartedOnce() throws {
        let attempts = try Self.attempts()
        defer { try? FileManager.default.removeItem(at: attempts.root) }
        let id = UUID()

        #expect(attempts.claim(id) == nil)
        #expect(attempts.newestClaimed() == nil)
        try attempts.request(LaunchAttempt(id: id, documentIdentifier: nil, createdAt: .now))
        #expect(attempts.claim(id)?.id == id)
        #expect(attempts.claim(id) == nil)
        #expect(attempts.newestClaimed()?.id == id)
        #expect(attempts.start(id)?.id == id)
        #expect(attempts.start(id) == nil)
        #expect(attempts.claim(id) == nil)
        #expect(attempts.newestClaimed() == nil)
    }

    @Test func startingTheNewestLaunchDoesNotBringBackAnOlderOne() throws {
        let attempts = try Self.attempts()
        defer { try? FileManager.default.removeItem(at: attempts.root) }
        let now = Date(timeIntervalSince1970: 1_000)
        let first = LaunchAttempt(id: UUID(), documentIdentifier: UUID(), createdAt: now - 1)
        let retry = LaunchAttempt(id: UUID(), documentIdentifier: UUID(), createdAt: now)
        for request in [first, retry] {
            try attempts.request(request)
            #expect(attempts.claim(request.id, now: now) == request)
        }

        let newest = try #require(attempts.newestClaimed(now: now))
        #expect(attempts.start(newest.id, now: now) == retry)
        #expect(attempts.newestClaimed(now: now) == nil)
        #expect(attempts.start(first.id, now: now) == nil)
    }

    @Test(arguments: [-1.0, LaunchAttempts.claimWindow])
    func aRequestedLaunchKeepsItsDocumentAndOnlyStartsWithinTheClaimWindow(age: TimeInterval) throws {
        let attempts = try Self.attempts()
        defer { try? FileManager.default.removeItem(at: attempts.root) }
        let document = UUID()
        let requested = LaunchAttempt(id: UUID(), documentIdentifier: document, createdAt: Date(timeIntervalSince1970: 1_000))
        try attempts.request(requested)

        #expect(attempts.claim(requested.id, now: requested.createdAt)?.documentIdentifier == document)
        let now = requested.createdAt.addingTimeInterval(age)
        #expect(attempts.newestClaimed(now: now) == nil)
        #expect(attempts.start(requested.id, now: now) == nil)
    }

    private static func attempts() throws -> LaunchAttempts {
        let root = FileManager.default.temporaryDirectory.appending(path: "launch-attempts-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return LaunchAttempts(root: root)
    }
}
