import CloudKit
import Foundation
import SQLite3
import SwiftData
import Testing

@Suite("Mumla data store")
@MainActor
final class MumlaDataStoreTests {
    private let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    private func makeStore() -> MumlaDataStore {
        MumlaDataStore(directoryURL: directory, cloudSyncEnabled: false)
    }

    private func entries(in store: MumlaDataStore) throws -> [HistoryEntry] {
        try store.container.mainContext.fetch(FetchDescriptor<HistoryEntry>())
    }

    private func pendingChanges(in store: MumlaDataStore) throws -> [HistorySyncChange] {
        try store.container.mainContext.fetch(FetchDescriptor<HistorySyncChange>())
    }

    private func vocabularyEntries(
        in store: MumlaDataStore,
        includingDeleted: Bool = false
    ) throws -> [VocabularyEntry] {
        let entries = try store.container.mainContext.fetch(FetchDescriptor<VocabularyEntry>(
            sortBy: [SortDescriptor(\.createdAt), SortDescriptor(\.id)]
        ))
        return includingDeleted ? entries : entries.filter { !$0.isTombstone }
    }

    private func vocabularyChanges(in store: MumlaDataStore) throws -> [VocabularySyncChange] {
        try store.container.mainContext.fetch(FetchDescriptor<VocabularySyncChange>())
    }

    @Test func keepsUnlimitedHistory() throws {
        let store = makeStore()
        for index in 1...105 {
            try store.record(text: "entry \(index)")
        }

        #expect(try entries(in: store).count == 105)
    }

