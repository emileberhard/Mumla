@testable import DictationLibrary
import Foundation
import SwiftData
import Testing

@Suite("Legacy library duplicate inspection")
@MainActor
struct LegacyLibraryReconciliationTests {
    @Test func accountRepairsDuplicateRecordingsBeforeReconciliation() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = "synthetic"
        let capture = UUID()
        let legacy = MumlaDataStore(directoryURL: root, cloudSyncEnabled: false)
        let entry = try #require(try legacy.record(text: "Local dictation"))
        do {
            let directory = AccountPartition.directory(root: root, ownerID: owner)
            let account = MumlaDataStore(directoryURL: directory, cloudSyncEnabled: false)
            let context = account.container.mainContext
            for source in ["unified/realtime", "unified/wisprclone"] {
                let local = source == "unified/realtime"
                let info = AudioRecordingInfo(id: capture, createdAt: .now, providerRawValue: "synthetic", providerDisplayName: "Synthetic",
                    deviceName: "Device", source: source, durationMilliseconds: local ? 500 : nil,
                    byteCount: 3, sha256: AudioArchive.digest(Data([1, 2, 3])), fileType: .caf)
                let row = try AudioRecording(info: info, uploaded: !local)
                row.isHidden = local
                context.insert(row)
            }
            try context.save()
        }

        let cloud = SyntheticLibraryCloud(account: owner, profile: SyntheticCapture.profile())
        let store = MumlaDataStore(directoryURL: root, libraryBackend: DictationLibraryBackend(
            makeStore: { root in
                #expect(!Thread.isMainThread)
                return try DictationLibraryStore(directory: root.appending(path: "library"), source: "synthetic", capacityBytes: 64 * 1_024 * 1_024, cloud: cloud) },
            makeArchive: { root in
                #expect(!Thread.isMainThread)
                return try DictationArchive(directory: root.appending(path: "archive"), capacityBytes: 64 * 1_024 * 1_024, cloud: cloud)
            }
        ))
        let opened = try #require(await store.openedLibrary())
        await opened.refresh()
        _ = try await opened.archive()
        try await store.reconcileLegacyData(expectedOwnerID: owner)

