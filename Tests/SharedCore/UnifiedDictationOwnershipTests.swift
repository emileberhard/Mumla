@testable import DictationLibrary
import Foundation
import Testing

@MainActor
@Suite struct UnifiedDictationOwnershipTests {
    @Test func aRecordingPlannedForOneAccountIsHeldWhenAnotherIsVerified() async throws {
        let (root, cloud, store, library) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await store.accountStatusDidChange()
        let planned = try #require(try await library.capturePlan(context: .prose))
        #expect(planned.plan.dictionary == ["Mumla"])
        let id = UUID()
        let folder = root.appending(path: "inbox/\(id.uuidString)", directoryHint: .isDirectory)
        let writer = try DictationCaptureWriter.detached(id: id, plan: planned.plan, source: "synthetic", expectedAccount: planned.account,
                                                         folder: folder, capacityBytes: DictationInbox.capacityBytes)
        try SyntheticCapture.appendAudio(to: writer)
        _ = try await writer.finish()

        try await SyntheticCapture.switchAccount(of: [store], in: cloud, to: "account-b")
        await #expect(throws: DictationLibraryError.accountUnavailable) { try await library.adoptCapture(id: id, folder: folder) }
        #expect(try await store.ownership(ofCapture: id) == .held)
    }

    @Test func sharingIsVerifiedAgainstWhatICloudSaysNow() async throws {
        let (root, cloud, _, library) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(await library.verifySharesDictations())
        await cloud.saveProfile(SyntheticCapture.profile(archiveEnabled: false))
        #expect(library.confirmedSharesDictations)
        #expect(await !library.verifySharesDictations())
    }

    private func fixture() async throws -> (URL, SyntheticLibraryCloud, DictationLibraryStore, UnifiedDictationLibrary) {
        let root = URL.temporaryDirectory.appending(path: "SyntheticOwnership-\(UUID())")
        let cloud = SyntheticLibraryCloud(account: "account-a", profile: SyntheticCapture.profile())
        let store = try DictationLibraryStore(directory: root.appending(path: "producer"), source: "synthetic", capacityBytes: 16 * 1_024 * 1_024, cloud: cloud)
        let library = UnifiedDictationLibrary(store: store, rootDirectory: root, background: TestDictationBackgroundExecution(), languages: { [] }, vocabulary: { ["Mumla"] }, transcriptStyle: { .clean },
            onAccountChange: { _ in }, onCapturesChanged: {})
        await library.refresh()
        #expect(store.accountSession()?.accountIdentifier == "account-a")
        return (root, cloud, store, library)
    }
}
