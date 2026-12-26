import CloudKit
@testable import DictationLibrary
import Foundation
import Testing

@MainActor
@Suite struct DictationPublicationTests {
    @Test func adoptionAndALateResultShareOneHoldThroughPublication() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let id = try await adoptRecording(fixture)
        await fixture.cloud.waitUntilHeld()
        _ = try await fixture.library.recordTranscript("Synthetic result", captureID: id, model: "synthetic")
        #expect(fixture.background.holds == 1)
        #expect(fixture.background.releases == 0)
        await fixture.cloud.release()
        let status = try await fixture.library.publish()
        #expect(status.pendingCaptureCount == 0)
        #expect(status.failures.isEmpty)
        #expect(fixture.background.releases == 1)
        #expect(await fixture.cloud.resultCount == 1)
    }

    @Test func aRepeatedTranscriptSavesOnceWithItsCaptureAndAudio() async throws {
        let fixture = try await fixture(resultWindow: .seconds(10))
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let id = try await adoptRecording(fixture)
        let first = try await fixture.library.recordTranscript("Synthetic result", captureID: id, model: "synthetic")
        let again = try await fixture.library.recordTranscript("Synthetic result", captureID: id, model: "synthetic")
        #expect(again.id == first.id)
        #expect(try await fixture.library.store.entry(for: id)?.results.count == 1)
        await fixture.cloud.waitUntilHeld()
        await fixture.cloud.release()
        let status = try await fixture.library.publish()
        #expect(status.pendingCaptureCount == 0)
        let writes = await fixture.cloud.writes
        #expect(writes == [[DictationLibrarySchema.chunkName(id, index: 0),
                            DictationLibrarySchema.captureName(id), DictationLibrarySchema.resultName(first.id)].sorted()])
    }

    @Test func expirationCancelsPublicationAndReleasesBackgroundTime() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        _ = try await adoptRecording(fixture)
        await fixture.cloud.waitUntilHeld()
        fixture.background.expire()
        #expect(fixture.background.releases == 1)
        await fixture.cloud.release()
        await #expect(throws: CancellationError.self) { try await fixture.library.publish() }
        let status = try await fixture.library.store.status()
        #expect(status.pendingCaptureCount == 1)
        #expect(status.failures.isEmpty)
        #expect(fixture.background.holds == 1)
        #expect(fixture.background.releases == 1)
    }

    @Test func expirationBeforeAdoptionFinishesDoesNotAdmitPublication() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        fixture.background.expireOnHold = true
        _ = try await adoptRecording(fixture)
        #expect(try await fixture.library.store.status().pendingCaptureCount == 1)
        #expect(await fixture.cloud.writes.isEmpty)
        #expect(fixture.background.holds == 1)
        #expect(fixture.background.releases == 1)
    }

    @Test func aCaptureAdoptedDuringAPassIsIncludedBeforePublishReturns() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let first = try await adoptRecording(fixture)
        await fixture.cloud.waitUntilHeld()
        let second = try await adoptRecording(fixture)
        await fixture.cloud.release()
        let status = try await fixture.library.publish()
        #expect(status.pendingCaptureCount == 0)
        let names = await fixture.cloud.captureNames
        #expect(names.count == 2)
        #expect(Set(names) == Set(["capture-\(first.uuidString)", "capture-\(second.uuidString)"]))
    }

    @Test func anOfflinePassLeavesTheCapturePendingWithoutAFailure() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await fixture.cloud.failCreates(CKError(.networkUnavailable))
        _ = try await adoptRecording(fixture)
        await #expect(throws: DictationLibraryError.cloudFailure(domain: CKErrorDomain, code: CKError.networkUnavailable.rawValue)) { try await fixture.library.publish() }
        let status = try await fixture.library.store.status()
        #expect(status.pendingCaptureCount == 1)
        #expect(status.failures.isEmpty)
    }

    private func adoptRecording(_ fixture: (root: URL, library: UnifiedDictationLibrary, cloud: PublicationCloud, background: TestDictationBackgroundExecution)) async throws -> UUID {
        let planned = try #require(try await fixture.library.capturePlan(context: .chat))
        let id = UUID()
        let folder = fixture.root.appending(path: "inbox/\(id.uuidString)", directoryHint: .isDirectory)
        let writer = try DictationCaptureWriter.detached(id: id, plan: planned.plan, source: "synthetic", expectedAccount: planned.account,
                                                         folder: folder, capacityBytes: DictationInbox.capacityBytes)
        try SyntheticCapture.appendAudio(to: writer)
        _ = try await writer.finish()
        _ = try await fixture.library.adoptCapture(id: id, folder: folder)
        return id
    }

    @Test func diagnosticsRetainTypedCodesWithoutRecordContent() {
        let sentinel = "synthetic-private-record-content"
        let cloud = DiagnosticError(DictationLibraryError.cloudFailure(domain: CKErrorDomain, code: CKError.networkUnavailable.rawValue))
        #expect(cloud.kind == "cloud_failure")
        #expect(cloud.domain == CKErrorDomain)
        #expect(cloud.code == CKError.networkUnavailable.rawValue)
        let storage = DiagnosticError(DictationLibraryError.storageFailure(domain: NSCocoaErrorDomain, code: CocoaError.fileReadNoSuchFile.rawValue))
        #expect(storage.kind == "storage_failure")
        #expect(storage.domain == NSCocoaErrorDomain)
        #expect(storage.code == CocoaError.fileReadNoSuchFile.rawValue)
        let conflict = DiagnosticError(DictationLibraryError.contentConflict(sentinel))
        #expect(conflict.kind == "content_conflict")
        #expect(!conflict.metadata.description.contains(sentinel))
    }

    private func fixture(resultWindow: Duration = .zero) async throws -> (root: URL, library: UnifiedDictationLibrary, cloud: PublicationCloud, background: TestDictationBackgroundExecution) {
        let root = URL.temporaryDirectory.appending(path: "SyntheticPublication-\(UUID())")
        var profile = DictationProfile(languages: ["en"], dictionary: [])
        profile.archiveEnabled = true
        let cloud = PublicationCloud(preferences: profile)
        let store = try DictationLibraryStore(directory: root.appending(path: "producer"), source: "synthetic", capacityBytes: 16 * 1_024 * 1_024, cloud: cloud, resultWindow: resultWindow)
        let background = TestDictationBackgroundExecution()
        let library = UnifiedDictationLibrary(store: store, rootDirectory: root, background: background, languages: { [] }, vocabulary: { [] }, transcriptStyle: { .clean }, onAccountChange: { _ in }, onCapturesChanged: {})
        await library.refresh()
        background.reset()
        return (root, library, cloud, background)
    }
}

