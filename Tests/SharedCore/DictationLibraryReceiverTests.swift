@testable import DictationLibrary
import Foundation
import SwiftData
import Testing

@MainActor
@Suite struct DictationLibraryReceiverTests {
    @Test func receivesRemoteAndPendingLocalCapturesAndReportsProgress() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let first = try await SyntheticCapture.publish("First", from: fixture.remote)
        let history = MumlaDataStore(directoryURL: fixture.root.appending(path: "history-a"), cloudSyncEnabled: false)
        let receiver = try fixture.receiver(projection: SharedHistoryProjection(container: history.container), account: "account-a")
        #expect(try await receiver.receive())
        #expect(try texts(in: history.container) == ["First"])
        #expect(fixture.events.values.first == .checking)
        #expect(fixture.events.values.contains(.received(captures: 1)))
        #expect(fixture.events.values.suffix(2) == [.caughtUp, .completed(changed: true)])

        _ = try await SyntheticCapture.record("Pending", in: fixture.local)
        let before = await fixture.cloud.changesCalls
        receiver.localCapturesChanged()
        try await waitForText("Pending", in: history.container)
        #expect(await fixture.cloud.changesCalls == before)
        #expect(try texts(in: history.container) == ["First", "Pending"])

        try deleteRows(of: first, in: history.container)
        #expect(try await !receiver.receive())
        #expect(try texts(in: history.container) == ["Pending"])
    }

    @Test func followingTheCloudShowsADictationNoPushAnnouncedAndStopsWithTheAccount() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let history = MumlaDataStore(directoryURL: fixture.root.appending(path: "history-a"), cloudSyncEnabled: false)
        let lease = AccountPartitionLease(ownerID: "account-a")
        let receiver = try fixture.receiver(projection: SharedHistoryProjection(container: history.container), account: "account-a")
        let following = Task {
            await MumlaDataStore.followCloud(sync: nil, receiver: receiver, lease: lease, every: .milliseconds(20))
        }
        _ = try await SyntheticCapture.publish("Unannounced", from: fixture.remote)
        try await waitForText("Unannounced", in: history.container)
        #expect(try texts(in: history.container) == ["Unannounced"])
        lease.invalidate()
        await following.value
    }

    @Test func theCursorResumesInItsStoreAndANewStoreRebuilds() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let first = try await SyntheticCapture.publish("First", from: fixture.remote)
        let partitionA = fixture.root.appending(path: "history-a")
        var history = MumlaDataStore(directoryURL: partitionA, cloudSyncEnabled: false)
        try await fixture.receiver(projection: SharedHistoryProjection(container: history.container), account: "account-a").receive()
        #expect(try await SharedHistoryProjection(container: history.container).cursor() != nil)

        try deleteRows(of: first, in: history.container)
        _ = try await SyntheticCapture.publish("Second", from: fixture.remote)
        try await fixture.receiver(projection: SharedHistoryProjection(container: history.container), account: "account-a").receive()
        #expect(try texts(in: history.container) == ["Second"])

        history = MumlaDataStore(directoryURL: fixture.root.appending(path: "rebuilt"), cloudSyncEnabled: false)
        try await fixture.receiver(projection: SharedHistoryProjection(container: history.container), account: "account-a").receive()
        #expect(try texts(in: history.container) == ["First", "Second"])

        try await SyntheticCapture.switchAccount(of: [fixture.local, fixture.remote], in: fixture.cloud, to: "account-b")
        _ = try await SyntheticCapture.publish("Other", from: fixture.remote)
        let historyB = MumlaDataStore(directoryURL: fixture.root.appending(path: "history-b"), cloudSyncEnabled: false)
        try await fixture.receiver(projection: SharedHistoryProjection(container: historyB.container), account: "account-b").receive()
        #expect(try texts(in: historyB.container) == ["Other"])
        #expect(try texts(in: history.container) == ["First", "Second"])
    }

    @Test func aConflictDoesNotAdvanceTheCursorOrReportSuccess() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let history = MumlaDataStore(directoryURL: fixture.root.appending(path: "history-a"), cloudSyncEnabled: false)
        let projection = SharedHistoryProjection(container: history.container)
        let receiver = try fixture.receiver(projection: projection, account: "account-a")
        _ = try await receiver.receive()
        let previous = try #require(try await projection.cursor())
        let id = try await SyntheticCapture.publish("Original", from: fixture.remote)
        let result = try #require(try await fixture.remote.entry(for: id)?.results.first)
        let row = HistoryEntry(id: result.id, text: "Conflicting", providerDisplayName: "test", deviceName: "test", audioRecordingID: id)
        history.container.mainContext.insert(row)
        try history.container.mainContext.save()
        await #expect(throws: AudioArchiveError.conflictingRecording) { try await receiver.receive() }
        #expect(try await projection.cursor() == previous)
        guard case .failed = fixture.events.values.last else { Issue.record("Missing failure"); return }
        try deleteRows(of: id, in: history.container)
        _ = try await receiver.receive()
        #expect(try texts(in: history.container) == ["Original"])
    }

    @Test func aStaleLeaseNeverProjects() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        _ = try await SyntheticCapture.publish("First", from: fixture.remote)
        let history = MumlaDataStore(directoryURL: fixture.root.appending(path: "history-a"), cloudSyncEnabled: false)
        let receiver = try fixture.receiver(projection: SharedHistoryProjection(container: history.container), account: "account-b")
        await #expect(throws: LibraryAgentError.accountChanged) { try await receiver.receive() }
        #expect(try texts(in: history.container).isEmpty)
    }

    @Test func requestsDuringAPassShareOneFollowUpPass() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        _ = try await SyntheticCapture.publish("First", from: fixture.remote)
        let history = MumlaDataStore(directoryURL: fixture.root.appending(path: "history-a"), cloudSyncEnabled: false)
        let receiver = try fixture.receiver(projection: SharedHistoryProjection(container: history.container), account: "account-a")
        let before = await fixture.cloud.changesCalls
        await fixture.cloud.holdChanges()
        let leading = Task { try await receiver.receive() }
        await fixture.cloud.waitUntilChangesHeld()
        let following = (0..<10).map { _ in Task { try await receiver.receive() } }
        _ = try await SyntheticCapture.publish("Late", from: fixture.remote)
        await fixture.cloud.releaseChanges()
        _ = try await leading.value
        for request in following { _ = try await request.value }
        #expect(await fixture.cloud.changesCalls == before + 2)
        #expect(try texts(in: history.container) == ["First", "Late"])
    }

    private func waitForText(_ text: String, in container: ModelContainer) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while try !texts(in: container).contains(text), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func texts(in container: ModelContainer) throws -> [String] {
        try ModelContext(container).fetch(FetchDescriptor<HistoryEntry>()).map(\.text).sorted()
    }

    private func deleteRows(of capture: UUID, in container: ModelContainer) throws {
        let context = ModelContext(container)
        for entry in try context.fetch(FetchDescriptor<HistoryEntry>()) where entry.audioRecordingID == capture { context.delete(entry) }
        for recording in try context.fetch(FetchDescriptor<AudioRecording>()) where recording.id == capture { context.delete(recording) }
        try context.save()
    }
}

