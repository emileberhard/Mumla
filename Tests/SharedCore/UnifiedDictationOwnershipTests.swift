@testable import DictationLibrary
import Foundation
import Testing

@MainActor
@Suite struct UnifiedDictationOwnershipTests {
    @Test func aCaptureMadeBeforeVerificationIsTheAccountsPendingWorkUntilAnotherAccountIsVerified() async throws {
        let (root, cloud, store, library) = try await fixture(archiveEnabled: true)
        defer { try? FileManager.default.removeItem(at: root) }
        await store.accountStatusDidChange()
        let prepared = try #require(try await library.prepareCapture(context: .prose))
        #expect(prepared.writer != nil)
        #expect(prepared.plan.dictionary == ["Mumla"])
        #expect(try await store.ownership(ofCapture: prepared.id) == .awaitingVerification)
        try await library.validateProviderCapture(prepared.id)
        #expect(try await store.heldCaptures().isEmpty)

        try await SyntheticCapture.switchAccount(of: [store], in: cloud, to: "account-b")
        #expect(try await store.ownership(ofCapture: prepared.id) == .held)
        await #expect(throws: DictationLibraryError.accountUnavailable) { try await library.validateProviderCapture(prepared.id) }
    }

    @Test func anArchiveOffPlanMadeBeforeVerificationValidatesUntilAnotherAccountIsVerified() async throws {
        let (root, cloud, store, library) = try await fixture(archiveEnabled: false)
        defer { try? FileManager.default.removeItem(at: root) }
        await store.accountStatusDidChange()
        let prepared = try #require(try await library.prepareCapture(context: .prose))
        #expect(prepared.writer == nil)
        try await library.validateProviderCapture(prepared.id)

        try await SyntheticCapture.switchAccount(of: [store], in: cloud, to: "account-b")
        await #expect(throws: DictationLibraryError.accountChanged) { try await library.validateProviderCapture(prepared.id) }
    }

    private func fixture(archiveEnabled: Bool) async throws -> (URL, SyntheticLibraryCloud, DictationLibraryStore, UnifiedDictationLibrary) {
        let root = URL.temporaryDirectory.appending(path: "SyntheticOwnership-\(UUID())")
        let cloud = SyntheticLibraryCloud(account: "account-a", profile: SyntheticCapture.profile(archiveEnabled: archiveEnabled))
        let store = try DictationLibraryStore(directory: root.appending(path: "producer"), source: "synthetic", capacityBytes: 16 * 1_024 * 1_024, cloud: cloud)
        let library = UnifiedDictationLibrary(store: store, rootDirectory: root, background: TestDictationBackgroundExecution(), vocabulary: { ["Mumla"] },
            onAccountChange: { _ in }, onCapturesChanged: {}, onExportRequested: { throw DictationLibraryError.profileUnavailable }, onArchiveRoleChanged: {})
        await library.refresh()
        #expect(store.accountSession()?.accountIdentifier == "account-a")
        return (root, cloud, store, library)
    }
}