        let reader = ModelContext(store.container)
        #expect(try reader.fetch(FetchDescriptor<HistoryEntry>()).map(\.id) == [entry])
        let rows = try reader.fetch(FetchDescriptor<AudioRecording>())
        #expect(rows.map(\.id) == [capture])
        #expect(rows.first?.isHidden == true)
        #expect(rows.first?.uploaded == true)
        #expect(rows.first?.info?.durationMilliseconds == 500)
    }

    @Test func aSignedInAccountsUploadedAudioLeavesDurableStorageAtLaunch() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = "synthetic"
        let bytes = Data([1, 2, 3])
        let info = AudioRecordingInfo(id: UUID(), createdAt: .now, providerRawValue: "synthetic", providerDisplayName: "Synthetic",
            deviceName: "Device", source: "batch", durationMilliseconds: 500, byteCount: bytes.count, sha256: AudioArchive.digest(bytes), fileType: .wav)
        let directory = AccountPartition.directory(root: root, ownerID: owner)
        do {
            let account = MumlaDataStore(directoryURL: directory, cloudSyncEnabled: false)
            try await account.recoverAudioArchive()
            try await account.recoverAudioArchive()
            account.container.mainContext.insert(try AudioRecording(info: info, uploaded: true))
            try account.container.mainContext.save()
        }
        try AudioArchive(directory: directory, offloadDirectory: root.appending(path: "Unused")).save(bytes, info: info)

        let cloud = SyntheticLibraryCloud(account: owner, profile: SyntheticCapture.profile())
        let store = MumlaDataStore(directoryURL: root, libraryBackend: DictationLibraryBackend(
            makeStore: { try DictationLibraryStore(directory: $0.appending(path: "library"), source: "synthetic", capacityBytes: 64 * 1_024 * 1_024, cloud: cloud) },
            makeArchive: { try DictationArchive(directory: $0.appending(path: "archive"), capacityBytes: 64 * 1_024 * 1_024, cloud: cloud) }
        ))
        await store.openedLibrary()?.refresh()
        try #require(store.partitionOwner == AccountPartition.name(ownerID: owner))
        for _ in 0..<500 where store.audioArchive.hasDurableAudio(info) { try await Task.sleep(for: .milliseconds(10)) }

        #expect(!store.audioArchive.hasDurableAudio(info))
        #expect(try await Data(contentsOf: store.audioFile(for: info.id)) == bytes)
    }

    @Test func conflictingRecordingRowsSurviveRepairAndBlockReconciliation() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let account = try ModelContainer(for: HistoryEntry.self, VocabularyEntry.self, AudioRecording.self,
            configurations: ModelConfiguration(url: root.appending(path: "account.store"), cloudKitDatabase: .none))
        let context = ModelContext(account)
        let hash = AudioArchive.digest(Data([1, 2, 3]))
        let otherHash = AudioArchive.digest(Data([3, 2, 1]))
        let shared = "unified/realtime"
        for (origin, digest, bytes) in [(shared, otherHash, 3), (shared, hash, 4), ("local", hash, 3), (shared, "", 3)] {
            let id = UUID()
            for (source, sha, count) in [(shared, hash, 3), (origin, digest, bytes)] {
                let info = AudioRecordingInfo(id: id, createdAt: .now, providerRawValue: "synthetic", providerDisplayName: "Synthetic",
                    deviceName: "Device", source: source, durationMilliseconds: nil, byteCount: count, sha256: sha, fileType: .caf)
                context.insert(try AudioRecording(info: info))
            }
        }
        try context.save()
        let before = try context.fetch(FetchDescriptor<AudioRecording>()).map(\.metadata)

        try SharedHistoryProjection.mergeDuplicateRecordingsIfNeeded(in: account)

        let reader = ModelContext(account)
        let after = try reader.fetch(FetchDescriptor<AudioRecording>()).map(\.metadata)
        #expect(after.count == before.count)
        #expect(Set(after) == Set(before))
        let source = try ModelContainer(for: HistoryEntry.self, VocabularyEntry.self, AudioRecording.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        #expect(throws: AudioArchiveError.conflictingRecording) {
            try LegacyLibraryReconciliation(source: source.mainContext, destination: reader,
                                            ownership: LegacyDataOwnership(), ownerID: "synthetic")
        }
    }

    @Test func exactDuplicatesAreSkippedAndRepeatedDictationsAreKept() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = MumlaDataStore(directoryURL: root.appendingPathComponent("source"), cloudSyncEnabled: false)
        let destination = MumlaDataStore(directoryURL: root.appendingPathComponent("destination"), cloudSyncEnabled: false)
        let existingID = UUID()
        let date = Date(timeIntervalSince1970: 100)
        destination.container.mainContext.insert(HistoryEntry(id: existingID, text: "Same idea", createdAt: date, providerDisplayName: "Provider", deviceName: "Device"))
        source.container.mainContext.insert(HistoryEntry(id: existingID, text: "Same idea", createdAt: date, providerDisplayName: "Provider", deviceName: "Device"))
        source.container.mainContext.insert(HistoryEntry(text: "Same idea", createdAt: date, providerDisplayName: "Provider", deviceName: "Device"))
        let repeatedID = UUID()
        source.container.mainContext.insert(HistoryEntry(id: repeatedID, text: "Same idea", createdAt: date.addingTimeInterval(10), providerDisplayName: "Provider", deviceName: "Device"))
        try source.container.mainContext.save()
        try destination.container.mainContext.save()
        let plan = try LegacyLibraryReconciliation(source: source.container.mainContext, destination: destination.container.mainContext, ownership: LegacyDataOwnership(), ownerID: "synthetic")
        #expect(plan.report.historyCount == 3)
        #expect(plan.report.duplicateHistoryCount == 2)
        #expect(plan.report.uniqueHistoryIDs == [repeatedID])
        #expect(plan.report.conflictingIDs.isEmpty)
        #expect(plan.history.map(\.id) == [repeatedID])
        #expect(plan.keys.count == 3)
    }

    @Test func conflictingIdentityIsNeverAcceptedAsDuplicate() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = MumlaDataStore(directoryURL: root.appendingPathComponent("source"), cloudSyncEnabled: false)
        let destination = MumlaDataStore(directoryURL: root.appendingPathComponent("destination"), cloudSyncEnabled: false)
        let id = UUID()
        for (store, text) in [(source, "First"), (destination, "Different")] {
            store.container.mainContext.insert(HistoryEntry(id: id, text: text, createdAt: Date(timeIntervalSince1970: 100), providerDisplayName: "Provider", deviceName: "Device"))
            try store.container.mainContext.save()
        }
        let plan = try LegacyLibraryReconciliation(source: source.container.mainContext, destination: destination.container.mainContext, ownership: LegacyDataOwnership(), ownerID: "synthetic")
        #expect(plan.report.conflictingIDs == ["history-" + id.uuidString])
        #expect(plan.history.isEmpty)
        #expect(plan.report.duplicateHistoryCount == 0)
    }
}
