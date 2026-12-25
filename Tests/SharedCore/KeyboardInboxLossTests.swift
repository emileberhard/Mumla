import AVFAudio
@testable import DictationLibrary
import Foundation
import SwiftData
import Testing

@MainActor
@Suite("Keyboard inbox keeps every dictation")
struct KeyboardInboxLossTests {
    enum Leftover: CaseIterable, Sendable {
        case killedWhileRecording
        case killedWhileRecordingBeforeReboot
        case killedAfterSealing
        case neverSent
        case sentWithoutAnswer
        case answered
    }

    private let root = URL.temporaryDirectory.appending(path: "KeyboardInboxLoss-\(UUID())")
    private var inbox: KeyboardInbox { KeyboardInbox(root: root.appending(path: "KeyboardCaptures")) }

    @Test(arguments: Leftover.allCases, [KeyboardCaptureArchive.library, .local])
    func aLeftoverAttemptIsTranscribedOrWaitsForItsRetry(_ leftover: Leftover, _ archive: KeyboardCaptureArchive) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await confirmedStore()
        let id = try await leave(leftover, archive: archive, owner: try #require(store.partitionOwner))

        let waiting = await KeyboardCaptureAdoption(dataStore: store, inbox: inbox).run()
            + KeyboardCaptureAdoption(dataStore: store, inbox: inbox).run()

        #expect(store.hasRecording(id))
        if leftover == .answered {
            await expectHistory(["Synthetic answer"], in: store)
            #expect(waiting.isEmpty)
        } else {
            #expect(waiting == [id])
        }
    }

    @Test func aRecordingStillInProgressIsLeftAlone() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await confirmedStore()
        let id = UUID()
        _ = try writer(id)
        try inbox.save(attempt(id, archive: .local, owner: try #require(store.partitionOwner), state: .writing, beat: 0))

        #expect(await KeyboardCaptureAdoption(dataStore: store, inbox: inbox).run().isEmpty)
        #expect(inbox.attempts().map(\.id) == [id])
        #expect(!store.hasRecording(id))
    }

    private func confirmedStore() async throws -> MumlaDataStore {
        let cloud = SyntheticLibraryCloud(account: "synthetic-account", profile: SyntheticCapture.profile())
        let store = MumlaDataStore(directoryURL: root.appending(path: "store"), libraryBackend: DictationLibraryBackend(
            makeStore: { try DictationLibraryStore(directory: $0.appending(path: "library"), source: "synthetic", capacityBytes: 64 * 1_024 * 1_024, cloud: cloud) },
            makeArchive: { try DictationArchive(directory: $0.appending(path: "archive"), capacityBytes: 64 * 1_024 * 1_024, cloud: cloud) }
        ))
        for _ in 0..<500 where store.partitionOwner == nil { try await Task.sleep(for: .milliseconds(10)) }
        await store.library?.refresh()
        return store
    }

    private func leave(_ leftover: Leftover, archive: KeyboardCaptureArchive, owner: String) async throws -> UUID {
        let id = UUID()
        let writer = try writer(id)
        try SyntheticCapture.appendAudio(to: writer)
        var attempt = attempt(id, archive: archive, owner: owner, state: .writing, beat: 120)
        switch leftover {
        case .killedWhileRecording:
            break
        case .killedWhileRecordingBeforeReboot:
            attempt.lease = CaptureLease(bootSession: "an-earlier-boot", launch: UUID(), beat: 1)
        case .killedAfterSealing:
            _ = try await writer.finish()
        case .neverSent, .sentWithoutAnswer, .answered:
            _ = try await writer.finish()
            attempt.state = .ready
            attempt.disposition = leftover == .neverSent ? .neverDispatched : leftover == .answered ? .complete : .uncertainDispatch
            if leftover == .answered { attempt.result = .init(text: "Synthetic answer", unfilteredText: nil, model: "synthetic") }
        }
        try inbox.save(attempt)
        return id
    }

    private func writer(_ id: UUID) throws -> DictationCaptureWriter {
        let plan = DictationPlan(unverifiedProfile: SyntheticCapture.profile(), context: .prose, capabilities: try UnifiedDictationLibrary.capabilities(style: .clean))
        return try DictationCaptureWriter.detached(id: id, plan: plan, source: "synthetic", expectedAccount: nil, folder: inbox.captureFolder(id),
                                                  capacityBytes: KeyboardInbox.capacityBytes)
    }

    private func attempt(_ id: UUID, archive: KeyboardCaptureArchive, owner: String, state: KeyboardAttempt.State, beat secondsAgo: TimeInterval) -> KeyboardAttempt {
        KeyboardAttempt(id: id, startedAt: .now, archive: archive, owner: owner, state: state,
                        lease: CaptureLease(bootSession: BootSession.current, launch: UUID(), beat: ProcessInfo.processInfo.systemUptime - secondsAgo))
    }

    private func expectHistory(_ texts: [String], in store: MumlaDataStore) async {
        var history: [String] = []
        for _ in 0..<200 {
            history = (try? ModelContext(store.container).fetch(FetchDescriptor<HistoryEntry>()).map(\.text)) ?? []
            if history.count >= texts.count { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(history == texts)
    }
}