    @Test func returnsLimitedRecentHistoryTexts() throws {
        let store = makeStore()
        for index in [4, 7, 1, 2, 6, 3, 5] {
            try store.record(text: "entry \(index)", createdAt: Date(timeIntervalSince1970: TimeInterval(index)))
        }
        try insertHiddenEntry(in: store)

        #expect(store.recentHistoryTexts(limit: 5) == [
            "entry 7", "entry 6", "entry 5", "entry 4", "entry 3",
        ])
        #expect(store.recentHistoryTexts(limit: 0).isEmpty)
    }

    @Test func skipsEmptyAndWhitespaceOnlyText() throws {
        let store = makeStore()
        try store.record(text: "")
        try store.record(text: "  \n\t ")

        #expect(try entries(in: store).isEmpty)
    }

    @Test func additiveVocabularySchemaMigratesExistingHistoryStore() throws {
        let storeURL = directory.appendingPathComponent("TranscriptionHistory.store")
        let historyID = UUID()

        do {
            let legacyContainer = try ModelContainer(
                for: HistoryEntry.self, HistorySyncChange.self,
                configurations: ModelConfiguration(url: storeURL, cloudKitDatabase: .none)
            )
            legacyContainer.mainContext.autosaveEnabled = false
            legacyContainer.mainContext.insert(HistoryEntry(
                id: historyID,
                text: "before vocabulary schema",
                providerDisplayName: "Provider",
                deviceName: "Device"
            ))
            try legacyContainer.mainContext.save()
        }

        let migrated = makeStore()
        #expect(try entries(in: migrated).map(\.id) == [historyID])
        migrated.addVocabularyTerm("after migration")
        #expect(migrated.vocabularyTerms == ["after migration"])
    }

    @Test func vocabularyMigrationReplaysZoneExactlyOnce() throws {
        let tokenURL = directory.appendingPathComponent("history-cloud-poll-token.data")
        let markerURL = directory.appendingPathComponent("vocabulary-cloud-zone-replayed-v3")
        try Data("old token".utf8).write(to: tokenURL)

        #expect(try AppCloudSyncMigration.prepareVocabularyZoneReplayIfNeeded(
            pollingTokenURL: tokenURL,
            markerURL: markerURL
        ))
        #expect(!FileManager.default.fileExists(atPath: tokenURL.path))
        #expect(FileManager.default.fileExists(atPath: markerURL.path))

        try Data("new token".utf8).write(to: tokenURL)
        #expect(try !AppCloudSyncMigration.prepareVocabularyZoneReplayIfNeeded(
            pollingTokenURL: tokenURL,
            markerURL: markerURL
        ))
        #expect(FileManager.default.fileExists(atPath: tokenURL.path))
    }

    @Test func deleteRemovesOnlyThatEntry() throws {
        let store = makeStore()
        let kept = try #require(try store.record(text: "keep me"))
        let deleted = try #require(try store.record(text: "delete me"))

        let target = try #require(try entries(in: store).first { $0.text == "delete me" })
        store.delete(target)

        #expect(try entries(in: store).map(\.text) == ["keep me"])
        let reloaded = makeStore()
        #expect(try entries(in: reloaded).map(\.text) == ["keep me"])
        let changes = try pendingChanges(in: reloaded)
        #expect(changes.filter { $0.kind == .delete }.map(\.entryID) == [deleted])
        #expect(changes.filter { $0.kind == .save }.map(\.entryID) == [kept])
    }

    @Test func deleteAllVersionsRemovesEveryTranscriptOfThatRecording() throws {
        let store = makeStore()
        let recording = UUID()
        try store.record(text: "keep me", audioRecordingID: UUID())
        try store.record(text: "first version", audioRecordingID: recording)
        try store.record(text: "second version", audioRecordingID: recording)

        let newest = try #require(try entries(in: store).first { $0.text == "second version" })
        store.deleteAllVersions(of: newest)

        #expect(try entries(in: store).map(\.text) == ["keep me"])
        let reloaded = makeStore()
        #expect(try entries(in: reloaded).map(\.text) == ["keep me"])
        #expect(try pendingChanges(in: reloaded).filter { $0.kind == .delete }.count == 2)
    }

    private func insertRecording(in store: MumlaDataStore, source: String = "batch") throws -> UUID {
        let info = AudioRecordingInfo(id: UUID(), createdAt: .now, providerRawValue: "synthetic", providerDisplayName: "Synthetic",
            deviceName: "Test", source: source, durationMilliseconds: 1_000, byteCount: 1_024, sha256: "synthetic", fileType: .caf)
        store.container.mainContext.insert(try AudioRecording(info: info))
        try store.container.mainContext.save()
        return info.id
    }

    private func hiddenRecordingIDs(in store: MumlaDataStore) throws -> Set<UUID> {
        Set(try ModelContext(store.container).fetch(FetchDescriptor<AudioRecording>(predicate: #Predicate { $0.isHidden })).map(\.id))
    }

    @Test func deletingTranscriptsHidesTheirRecordingsButKeepsThemAndLeavesSharedOnesToTheProjection() throws {
        let store = makeStore()
        let deleted = try insertRecording(in: store)
        _ = try insertRecording(in: store, source: "unified/Test")
        let hidden = try insertRecording(in: store)
        let cleared = try insertRecording(in: store)
        try store.record(text: "delete me", audioRecordingID: deleted)
        store.deleteAllVersions(of: try #require(try entries(in: store).first))
        #expect(try hiddenRecordingIDs(in: store) == [deleted])

        store.hideRecording(hidden)
        #expect(try hiddenRecordingIDs(in: store) == [deleted, hidden])
        store.clear()

        #expect(try hiddenRecordingIDs(in: makeStore()) == [deleted, hidden, cleared])
        #expect(try store.container.mainContext.fetchCount(FetchDescriptor<AudioRecording>()) == 4)
    }

    private func insertHiddenEntry(in store: MumlaDataStore) throws {
        let hidden = HistoryEntry(text: "Hidden smorgasbord at the cafe", providerDisplayName: "Synthetic", deviceName: "Test")
        hidden.isHidden = true
        store.container.mainContext.insert(hidden)
        try store.container.mainContext.save()
    }

    @Test func searchMatchesIgnoringCaseAndDiacriticsAndSkipsHiddenEntries() throws {
        let store = makeStore()
        try store.record(text: "Smörgåsbord at the Café")
        try store.record(text: "Something else")
        try insertHiddenEntry(in: store)

        let matches = try ModelContext(store.container).fetch(FetchDescriptor(predicate: HistoryEntry.visible(matching: "SMORGASBORD at the cafe")))

        #expect(matches.map(\.text) == ["Smörgåsbord at the Café"])
    }

    @Test func historyStatsCountVisibleTranscriptsOffTheMainActor() async throws {
        let store = makeStore()
        try store.record(text: "one two three")
        try store.record(text: "four five")
        try insertHiddenEntry(in: store)

        let stats = try #require(await store.historyStats())

        #expect(stats.entryCount == 2)
        #expect(stats.wordCount == 5)
    }

    @Test func transcriptAndPendingSavePersistTogether() throws {
        let id = try #require(try makeStore().record(text: "Välkommen"))
        let reopened = makeStore()
        let persisted = try entries(in: reopened)
        #expect(persisted.count == 1)
        let entry = try #require(persisted.first)
        #expect(entry.id == id)
        #expect(entry.text == "Välkommen")
        #expect(!entry.deviceName.isEmpty)
        let changes = try pendingChanges(in: reopened)
        let change = try #require(changes.first)
        #expect(changes.count == 1)
        #expect(change.entryID == entry.id)
        #expect(change.kind == .save)
        #expect(entry.providerDisplayName == "Microsoft MAI-Transcribe-2.5")
    }

    @Test func clearEmptiesHistoryAndPersists() throws {
        let store = makeStore()
        try store.record(text: "something")
        try store.record(text: "something else")
        store.clear()

        #expect(try entries(in: store).isEmpty)
        let reloaded = makeStore()
        #expect(try entries(in: reloaded).isEmpty)
        let changes = try pendingChanges(in: reloaded)
        #expect(changes.count == 2)
        #expect(changes.allSatisfy { $0.kind == .delete })
    }

    @Test func cloudRecordRoundTripsEncryptedHistoryFields() throws {
        let value = HistoryCloudRecord(
            id: UUID(),
            text: "hello från Lund",
            createdAt: Date(timeIntervalSince1970: 1_788_000_000),
            providerDisplayName: "Provider",
            deviceName: "Device",
            audioRecordingID: nil
        )

        let record = HistoryCloudSchema.makeRecord(from: value)
        #expect(record.encryptedValues["text"] as? String == value.text)
        let decoded = try #require(HistoryCloudSchema.value(from: record))
        #expect(decoded.id == value.id)
        #expect(decoded.text == value.text)
        #expect(decoded.createdAt == value.createdAt)
        #expect(decoded.providerDisplayName == value.providerDisplayName)
        #expect(decoded.deviceName == value.deviceName)
    }

    // MARK: - Vocabulary

    @Test func vocabularyNormalizationCollapsesWhitespaceAndUsesStableCaseInsensitiveIDs() throws {
        #expect(VocabularyTerm.displayText(from: "  Mumla\n  Pro  ") == "Mumla Pro")
        #expect(VocabularyTerm.normalizedText(from: "  Mumla\n  Pro  ") == "mumla pro")
        #expect(VocabularyTerm.identifier(for: "MUMLA") == VocabularyTerm.identifier(for: "mumla"))
        #expect(VocabularyTerm.identifier(for: "Cafe\u{301}") == VocabularyTerm.identifier(for: "Café"))
        #expect(VocabularyTerm.identifier(for: "  \n ") == nil)
    }

    @Test func vocabularyDeduplicatesAndPreservesCreationOrder() throws {
        let store = makeStore()
        let firstDate = Date(timeIntervalSince1970: 100)
        let secondDate = Date(timeIntervalSince1970: 200)

        store.addVocabularyTerm("Mumla", now: firstDate)
        store.addVocabularyTerm("Lund", now: secondDate)
        store.addVocabularyTerm("mumla", now: secondDate)

        let entries = try vocabularyEntries(in: store)
        #expect(entries.map(\.text) == ["Mumla", "Lund"])
        #expect(store.vocabularyTerms == ["Mumla", "Lund"])
        #expect(try vocabularyChanges(in: store).count == 2)
    }

    @Test func vocabularyEditUsesTombstoneWhenIdentityChanges() throws {
        let store = makeStore()
        let entry = try #require(store.addVocabularyTerm("old term", now: Date(timeIntervalSince1970: 100)))

        store.updateVocabularyTerm(entry, to: "new   term", now: Date(timeIntervalSince1970: 200))

        #expect(store.vocabularyTerms == ["new term"])
        let allEntries = try vocabularyEntries(in: store, includingDeleted: true)
        #expect(allEntries.count == 2)
        #expect(allEntries.first { $0.text == "old term" }?.isTombstone == true)
        #expect(allEntries.first { $0.text == "new term" }?.isTombstone == false)
        #expect(Set(try vocabularyChanges(in: store).map(\.entryID)) == Set(allEntries.map(\.id)))
    }

    @Test func vocabularyDeletePersistsTombstoneAndOutbox() throws {
        let store = makeStore()
        let entry = try #require(store.addVocabularyTerm("delete me"))
        let id = entry.id

        store.removeVocabularyTerm(entry)

        #expect(store.vocabularyTerms.isEmpty)
        let reloaded = makeStore()
        let tombstone = try #require(try vocabularyEntries(in: reloaded, includingDeleted: true).first)
        #expect(tombstone.id == id)
        #expect(tombstone.isTombstone)
        #expect(try vocabularyChanges(in: reloaded).map(\.entryID) == [id])
    }

    @Test func batchVocabularyChangesReportOnlyWhatChangedAndQueueIt() throws {
        let store = makeStore()

        #expect(try store.addVocabularyTerms(["Mumla", "lund", "LUND", "Skåne"]) == ["Mumla", "lund", "Skåne"])
        #expect(try store.addVocabularyTerms(["Mumla", "Lund"]) == ["Lund"])
        #expect(try store.removeVocabularyTerms(["mumla", "missing"]) == ["mumla"])
        #expect(Set(store.vocabularyTerms) == ["Lund", "Skåne"])
        #expect(try vocabularyChanges(in: store).count == 3)

        #expect(try store.addVocabularyTerms(["MUMLA"]) == ["MUMLA"])
        #expect(try vocabularyEntries(in: store, includingDeleted: true).count == 3)
    }

    @Test func legacyVocabularyUnionDoesNotResurrectTombstones() throws {
        let store = makeStore()
        store.importLegacyVocabulary(["Mac only\nShared", "iPhone only\nshared"])

        #expect(store.vocabularyTerms == ["Mac only", "Shared", "iPhone only"])
        let shared = try #require(try vocabularyEntries(in: store).first { $0.text == "Shared" })
        store.removeVocabularyTerm(shared)
        store.importLegacyVocabulary(["Shared"])

        #expect(store.vocabularyTerms == ["Mac only", "iPhone only"])
    }

    @Test func replacingVocabularyRetainsUnchangedCreationOrder() throws {
        let store = makeStore()
        store.addVocabularyTerm("first", now: Date(timeIntervalSince1970: 100))
        store.addVocabularyTerm("second", now: Date(timeIntervalSince1970: 200))

        store.replaceVocabulary(with: ["second", "third", "SECOND"], now: Date(timeIntervalSince1970: 300))

        #expect(store.vocabularyTerms == ["second", "third"])
        let first = try #require(try vocabularyEntries(in: store, includingDeleted: true).first { $0.text == "first" })
        #expect(first.isTombstone)
    }

    nonisolated enum VocabularyEdit: CaseIterable {
        case add, addSeveral, rename, remove, replace, importLegacy, refuse
    }

    @Test(arguments: VocabularyEdit.allCases)
    func aDictionaryEditThatCannotBeQueuedForSyncLeavesNothingForTheNextSave(edit: VocabularyEdit) throws {
        let store = makeStore()
        let kept = try #require(store.addVocabularyTerm("kept"))

        try withoutTable("ZVOCABULARYSYNCCHANGE") {
            switch edit {
            case .add: store.addVocabularyTerm("half done")
            case .addSeveral: _ = try? store.addVocabularyTerms(["half done"])
            case .rename: store.updateVocabularyTerm(kept, to: "half done")
            case .remove: store.removeVocabularyTerm(kept)
            case .replace: store.replaceVocabulary(with: ["half done"])
            case .importLegacy: store.importLegacyVocabulary(["half done"])
            case .refuse: store.refuseVocabularyTerm("half done")
            }
        }
        try store.record(text: "a later save")

        let saved = try vocabularyEntries(in: makeStore(), includingDeleted: true)
        #expect(saved.map(\.text) == ["kept"])
        #expect(saved.map(\.isTombstone) == [false])
    }

    @Test func aTranscriptTheDatabaseRefusesIsAnErrorAndLeavesNothingForTheNextSave() throws {
        let store = makeStore()

        try withoutTable("ZHISTORYENTRY") {
            #expect(throws: AudioArchiveError.transcriptNotSaved) { try store.record(text: "refused") }
        }
        try store.record(text: "a later save")

        #expect(try entries(in: makeStore()).map(\.text) == ["a later save"])
        #expect(try pendingChanges(in: store).count == 1)
    }

    private func withoutTable(_ table: String, _ body: () throws -> Void) throws {
        try execute("ALTER TABLE \(table) RENAME TO \(table)_MISSING")
        try body()
        try execute("ALTER TABLE \(table)_MISSING RENAME TO \(table)")
    }

    private func execute(_ statement: String) throws {
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        try #require(sqlite3_open(directory.appendingPathComponent("TranscriptionHistory.store").path, &database) == SQLITE_OK)
        try #require(sqlite3_exec(database, statement, nil, nil, nil) == SQLITE_OK)
    }

    @Test func vocabularyCloudRecordRoundTripsEncryptedFields() throws {
        let value = VocabularyCloudRecord(
            id: try #require(VocabularyTerm.identifier(for: "Mumla")),
            text: "Mumla",
            normalizedText: "mumla",
            createdAt: Date(timeIntervalSince1970: 100),
            modifiedAt: Date(timeIntervalSince1970: 200),
            isDeleted: true,
            systemFields: nil
        )

        let record = VocabularyCloudSchema.makeRecord(from: value)
        #expect(record.encryptedValues["text"] as? String == value.text)
        #expect(record.encryptedValues["normalizedText"] as? String == value.normalizedText)
        let decoded = try #require(VocabularyCloudSchema.value(from: record))
        #expect(decoded.id == value.id)
        #expect(decoded.text == value.text)
        #expect(decoded.normalizedText == value.normalizedText)
        #expect(decoded.createdAt == value.createdAt)
        #expect(decoded.modifiedAt == value.modifiedAt)
        #expect(decoded.isDeleted == value.isDeleted)
        #expect(decoded.systemFields?.isEmpty == false)
    }

    @Test func vocabularyConflictResolutionIsLastWriterWinsWithRemoteTieBreak() {
        let older = Date(timeIntervalSince1970: 100)
        let newer = Date(timeIntervalSince1970: 200)

        #expect(VocabularyConflictResolution.resolve(localModifiedAt: newer, remoteModifiedAt: older) == .keepLocal)
        #expect(VocabularyConflictResolution.resolve(localModifiedAt: older, remoteModifiedAt: newer) == .acceptRemote)
        #expect(VocabularyConflictResolution.resolve(localModifiedAt: newer, remoteModifiedAt: newer) == .acceptRemote)
    }

    // MARK: - Legacy JSON import

    private let legacyID = UUID()

    private func writeLegacyJSON(in directory: URL) throws {
        let json = """
        [{"id":"\(legacyID.uuidString)","text":"legacy transcript","createdAt":"2026-07-01T10:00:00Z","providerDisplayName":"ElevenLabs Scribe v2"}]
        """
        try json.write(
            to: directory.appendingPathComponent("transcription-history.json"),
            atomically: true,
            encoding: .utf8
        )
    }

    @Test func importsLegacyJSONOnceAndKeepsFile() throws {
        try writeLegacyJSON(in: directory)

        let store = makeStore()
        let imported = try entries(in: store)
        #expect(imported.map(\.id) == [legacyID])
        #expect(imported.first?.text == "legacy transcript")

        // The JSON stays on disk as a rollback backup for downgrades.
        let legacyURL = directory.appendingPathComponent("transcription-history.json")
        #expect(FileManager.default.fileExists(atPath: legacyURL.path))

        // A second launch must not duplicate the imported entries.
        let relaunched = makeStore()
        #expect(try entries(in: relaunched).map(\.id) == [legacyID])

        relaunched.clear()
        #expect(try entries(in: makeStore()).isEmpty)
    }

}
