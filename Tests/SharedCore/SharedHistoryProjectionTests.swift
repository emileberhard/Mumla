import DictationLibrary
import Foundation
import SwiftData
import Testing

@Suite("Shared dictations in normal History")
@MainActor
struct SharedHistoryProjectionTests {
    private let lease = AccountPartitionLease(ownerID: "synthetic")

    @Test func remoteResultAppearsWithAudioWithoutCloudOutboxAndSurvivesRestart() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let capture = UUID()
        let selected = Self.result(capture, "Synthetic shared history", role: .selected)
        let update = Self.update(capture, results: [selected], audio: Self.audio(confirmed: true))
        try await fixture.projection.apply([update], lease: lease)
        try await SharedHistoryProjection(container: fixture.store.container).apply([update], lease: lease)
        let reader = ModelContext(fixture.store.container)
        let history = try reader.fetch(FetchDescriptor<HistoryEntry>())
        #expect(history.map(\.id) == [selected.id])
        #expect(history.first?.isShared == true)
        #expect(history.first?.deviceName == "RemoteCoder")
        let audio = try #require(reader.fetch(FetchDescriptor<AudioRecording>()).first)
        #expect(audio.id == capture)
        #expect(audio.info?.source == "unified/RemoteCoder")
        #expect(audio.info?.fileType == .caf)
        #expect(audio.uploaded)
        #expect(try reader.fetchCount(FetchDescriptor<HistorySyncChange>()) == 0)
        #expect(try reader.fetchCount(FetchDescriptor<AudioSyncChange>()) == 0)
    }

    @Test func interruptedRecordingKeepsItsLocalStartWhenTheArchiveArrivesFirst() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let id = UUID()
        let bytes = Data([1, 2, 3])
        let original = fixture.root.appending(path: "original.caf")
        try bytes.write(to: original)
        let audio = SharedAudio(byteCount: Int64(bytes.count), sha256: AudioArchive.digest(bytes), confirmed: true)
        let update = Self.update(id, source: "Mumla", results: [], audio: audio)
        try await fixture.projection.apply([update], lease: lease)
        let entry = DictationEntry(id: id, startedAt: Date(timeIntervalSince1970: 1_000.006), archive: .library,
                                   owner: lease.ownerID, state: .ready, lease: .current(launch: UUID()))
        try await fixture.projection.insertLocal(entry, original: original, deviceName: "Test", source: "keyboard", lease: lease)
        try await fixture.projection.apply([update], lease: lease)

        let rows = try ModelContext(fixture.store.container).fetch(FetchDescriptor<AudioRecording>())
        #expect(rows.map(\.id) == [id])
        let recording = try #require(rows.first)
        #expect(recording.createdAt == entry.startedAt)
        #expect(recording.info?.createdAt == entry.startedAt)
        #expect(recording.uploaded)
    }

    @Test func deliveryDiagnosticsExcludeUnknownAndHiddenRecordings() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let visible = UUID()
        let hidden = UUID()
        let ids: Set<UUID> = [visible, hidden, UUID()]
        let updates = [visible, hidden].map { id in
            Self.update(id, results: [Self.result(id, "Synthetic", role: .selected)], audio: Self.audio(confirmed: true))
        }
        try await fixture.projection.apply(updates, lease: lease)
        try await fixture.projection.hide(captureIDs: [hidden], entryIDs: [], lease: lease)
        #expect(try await fixture.projection.visibleRecordingIDs(in: ids) == [visible])
    }

    @Test func equalTimestampsAndSameTextSiblingsStayDistinctRows() throws {
        let capture = UUID()
        let at = Date(timeIntervalSince1970: 2_000)
        let first = Self.result(capture, "Same words", role: .selected, at: at)
        let second = Self.result(capture, "Same words", role: .retranscription, at: at)
        #expect(Set(SharedDictation.select([first, second], source: "Mumla").rows.map(\.id)) == [first.id, second.id])
    }

    @Test(arguments: [("Mumla", false), ("Mumla", true), ("RemoteCoder", false)])
    func unfilteredTextAppearsOnlyAlongsideItsChildInEitherOrder(source: String, childFirst: Bool) async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let capture = UUID()
        let parent = Self.result(capture, "Everyone talking", role: .unfiltered)
        try await fixture.projection.apply([Self.update(capture, source: source, results: [parent], audio: nil)], lease: lease)
        #expect(try fixture.visibleTexts() == [])
        let child = Self.result(capture, "Only me", role: .selected, parent: parent.id)
        let pair = childFirst ? [child, parent] : [parent, child]
        try await fixture.projection.apply([Self.update(capture, source: source, results: pair, audio: nil)], lease: lease)
        let rows = try ModelContext(fixture.store.container).fetch(FetchDescriptor<HistoryEntry>())
        #expect(rows.map(\.id) == [child.id])
        #expect(rows.map(\.text) == ["Only me"])
        #expect(rows.first?.unfilteredText == "Everyone talking")
    }

    @Test func legacyVoicePairsAreRecognizedOnlyFromTheVoiceSource() {
        let capture = UUID()
        let parent = Self.result(capture, "Everyone talking", role: .unmarked)
        let child = Self.result(capture, "Only me", role: .unmarked, parent: parent.id)
        #expect(SharedDictation.select([parent, child], source: "RemoteCoder").rows == [child])
        #expect(Set(SharedDictation.select([parent, child], source: "Mumla").rows.map(\.id)) == [parent.id, child.id])
        let unknown = SharedDictation.select([parent, child], source: nil)
        #expect(unknown.rows.isEmpty)
        #expect(unknown.withheld == [parent.id, child.id])
    }

    @Test func textArrivesBeforeAudioAndTheRecentCopyUpgradesWithoutDuplicates() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let capture = UUID()
        let selected = Self.result(capture, "Fast words", role: .selected)
        try await fixture.projection.apply([Self.update(capture, results: [selected], audio: nil, complete: false)], lease: lease)
        #expect(try fixture.visibleTexts() == ["Fast words"])
        #expect(try ModelContext(fixture.store.container).fetchCount(FetchDescriptor<AudioRecording>()) == 0)
        try await fixture.projection.apply([Self.update(capture, results: [selected], audio: Self.audio(confirmed: false), complete: false)], lease: lease)
        try await fixture.projection.apply([Self.update(capture, results: [selected], audio: Self.audio(confirmed: true))], lease: lease)
        let reader = ModelContext(fixture.store.container)
        #expect(try reader.fetchCount(FetchDescriptor<HistoryEntry>()) == 1)
        let recordings = try reader.fetch(FetchDescriptor<AudioRecording>())
        #expect(recordings.map(\.id) == [capture])
        #expect(recordings.first?.uploaded == true)
        try await fixture.projection.apply([Self.update(capture, results: [selected], audio: Self.audio(confirmed: false), complete: false)], lease: lease)
        #expect(try ModelContext(fixture.store.container).fetch(FetchDescriptor<AudioRecording>()).first?.uploaded == true)
    }

    @Test func deletingBeforeAudioStaysHiddenThroughLateAudioAndVoicePairButNotRetranscription() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let capture = UUID()
        let unfiltered = Self.result(capture, "Everyone talking", role: .unfiltered)
        let selected = Self.result(capture, "Fast words", role: .selected, parent: unfiltered.id)
        try await fixture.projection.apply([Self.update(capture, results: [selected], audio: nil, complete: false)], lease: lease)
        try await fixture.projection.hide(captureIDs: [capture], entryIDs: [selected.id], lease: lease)
        try await fixture.projection.apply([Self.update(capture, results: [unfiltered, selected], audio: Self.audio(confirmed: true))], lease: lease)
        #expect(try fixture.visibleTexts() == [])
        #expect(try ModelContext(fixture.store.container).fetch(FetchDescriptor<AudioRecording>()).map(\.isHidden) == [true])
        let again = Self.result(capture, "Transcribed again", role: .retranscription)
        try await fixture.projection.apply([Self.update(capture, results: [unfiltered, selected, again], audio: Self.audio(confirmed: true))], lease: lease)
        #expect(try fixture.visibleTexts() == ["Transcribed again"])
    }

    @Test func clearingKeepsSharedRowsOutOfTheLegacyOutbox() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let capture = UUID()
        try await fixture.projection.apply([Self.update(capture, results: [Self.result(capture, "Shared", role: .selected)], audio: nil)], lease: lease)
        fixture.store.clear()
        try await fixture.projection.hideAll(lease: lease)
        let reader = ModelContext(fixture.store.container)
        #expect(try reader.fetchCount(FetchDescriptor<HistorySyncChange>()) == 0)
        #expect(try reader.fetch(FetchDescriptor<HistoryEntry>()).map(\.isHidden) == [true])
        let entry = try #require(reader.fetch(FetchDescriptor<HistoryEntry>()).first)
        #expect(MumlaDataStore.isShared(entry, unifiedRecordingIDs: []))
    }

    @Test func aConflictingCaptureIsIsolatedFromTheRestOfTheBatch() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let conflicting = UUID()
        let result = Self.result(conflicting, "Original", role: .selected)
        try await fixture.projection.apply([Self.update(conflicting, results: [result], audio: nil)], lease: lease)
        let changed = SharedResult(id: result.id, captureID: conflicting, createdAt: result.createdAt, text: "Rewritten",
                                   model: result.model, parentResultID: nil, role: .selected, failed: false)
        let other = UUID()
        let report = try await fixture.projection.apply([
            Self.update(conflicting, results: [changed], audio: nil),
            Self.update(other, results: [Self.result(other, "Other", role: .selected)], audio: nil),
        ], lease: lease)
        #expect(report.conflicts == [conflicting])
        #expect(try fixture.visibleTexts() == ["Original", "Other"])
    }

    @Test func silentCaptureHidesItsRecordingButAFailedOneStays() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let silent = UUID()
        let failed = UUID()
        let pending = UUID()
        try await fixture.projection.apply([
            Self.update(silent, results: [Self.result(silent, " ", role: .selected)], audio: Self.audio(confirmed: true)),
            Self.update(failed, results: [Self.result(failed, "", role: .selected, failed: true)], audio: Self.audio(confirmed: true)),
            Self.update(pending, results: [], audio: Self.audio(confirmed: true)),
        ], lease: lease)
        let reader = ModelContext(fixture.store.container)
        #expect(try reader.fetchCount(FetchDescriptor<HistoryEntry>()) == 0)
        let hidden = Dictionary(uniqueKeysWithValues: try reader.fetch(FetchDescriptor<AudioRecording>()).map { ($0.id, $0.isHidden) })
        #expect(hidden == [silent: true, failed: false, pending: false])
    }

    @Test func invalidatedAccountCannotProject() async throws {
        let fixture = Fixture()
        defer { fixture.remove() }
        let lease = AccountPartitionLease(ownerID: "synthetic")
        let pending = lease
        lease.invalidate()
        lease.invalidate()
        let capture = UUID()
        await #expect(throws: LibraryAgentError.accountChanged) {
            try await fixture.projection.apply([Self.update(capture, results: [Self.result(capture, "Late", role: .selected)], audio: nil)], lease: pending)
        }
        #expect(try fixture.visibleTexts() == [])
    }

    private static func result(_ capture: UUID, _ text: String, role: SharedResult.Role, parent: UUID? = nil,
                               at: Date = Date(timeIntervalSince1970: 1_001), failed: Bool = false) -> SharedResult {
        SharedResult(id: UUID(), captureID: capture, createdAt: at, text: text, model: "synthetic", parentResultID: parent, role: role, failed: failed)
    }

    private static func audio(confirmed: Bool) -> SharedAudio {
        SharedAudio(byteCount: 100, sha256: String(repeating: "a", count: 64), confirmed: confirmed)
    }

    private static func update(_ capture: UUID, source: String = "RemoteCoder", results: [SharedResult], audio: SharedAudio?,
                               complete: Bool = true) -> SharedCaptureUpdate {
        SharedCaptureUpdate(capture: SharedCapture(id: capture, source: source, startedAt: Date(timeIntervalSince1970: 1_000), model: "synthetic", audio: audio),
                            captureID: capture, results: results, complete: complete)
    }
}

@MainActor
private struct Fixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store: MumlaDataStore
    let projection: SharedHistoryProjection

    init() {
        store = MumlaDataStore(directoryURL: root, cloudSyncEnabled: false)
        projection = SharedHistoryProjection(container: store.container)
    }

    func visibleTexts() throws -> [String] {
        try ModelContext(store.container).fetch(FetchDescriptor<HistoryEntry>(predicate: #Predicate { !$0.isHidden })).map(\.text).sorted()
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}