@MainActor
final class TestDictationBackgroundExecution: DictationBackgroundExecution {
    var holds = 0
    var releases = 0
    var expireOnHold = false
    private var expiration: (@MainActor () -> Void)?
    func hold(onExpiration: @escaping @MainActor () -> Void) {
        holds += 1
        expiration = onExpiration
        if expireOnHold { onExpiration() }
    }
    func release() { releases += 1; expiration = nil }
    func expire() { expiration?() }
    func reset() { holds = 0; releases = 0 }
}

private actor PublicationCloud: LibraryCloud {
    private var continuation: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?
    private var hasHeld = false
    private(set) var resultCount = 0
    private(set) var writes: [[String]] = []
    private(set) var captureNames: [String] = []
    private var createError: CKError?
    func failCreates(_ error: CKError) { createError = error; hasHeld = true }
    func accountIdentifier() -> String? { "synthetic-account" }
    private let preferences: DictationProfile
    init(preferences: DictationProfile) { self.preferences = preferences }
    func profile() -> DictationProfile? { preferences }
    func saveProfile(_ profile: DictationProfile) {}
    func create(_ records: [CKRecord]) async throws {
        writes.append(records.map(\.recordID.recordName).sorted())
        if let createError { throw createError }
        if !hasHeld {
            hasHeld = true
            await withCheckedContinuation { continuation = $0; waiter?.resume(); waiter = nil }
        }
        try Task.checkCancellation()
        for record in records {
            if record.recordType == DictationLibrarySchema.captureRecordType { captureNames.append(record.recordID.recordName) }
            if record.recordType == DictationLibrarySchema.resultRecordType { resultCount += 1 }
        }
    }
    func waitUntilHeld() async {
        if continuation != nil { return }
        await withCheckedContinuation { waiter = $0 }
    }
    func release() { continuation?.resume(); continuation = nil }
    func missing(_ ids: [CKRecord.ID]) -> Set<CKRecord.ID> { [] }
    func records(_ ids: [CKRecord.ID], desiredKeys: [String]) -> [CKRecord.ID: CKRecord] { [:] }
    func changes(since token: Data?, desiredKeys: [String]) -> LibraryCloudPage { LibraryCloudPage(records: [], deletedCount: 0, token: Data(), moreComing: false) }
    func originalChunk(_ id: CKRecord.ID) throws -> Data { throw DictationLibraryError.invalidRecord(id.recordName) }
}