@MainActor
private final class ReceivedEvents {
    var values: [LibraryReceiveEvent] = []
}

@MainActor
private struct Fixture {
    let root = URL.temporaryDirectory.appending(path: "SyntheticReceiver-\(UUID())")
    let cloud = SyntheticLibraryCloud(account: "account-a", profile: SyntheticCapture.profile())
    let local: DictationLibraryStore
    let remote: DictationLibraryStore
    let events = ReceivedEvents()

    init() async throws {
        local = try DictationLibraryStore(directory: root.appending(path: "local"), source: "local", capacityBytes: 16 * 1_024 * 1_024, cloud: cloud)
        remote = try DictationLibraryStore(directory: root.appending(path: "remote"), source: "remote", capacityBytes: 16 * 1_024 * 1_024, cloud: cloud)
        _ = try await local.refresh()
        _ = try await remote.refresh()
    }

    func receiver(projection: SharedHistoryProjection, account: String) throws -> DictationLibraryReceiver {
        let events = events
        let archive = try DictationArchive(directory: root.appending(path: "archive"), capacityBytes: 64 * 1_024 * 1_024, cloud: cloud)
        return DictationLibraryReceiver(reader: DictationArchiveReader { archive }, store: local, projection: projection, lease: AccountPartitionLease(ownerID: account),
            onEvent: { events.values.append($0) }, onFailure: { _ in })
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}
