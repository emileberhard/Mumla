@testable import DictationLibrary
import Foundation
import SwiftData
import Testing

@MainActor
@Suite struct DictationLibraryReceiverTests {
    @Test func receivesOnlyDeltasAndReprojectsEverythingAfterACompleteResponse() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let first = try await SyntheticCapture.publish("First", from: fixture.remote)
        let history = MumlaDataStore(directoryURL: fixture.root.appending(path: "history-a"), cloudSyncEnabled: false)
        let projection = SharedHistoryProjection(container: history.container)
        let receiver = try fixture.receiver(projection: projection, account: "account-a")
        try await receiver.receive()
        #expect(fixture.delivered.latest == [first])
        #expect(try texts(in: history.container) == ["First"])

        try deleteRows(of: first, in: history.container)
        let second = try await SyntheticCapture.publish("Second", from: fixture.remote)
        try await receiver.receive()
        #expect(fixture.delivered.latest == [first, second])
        #expect(try texts(in: history.container) == ["Second"])

        try await receiver.receive()
        #expect(fixture.delivered.batches.count == 2)

        try FileManager.default.removeItem(at: fixture.catalogURL(account: "account-a"))
        try await fixture.receiver(projection: projection, account: "account-a").receive()
        #expect(fixture.delivered.latest == [first, second])
        #expect(try texts(in: history.container) == ["First", "Second"])
    }

    @Test func theCursorResumesAfterRelaunchAndBelongsToItsPartitionsStore() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let first = try await SyntheticCapture.publish("First", from: fixture.remote)
        let own = try await SyntheticCapture.publish("Own", from: fixture.local)
        let partitionA = fixture.root.appending(path: "history-a")
        let cursorA = partitionA.appending(path: "dictation-library-cursor.json")
        var history = MumlaDataStore(directoryURL: partitionA, cloudSyncEnabled: false)
        try await fixture.receiver(projection: SharedHistoryProjection(container: history.container), account: "account-a").receive()
        #expect(FileManager.default.fileExists(atPath: cursorA.path))
        #expect(try texts(in: history.container) == ["First", "Own"])

        try deleteRows(of: first, in: history.container)
        try deleteRows(of: own, in: history.container)
        let pending = try await SyntheticCapture.record("Pending", in: fixture.local)
        try await fixture.receiver(projection: SharedHistoryProjection(container: history.container), account: "account-a").receive()
        #expect(fixture.delivered.latest == [first, own, pending])
        #expect(try texts(in: history.container) == ["Pending"])

        for suffix in ["", "-shm", "-wal"] {
            try? FileManager.default.removeItem(at: partitionA.appending(path: "TranscriptionHistory.store" + suffix))
        }
        history = MumlaDataStore(directoryURL: partitionA, cloudSyncEnabled: false)
        try await fixture.receiver(projection: SharedHistoryProjection(container: history.container), account: "account-a").receive()
        #expect(try texts(in: history.container) == ["First", "Own", "Pending"])
        let savedA = try Data(contentsOf: cursorA)

        try await SyntheticCapture.switchAccount(of: [fixture.local, fixture.remote], in: fixture.cloud, to: "account-b")
        let other = try await SyntheticCapture.publish("Other", from: fixture.remote)
        let partitionB = fixture.root.appending(path: "history-b")
        let historyB = MumlaDataStore(directoryURL: partitionB, cloudSyncEnabled: false)
        try await fixture.receiver(projection: SharedHistoryProjection(container: historyB.container), account: "account-b").receive()
        #expect(fixture.delivered.latest == [other])
        #expect(try texts(in: historyB.container) == ["Other"])
        #expect(FileManager.default.fileExists(atPath: partitionB.appending(path: "dictation-library-cursor.json").path))
        #expect(try Data(contentsOf: cursorA) == savedA)
        #expect(try texts(in: history.container) == ["First", "Own", "Pending"])
    }

    @Test func requestsDuringAPassShareOneFollowUpPass() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let first = try await SyntheticCapture.publish("First", from: fixture.remote)
        let history = MumlaDataStore(directoryURL: fixture.root.appending(path: "history-a"), cloudSyncEnabled: false)
        let receiver = try fixture.receiver(projection: SharedHistoryProjection(container: history.container), account: "account-a")
        let before = await fixture.cloud.changesCalls
        await fixture.cloud.holdChanges()
        let leading = await receiver.request()
        await fixture.cloud.waitUntilChangesHeld()
        var following: [Task<Void, any Error>] = []
        for _ in 0..<10 { following.append(await receiver.request()) }
        let late = try await SyntheticCapture.publish("Late", from: fixture.remote)
        await fixture.cloud.releaseChanges()
        try await leading.value
        for request in following { try await request.value }
        #expect(await fixture.cloud.changesCalls == before + 2)
        #expect(fixture.delivered.latest == [first, late])
        #expect(try texts(in: history.container) == ["First", "Late"])
    }

    private func texts(in container: ModelContainer) throws -> Set<String> {
        Set(try ModelContext(container).fetch(FetchDescriptor<HistoryEntry>()).map(\.text))
    }

    private func deleteRows(of capture: UUID, in container: ModelContainer) throws {
        let context = ModelContext(container)
        for entry in try context.fetch(FetchDescriptor<HistoryEntry>()) where entry.audioRecordingID == capture { context.delete(entry) }
        for recording in try context.fetch(FetchDescriptor<AudioRecording>()) where recording.id == capture { context.delete(recording) }
        try context.save()
    }
}

@MainActor
private final class DeliveredEntries {
    var batches: [[DictationArchiveEntry]] = []
    var latest: Set<UUID> { Set(batches.last?.map(\.id) ?? []) }
}

@MainActor
private struct Fixture {
    let root = URL.temporaryDirectory.appending(path: "SyntheticReceiver-\(UUID())")
    let cloud = SyntheticLibraryCloud(account: "account-a", profile: SyntheticCapture.profile())
    let local: DictationLibraryStore
    let remote: DictationLibraryStore
    let delivered = DeliveredEntries()

    init() async throws {
        local = try DictationLibraryStore(directory: root.appending(path: "local"), source: "local", capacityBytes: 16 * 1_024 * 1_024, cloud: cloud)
        remote = try DictationLibraryStore(directory: root.appending(path: "remote"), source: "remote", capacityBytes: 16 * 1_024 * 1_024, cloud: cloud)
        _ = try await local.refresh()
        _ = try await remote.refresh()
    }

    func receiver(projection: SharedHistoryProjection, account: String) throws -> DictationLibraryReceiver {
        let delivered = delivered
        let archive = try DictationArchive(directory: root.appending(path: "archive"), capacityBytes: 64 * 1_024 * 1_024, cloud: cloud)
        return DictationLibraryReceiver(archive: archive, store: local, projection: projection, lease: AccountPartitionLease(ownerID: account),
            onEntries: { delivered.batches.append($0) }, onFailure: { _ in })
    }

    func catalogURL(account: String) -> URL {
        root.appending(path: "archive").appending(path: LibraryFiles.hash(Data(account.utf8))).appending(path: ArchiveCatalog.file)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}
