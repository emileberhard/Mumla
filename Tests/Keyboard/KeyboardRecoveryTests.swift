import CloudKit
import DictationLibrary
import Foundation
import SpeakerRecognition
import Testing

@MainActor
@Suite("Keyboard recovery")
struct KeyboardRecoveryTests {
    @Test func anUnconfirmedLaunchKeepsTheSnapshotAndConfirmationPublishesANewOne() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try fixture.store.publish(fixture.snapshot(owner: "first", languages: ["sv"]))
        let publisher = fixture.publisher()

        publisher.follow(.unconfirmed, profile: nil)
        await publisher.publish()?.value
        #expect(fixture.store.load()?.request.languages == ["sv"])

        publisher.follow(.confirmed(owner: "first"), profile: nil)
        await fixture.until { fixture.store.load()?.request.languages == ["en"] }
    }

    @Test func aConfirmedSignOutDeletesTheSnapshotAndTheVoice() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let copied = fixture.store.directory.appending(path: "VoiceProfile.json")
        try fixture.store.publish(fixture.snapshot(owner: "first"))
        try Data("{}".utf8).write(to: copied)
        #expect(try fixture.store.directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)

        fixture.publisher().follow(.signedOut, profile: nil)

        #expect(fixture.store.load() == nil)
        #expect(!FileManager.default.fileExists(atPath: copied.path))
    }

    @Test func aSettingsChangeWithdrawsTheVoiceEvenWhenTheNextSnapshotFails() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let voice = try JSONDecoder().decode(OwnVoiceReference.self, from: Data(#"{"modelVersion":"synthetic","embedding":{"values":[1,0]}}"#.utf8))
        try fixture.store.publish(fixture.snapshot(owner: "first", ownVoice: voice))
        #expect(fixture.store.load()?.ownVoice == voice)

        KeyboardSnapshotPublisher(store: fixture.store) { _ in throw CancellationError() }.republish()

        #expect(try fixture.store.load() == fixture.snapshot(owner: "first"))
    }

    @Test func anAccountChangeDeletesTheOldSnapshotAndPublishesTheNewAccounts() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let publisher = fixture.publisher()
        publisher.follow(.confirmed(owner: "first"), profile: nil)
        await fixture.until { fixture.store.load()?.owner == "first" }

        publisher.follow(.unconfirmed, profile: nil)
        #expect(fixture.store.load() == nil)

        publisher.follow(.confirmed(owner: "second"), profile: nil)
        await fixture.until { fixture.store.load()?.owner == "second" }
    }

    @Test func aPublicationStillRunningAtSignOutLeavesNothingBehind() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let publisher = fixture.publisher()
        publisher.follow(.confirmed(owner: "first"), profile: nil)
        let running = publisher.publish()

        publisher.follow(.signedOut, profile: nil)
        await running?.value

        #expect(fixture.store.load() == nil)
    }

    @Test func aProfileThatArrivesAfterConfirmationIsPublished() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let publisher = fixture.publisher()
        publisher.follow(.confirmed(owner: "first"), profile: nil)
        await fixture.until { fixture.store.load() != nil }
        fixture.languages = ["fr"]

        publisher.follow(.confirmed(owner: "first"), profile: DictationProfile(languages: ["fr"], dictionary: []))

        await fixture.until { fixture.store.load()?.request.languages == ["fr"] }
    }

    @Test(arguments: [
        (.checking, nil, .unconfirmed),
        (.checking, "first", .confirmed(owner: "first")),
        (.serviceUnavailable, "first", .confirmed(owner: "first")),
        (.iCloudUnavailable(.couldNotDetermine), nil, .unconfirmed),
        (.iCloudUnavailable(.temporarilyUnavailable), "first", .confirmed(owner: "first")),
        (.iCloudUnavailable(.noAccount), nil, .signedOut),
        (.iCloudUnavailable(.restricted), "first", .signedOut),
    ] as [(MumlaAccess.State, String?, KeyboardAccount)])
    func onlyAConfirmedSignOutCountsAsOne(access: MumlaAccess.State, owner: String?, account: KeyboardAccount) {
        #expect(KeyboardAccount(access: access, owner: owner) == account)
    }

    @Test(arguments: [
        (.checking, nil),
        (.serviceUnavailable, .serviceUnavailable),
        (.iCloudUnavailable(.couldNotDetermine), .serviceUnavailable),
        (.iCloudUnavailable(.temporarilyUnavailable), .serviceUnavailable),
        (.iCloudUnavailable(.noAccount), .iCloudSignedOut),
        (.iCloudUnavailable(.restricted), .iCloudUnavailable),
    ] as [(MumlaAccess.State, KeyboardAccessState?)])
    func theKeyboardIsToldOnlyWhatTheAppKnows(access: MumlaAccess.State, reported: KeyboardAccessState?) {
        #expect(KeyboardAccessState(access) == reported)
    }

    @Test func eachBlockerClearsWhenItsCauseIsGone() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        #expect(fixture.blocker(session: "s0", rejected: "s0") == .sessionRejected)
        #expect(fixture.blocker(session: "s1", rejected: "s0") == .noSnapshot)

        try fixture.store.publish(fixture.snapshot(owner: "second"))
        #expect(fixture.blocker(session: "s1") == .accountChanged)

        try fixture.store.publish(fixture.snapshot(owner: "first"))
        #expect(fixture.blocker(session: "s1", neededBytes: .max) == .storage)
        #expect(fixture.blocker(session: "s1") == nil)
    }

    @Test(arguments: [
        (.success(nil), .noSession),
        (.success(StoredAccessSession(token: "s0", expiresAt: .distantPast, account: "first", subject: UUID())), .sessionExpired),
        (.failure(.unhandled(errSecInteractionNotAllowed)), .sessionUnreadable),
    ] as [(Result<StoredAccessSession?, KeychainStore.KeychainError>, DictationRoute.LaunchReason)])
    func theKeyboardSaysWhyItHasNoSession(stored: Result<StoredAccessSession?, KeychainStore.KeychainError>, reason: DictationRoute.LaunchReason) {
        #expect(throws: reason) { try KeyboardGrants.current(from: StubSessionStore(stored: stored)) }
    }

    @Test func theTextIsSavedAndDeliveredWhileTheOriginalIsStillBeingSealed() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let inbox = DictationInbox(root: fixture.root)
        let record = try Self.record(in: inbox)
        let (sealed, seal) = AsyncStream.makeStream(of: Void.self)
        let sealing = Task<Void, any Error> { for await _ in sealed {} }
        var atDelivery: DictationEntry?

        let completion = Task {
            await record.complete(with: Self.outcome("Synthetic dictation."), duration: .seconds(2), sealing: sealing) { text in
                atDelivery = inbox.entries().first
                #expect(text == "Synthetic dictation.")
            }
        }
        await fixture.until { atDelivery != nil }
        #expect(atDelivery?.state == .writing)
        #expect(atDelivery?.result?.text == "Synthetic dictation.")

        seal.finish()
        await completion.value
        #expect(inbox.entries().first?.state == .ready)
    }

    @Test func anAttemptWithoutAudioLeavesNoFileEvenAfterALateBeat() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let inbox = DictationInbox(root: fixture.root)
        let record = try Self.record(in: inbox)

        await record.complete(with: Self.outcome(nil), duration: .zero, sealing: Task { throw DictationLibraryError.noAudio }) { _ in Issue.record("Nothing was said") }
        record.beat()

        #expect(inbox.entries().isEmpty)
    }

    @Test func aDictationCanceledWhileFinishingIsNotDeliveredAndStaysCanceled() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let inbox = DictationInbox(root: fixture.root)
        let record = try Self.record(in: inbox)

        record.cancel()
        await record.complete(with: Self.outcome("Synthetic dictation."), duration: .seconds(2), sealing: Task {}) { _ in
            Issue.record("The dictation was canceled")
        }

        let entry = try #require(inbox.entries().first)
        #expect(entry.state == .ready)
        #expect(entry.disposition == .canceled)
        #expect(entry.result == nil)
    }

    @Test func cancelingAfterDeliveryKeepsTheText() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let inbox = DictationInbox(root: fixture.root)
        let record = try Self.record(in: inbox)
        await record.complete(with: Self.outcome("Synthetic dictation."), duration: .seconds(2), sealing: Task {}) { _ in }

        record.cancel()

        #expect(inbox.entries().first?.disposition == .complete)
        #expect(inbox.entries().first?.result?.text == "Synthetic dictation.")
    }

    private static func record(in inbox: DictationInbox) throws -> KeyboardAttemptRecord {
        try KeyboardAttemptRecord(.init(id: UUID(), startedAt: .now, archive: .local, owner: "first", state: .writing,
                                        lease: CaptureLease(bootSession: "boot", launch: UUID(), beat: 0)), in: inbox)
    }

    private static func outcome(_ text: String?) -> DictationOutcome {
        DictationOutcome(disposition: .complete, transcript: text.map { AccessTranscript(text: $0, voices: nil, unfilteredText: nil) },
                         model: "synthetic", failure: nil, fallbackReason: nil, timing: nil, uncertainDispatches: 0)
    }

    @Test func aSnapshotFromTheLastReleaseStillLoads() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let snapshot = try fixture.snapshot(owner: "first")
        try fixture.store.publish(snapshot)
        var stored = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: fixture.store.snapshotURL)) as? [String: Any])
        stored["account"] = "first"
        try JSONSerialization.data(withJSONObject: stored).write(to: fixture.store.snapshotURL)

        #expect(fixture.store.load() == snapshot)
    }

    @MainActor
    private final class Fixture {
        let root = FileManager.default.temporaryDirectory.appending(path: "keyboard-recovery-\(UUID().uuidString)", directoryHint: .isDirectory)
        let store: KeyboardSnapshotStore
        var languages = ["en"]

        init() throws {
            store = KeyboardSnapshotStore(directory: root.appending(path: "KeyboardDictation", directoryHint: .isDirectory))
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        func publisher() -> KeyboardSnapshotPublisher {
            KeyboardSnapshotPublisher(store: store, snapshot: { owner in
                await Task.yield()
                return try self.snapshot(owner: owner, languages: self.languages)
            })
        }

        func snapshot(owner: String, languages: [String] = ["en"], ownVoice: OwnVoiceReference? = nil) throws -> KeyboardDictationSnapshot {
            KeyboardDictationSnapshot(
                owner: owner, request: DictationRequest(languages: languages, vocabulary: ["Example"], style: .clean),
                plan: DictationPlan(unverifiedProfile: DictationProfile(languages: languages, dictionary: ["Example"]), context: .prose,
                                    capabilities: try UnifiedDictationLibrary.capabilities(style: .clean)),
                archive: .local, expectedAccount: nil, source: UnifiedDictationLibrary.source, voices: .onlyMine, ownVoice: ownVoice)
        }

        func blocker(session token: String, rejected: String? = nil, neededBytes: Int64 = 1) -> DictationRoute.LaunchReason? {
            let grants = KeyboardGrants(origin: URL(string: "https://access.test")!,
                                        session: StoredAccessSession(token: token, expiresAt: .now + 60, account: "first", subject: UUID()))
            do {
                _ = try KeyboardRequirements(grants: grants, rejectedSession: rejected, snapshots: store,
                                             inbox: DictationInbox(root: root.appending(path: "KeyboardCaptures", directoryHint: .isDirectory)),
                                             neededBytes: neededBytes)
                return nil
            } catch {
                return error
            }
        }

        func until(_ condition: () -> Bool) async {
            while !condition() { await Task.yield() }
        }

        func cleanUp() { try? FileManager.default.removeItem(at: root) }
    }
}

private struct StubSessionStore: AccessSessionStore {
    let stored: Result<StoredAccessSession?, KeychainStore.KeychainError>

    func load() throws -> StoredAccessSession? { try stored.get() }
    func save(_ session: StoredAccessSession) {}
    func delete() {}
}
