import AVFAudio
import CloudKit
@testable import DictationLibrary
import Foundation
import SwiftData
import Synchronization
import Testing

@MainActor
@Suite("Unfinished dictations")
struct UnfinishedDictationsTests {
    nonisolated enum Leftover: CaseIterable, Sendable {
        case killedWhileRecording
        case killedWhileRecordingBeforeReboot
        case stoppedBeforeSealing
        case killedAfterSealing
        case neverSent
        case sentWithoutAnswer
        case answered
    }

    nonisolated enum Answer: Sendable {
        case text
        case refusal
        case failure
        case drop
        case hangUp
        case silence
    }

    @Test(arguments: [[Answer.text], [.refusal, .text], [.failure, .text], [.drop, .text], [.hangUp, .text]], [DictationEntry.Archive.library, .local])
    func aDictationGetsItsTextInTheSameStop(_ answers: [Answer], _ archive: DictationEntry.Archive) async throws {
        let bench = try await RecoveryBench(archive: archive, answers: answers)
        let live = try await bench.record()

        let outcome = try #require(await bench.finish(live, duration: .seconds(2)))

        #expect(outcome.text == "Synthetic text. ")
        #expect(live.entry.result?.text == "Synthetic text. ")
        #expect(live.entry.archive == archive)
        #expect(await bench.settled())
        #expect(bench.history == ["Synthetic text. "])
        #expect(try bench.store.hasRecording(live.id))
        #expect(bench.finishes == (answers.first == .hangUp ? 1 : answers.count))
    }

    @Test func twoMinutesOfStreamingFinishOnceWithTheEntireRecording() async throws {
        let bench = try await RecoveryBench(answers: [.text])
        let live = try await bench.begin()
        let audio = try SyntheticCapture.audio(frames: 96_000)
        let block = Data(count: 64_000)
        for group in 1...4 {
            for _ in 0..<15 {
                live.original.write(audio)
                live.dictation.append(block)
            }
            try #require(await eventually { bench.audioBytes.value == group * 15 * block.count })
        }
        let outcome = await bench.finish(live, duration: .seconds(120))
        #expect(outcome?.text == "Synthetic text. ")
        #expect(await bench.settled())
        #expect(bench.finishes == 1)
        #expect(bench.grantRequests.count == 1)
        let url = try await bench.store.audioFile(for: live.id)
        #expect(try OriginalAudioReader(url: url).sampleCount == 120 * AccessGrant.sampleRate)
    }

    @Test func aStreamThatNeverOpenedLeavesItsGrantToTheResend() async throws {
        let bench = try await RecoveryBench(answers: [.hangUp, .text])
        let live = try await bench.record()

        #expect(await bench.finish(live, duration: .seconds(2))?.disposition == .complete)

        #expect(bench.grantRequests == [AccessGrant.maximumAudioSeconds])
    }

    @Test(arguments: [DictationEntry.Archive.library, .local])
    func anUnansweredDictationIsSentThreeTimesAndKeepsItsRecording(_ archive: DictationEntry.Archive) async throws {
        let bench = try await RecoveryBench(archive: archive, answers: [.drop])
        let live = try await bench.record()

        let outcome = try #require(await bench.finish(live, duration: .seconds(2)))
        #expect(outcome.disposition == .uncertainDispatch)
        #expect(outcome.uncertainDispatches == 2)
        await bench.clock.untilSleeping(1)
        #expect(bench.inbox.entry(live.id)?.uncertainDispatches == 2)
        #expect(try bench.store.needsTranscript(live.id))

        bench.clock.advance()
        await bench.clock.untilSleeping(2)
        #expect(bench.finishes == 2)

        try bench.passTheLastPause(live.id, in: bench.inbox)
        bench.clock.advance()
        #expect(await bench.settled())
        #expect(bench.finishes == UnfinishedDictations.maximumUncertainDispatches)
        #expect(try bench.store.needsTranscript(live.id))
        #expect(bench.history.isEmpty)
    }

    @Test func aRefusedDictationKeepsTryingUntilTheServiceAnswers() async throws {
        let refusals = 1 + 3 * GrantedDictation.maximumBatchAttempts
        let bench = try await RecoveryBench(answers: Array(repeating: .refusal, count: refusals) + [.text])
        let live = try await bench.record()

        #expect(await bench.finish(live, duration: .seconds(2))?.disposition == .neverDispatched)
        for pause in 1...2 {
            await bench.clock.untilSleeping(pause)
            #expect(bench.inbox.entry(live.id)?.uncertainDispatches == 0)
            #expect(bench.inbox.entry(live.id)?.lastSentAt == nil)
            bench.clock.advance()
        }
        await bench.clock.untilSleeping(3)
        bench.clock.advance()

        #expect(await bench.settled())
        #expect(bench.history == ["Synthetic text. "])
        #expect(bench.clock.requested == [.seconds(10), .seconds(30), .seconds(60)])
    }

    @Test func aGrantCanceledByAnAccountNoticeIsNotACanceledDictation() async throws {
        let bench = try await RecoveryBench(answers: [.text])
        let live = try await bench.record(grants: SyntheticGrants([.failure(CancellationError()), .failure(CancellationError())]))

        #expect(await bench.finish(live, duration: .seconds(2))?.disposition == .neverDispatched)
        await bench.clock.untilSleeping(1)
        #expect(bench.inbox.entry(live.id)?.disposition == .neverDispatched)
        bench.clock.advance()

        #expect(await bench.settled())
        #expect(bench.history == ["Synthetic text. "])
    }

    @Test func anAppKilledDuringEverySendStopsAfterThreeAndKeepsTheRecording() async throws {
        let bench = try await RecoveryBench(answers: [.silence])
        let id = try await bench.leave(.neverSent, in: bench.inbox)
        for launch in 1...UnfinishedDictations.maximumUncertainDispatches {
            bench.relaunch()
            bench.unfinished.retries.retryNow()
            #expect(await eventually { bench.finishes == launch })
            #expect(bench.inbox.entry(id)?.uncertainDispatches == launch)
            try bench.passTheLastPause(id, in: bench.inbox)
        }

        bench.relaunch()
        bench.unfinished.retries.retryNow()

        #expect(await bench.settled())
        #expect(bench.finishes == UnfinishedDictations.maximumUncertainDispatches)
        #expect(try bench.store.needsTranscript(id))
    }

    @Test func aRecordingThatResumesWhileAnotherIsSettledIsLeftAlone() async throws {
        let bench = try await RecoveryBench(answers: [.text])
        let keyboard = bench.keyboard
        let resumed = try await bench.leave(.killedWhileRecording, in: keyboard)
        _ = try await bench.leave(.answered, in: keyboard)
        bench.relaunch {
            guard var entry = keyboard.entry(resumed) else { return }
            entry.lease.beat = ProcessInfo.processInfo.systemUptime
            try? keyboard.save(entry)
        }

        await bench.unfinished.retries.retryAndWait()

        #expect(bench.history == ["Synthetic answer"])
        #expect(keyboard.entry(resumed)?.state == .writing)
        #expect(bench.finishes == 0)
    }

    @Test func aDictationCanceledInTheKeyboardIsNeverSent() async throws {
        let bench = try await RecoveryBench(answers: [.text])
        let id = try await bench.leave(.neverSent, in: bench.keyboard)
        var entry = try #require(bench.keyboard.entry(id))
        entry.disposition = .canceled
        try bench.keyboard.save(entry)

        await bench.unfinished.retries.retryAndWait()

        #expect(bench.keyboard.entry(id) == nil)
        #expect(try bench.store.hasRecording(id))
        #expect(bench.history.isEmpty)
        #expect(bench.finishes == 0)
    }

    @Test func aCanceledDictationKeepsItsRecordingAndAsksForNothingMore() async throws {
        let bench = try await RecoveryBench(answers: [.text])
        let live = try await bench.record()
        #expect(await eventually { bench.grantRequests.count == 1 })

        bench.unfinished.cancel(live)

        #expect(await bench.finish(live, duration: .seconds(2)) == nil)
        #expect(await bench.settled())
        #expect(try bench.store.hasRecording(live.id))
        #expect(bench.history.isEmpty)
        #expect(bench.finishes == 0)
        #expect(bench.grantRequests.count == 1)
    }

    @Test func cancelDuringInputDrainKeepsTheLastBufferWithoutSending() async throws {
        let bench = try await RecoveryBench(answers: [.text])
        let live = try await bench.begin()
        let buffer = try SyntheticCapture.audio(frames: 96_000)
        live.drainInput(Task {
            #expect(bench.inbox.entry(live.id)?.sends == 1)
            bench.unfinished.cancel(live)
            await Task.yield()
            live.original.write(buffer)
        })

        #expect(await bench.finish(live, duration: .seconds(2)) == nil)
        #expect(await bench.settled())
        #expect(try bench.store.hasRecording(live.id))
        #expect(bench.finishes == 0)
    }

    @Test func aLiveDictationCountsItsSendOnceItEnds() async throws {
        let bench = try await RecoveryBench(answers: [.silence])
        let live = try await bench.record()
        #expect(bench.inbox.entry(live.id)?.sends == 0)
        let finalize = bench.unfinished.stop(live, duration: .seconds(2))
        #expect(bench.inbox.entry(live.id)?.sends == 1)
        let finishing = Task { await finalize() }
        #expect(await eventually { bench.finishes == 1 })
        #expect(bench.inbox.entry(live.id)?.sends == 1)

        bench.unfinished.cancel(live)
        #expect(await finishing.value == nil)
    }

    @Test(arguments: [Answer.refusal, .drop])
    func cancelingDuringTheResendStopsItAndDeliversNothing(first: Answer) async throws {
        let bench = try await RecoveryBench(answers: [first, .silence])
        let live = try await bench.record()
        let finishing = Task { await bench.finish(live, duration: .seconds(2)) }
        #expect(await eventually { bench.finishes == 2 })
        #expect(bench.inbox.entry(live.id)?.uncertainDispatches == (first == .drop ? 2 : 1))

        bench.unfinished.cancel(live)

        #expect(await finishing.value == nil)
        #expect(await bench.settled())
        #expect(try bench.store.hasRecording(live.id))
        #expect(bench.history.isEmpty)
        #expect(bench.finishes == 2)
    }

    @Test func aTapWithoutTextLeavesNoRowAndAsksForNothing() async throws {
        let bench = try await RecoveryBench(answers: [.drop])
        let live = try await bench.record()

        _ = await bench.finish(live, duration: .milliseconds(200))

        #expect(await bench.settled())
        #expect(try !bench.store.needsTranscript(live.id))
        #expect(bench.finishes <= 1)
    }

    @Test func aDictationWithoutAudioLeavesNothingBehind() async throws {
        let bench = try await RecoveryBench(answers: [.text])
        let live = try await bench.begin()

        bench.unfinished.cancel(live)

        #expect(await bench.settled())
        #expect(try !bench.store.hasRecording(live.id))
    }

    @Test(arguments: [CKAccountStatus.available, .couldNotDetermine])
    func textThatArrivesBeforeTheAccountIsConfirmedWaitsForItsHistory(status: CKAccountStatus) async throws {
        let bench = try await RecoveryBench(archive: .library, answers: [.text], accountReachable: false, accessStatus: status)
        let live = try await bench.record()

        #expect(await bench.finish(live, duration: .seconds(2))?.disposition == .complete)
        await bench.clock.untilSleeping(1)
        #expect(bench.history.isEmpty)
        #expect(bench.inbox.entry(live.id)?.result?.text == "Synthetic text. ")

        bench.unfinished.start()
        await bench.cloud.setReachable(true)
        bench.store.refreshAccount()

        #expect(await bench.settled())
        #expect(bench.history == ["Synthetic text. "])
        #expect(bench.finishes == 1)
    }

    @Test func aDictationWaitsForMinutesAndIsSentWhenTheyArrive() async throws {
        let bench = try await RecoveryBench(answers: [.text], usedSeconds: 3_600)
        let id = try await bench.leave(.neverSent, in: bench.inbox)
        await bench.access.refresh()
        bench.unfinished.start()
        #expect(await eventually { (try? bench.store.needsTranscript(id)) == true })
        await bench.clock.untilSleeping(1)
        #expect(bench.finishes == 0)

        bench.setUsedSeconds(0)
        await bench.access.refresh()

        #expect(await bench.settled())
        #expect(bench.history == ["Synthetic text. "])
    }

    @Test func transcribeAgainSendsAnExplicitlySelectedCanceledRecording() async throws {
        let bench = try await RecoveryBench(answers: [.text])
        let id = try await bench.leave(.neverSent, in: bench.keyboard)
        var entry = try #require(bench.keyboard.entry(id))
        entry.disposition = .canceled
        try bench.keyboard.save(entry)

        try await bench.unfinished.transcribeAgain(id)

        #expect(bench.keyboard.entry(id) == nil)
        #expect(bench.history == ["Synthetic text. "])
        #expect(bench.finishes == 1)
    }

    @Test func transcribeAgainSendsAWaitingDictationAtOnce() async throws {
        let bench = try await RecoveryBench(answers: [.text])
        let id = try await bench.leave(.sentWithoutAnswer, in: bench.inbox)
        var entry = try #require(bench.inbox.entry(id))
        entry.uncertainDispatches = UnfinishedDictations.maximumUncertainDispatches - 1
        entry.lastSentAt = .now
        try bench.inbox.save(entry)
        await bench.unfinished.retries.retryAndWait()
        #expect(bench.finishes == 0)

        try await bench.unfinished.transcribeAgain(id)

        #expect(await bench.settled())
        #expect(bench.history == ["Synthetic text. "])
        #expect(bench.finishes == 1)
    }

    @Test(arguments: Leftover.allCases, [DictationEntry.Archive.library, .local])
    func restartRecoversEachOriginalAndOnlyResumesRequestedTranscriptions(_ leftover: Leftover, _ archive: DictationEntry.Archive) async throws {
        let bench = try await RecoveryBench(archive: archive, answers: [.text])
        let keyboard = try await bench.leave(leftover, in: bench.keyboard)
        let app = try await bench.leave(leftover, in: bench.inbox)
        let entry = try #require(bench.keyboard.entry(keyboard))
        let interrupted = leftover == .killedWhileRecording || leftover == .killedWhileRecordingBeforeReboot

        for _ in 0..<2 {
            bench.unfinished.start()
            await bench.unfinished.retries.retryAndWait()
            #expect(bench.inbox.entries().isEmpty && bench.keyboard.entries().isEmpty)
            let rows = try ModelContext(bench.store.container).fetch(FetchDescriptor<AudioRecording>())
            #expect(rows.count == 2)
            #expect(Set(rows.map(\.id)) == [keyboard, app])
            #expect(rows.first { $0.id == keyboard }?.createdAt == entry.startedAt)
            #expect(bench.finishes == (interrupted || leftover == .answered ? 0 : 2))
            if interrupted {
                #expect(try bench.store.needsTranscript(keyboard))
                #expect(try bench.store.needsTranscript(app))
                #expect(bench.history.isEmpty)
                #expect(bench.grantRequests.isEmpty)
            } else {
                #expect(bench.history == Array(repeating: leftover == .answered ? "Synthetic answer" : "Synthetic text. ", count: 2))
            }
            bench.relaunch()
        }
        if interrupted {
            try await bench.unfinished.transcribeAgain(keyboard)
            #expect(bench.history == ["Synthetic text. "])
            #expect(bench.finishes == 1)
        }
    }

    @Test func aDictationStillBeingRecordedElsewhereIsLeftAlone() async throws {
        let bench = try await RecoveryBench(answers: [.text])
        let id = try await bench.leave(.killedWhileRecording, in: bench.keyboard, beat: 0)

        bench.unfinished.start()
        await bench.clock.untilSleeping(1)

        #expect(bench.keyboard.entries().map(\.id) == [id])
        #expect(try !bench.store.hasRecording(id))
        #expect(bench.finishes == 0)
    }

    @Test func anOfflineLaunchWithAStaleSessionOffersRecoveryWithoutChoosingAnAccount() async throws {
        let bench = try await RecoveryBench(archive: .library, answers: [.text], accountReachable: false, accessStatus: .couldNotDetermine)
        let live = try await bench.record()
        #expect(await bench.finish(live, duration: .seconds(2))?.disposition == .complete)
        await bench.clock.untilSleeping(1)
        bench.relaunch()
        await bench.cloud.setAccount("another-account")
        await bench.cloud.setReachable(true)
        await bench.store.library?.refresh()
        await bench.unfinished.retries.retryAndWait()

        let recording = try #require(bench.unfinished.offlineDictations.first)
        #expect(recording.id == live.id)
        #expect(bench.history.isEmpty)
        #expect(bench.inbox.entry(live.id)?.owner == nil)
        try bench.unfinished.recover(recording)
        #expect(await bench.settled())
        #expect(bench.history == ["Synthetic text. "])
        #expect(bench.finishes == 1)
    }

    @Test func anUnownedDictationStaysSeparateWhenAnAccountAppears() async throws {
        let bench = try await RecoveryBench(archive: .library, answers: [.text], accountReachable: false)
        let id = try await bench.leave(.answered, in: bench.inbox)
        await bench.cloud.setAccount("another-account")
        await bench.cloud.setReachable(true)
        await bench.store.library?.refresh()
        try #require(bench.store.partitionOwner != nil)
        await bench.unfinished.retries.retryAndWait()

        #expect(bench.inbox.entry(id)?.result?.text == "Synthetic answer")
        #expect(bench.history.isEmpty)
        let recording = try #require(bench.unfinished.offlineDictations.first)
        await bench.cloud.setAccount("next-account")
        await bench.store.library?.refresh()
        #expect(throws: DictationLibraryError.accountChanged) { try bench.unfinished.recover(recording) }
        #expect(bench.inbox.entry(id)?.owner == nil)
    }

    @Test func anOfflineRecordingCanBeRecoveredAfterSignIn() async throws {
        let bench = try await RecoveryBench(archive: .library, answers: [.text], accountReachable: false)
        let id = try await bench.leave(.neverSent, in: bench.inbox)
        await bench.cloud.setReachable(true)
        await bench.store.library?.refresh()
        try #require(bench.store.partitionOwner != nil)
        await bench.unfinished.retries.retryAndWait()
        #expect(bench.finishes == 0)
        let recording = try #require(bench.unfinished.offlineDictations.first)
        #expect(recording.id == id)

        try bench.unfinished.recover(recording)

        #expect(await bench.settled())
        #expect(try bench.store.hasRecording(id))
        #expect(bench.history == ["Synthetic text. "])
        #expect(bench.finishes == 1)
    }

    @Test func anotherAccountsDictationStaysUntouched() async throws {
        let bench = try await RecoveryBench(archive: .library, answers: [.text])
        let id = try await bench.leave(.neverSent, in: bench.inbox, owner: AccountPartition.name(ownerID: "another-account"))

        await bench.unfinished.retries.retryAndWait()

        let entry = try #require(bench.inbox.entry(id))
        #expect(try !bench.store.hasRecording(id))
        #expect(bench.finishes == 0)
        await #expect(throws: DictationLibraryError.accountChanged) {
            try await bench.store.importCapture(entry, folder: bench.inbox.captureFolder(id), source: "synthetic")
        }
    }

    @Test(arguments: [Leftover.sentWithoutAnswer, .killedAfterSealing])
    func anEntryFromTheEarlierFormatCountsItsUncertainSend(_ leftover: Leftover) async throws {
        let bench = try await RecoveryBench(answers: [.drop])
        let id = try await bench.leave(leftover, in: bench.keyboard)
        var stored = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: bench.keyboard.entryURL(id))) as? [String: Any])
        stored["uncertainDispatches"] = nil
        var lease = try #require(stored["lease"] as? [String: Any])
        lease["process"] = nil
        stored["lease"] = lease
        try JSONSerialization.data(withJSONObject: stored).write(to: bench.keyboard.entryURL(id))

        await bench.unfinished.retries.retryAndWait()
        #expect(bench.keyboard.entry(id)?.uncertainDispatches == 2)

        try bench.passTheLastPause(id, in: bench.keyboard)
        await bench.unfinished.retries.retryAndWait()
        #expect(bench.keyboard.entry(id) == nil)
        #expect(try bench.store.needsTranscript(id))
        #expect(bench.finishes == 2)
    }

    @Test func anAccountChangeStopsTheDictationWithoutLosingItsRecording() async throws {
        let bench = try await RecoveryBench(archive: .library, answers: [.text])
        let live = try await bench.record()

        bench.unfinished.abandon(live)

        #expect(await bench.finish(live, duration: .seconds(2)) == nil)
        #expect(await eventually { (try? bench.store.hasRecording(live.id)) == true })
        #expect(bench.inbox.entry(live.id)?.disposition == nil)
    }
}

@MainActor
private func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<1_000 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

nonisolated final class SyntheticGrants: DictationGrants {
    private let state: Mutex<(replies: [Result<AccessGrant, any Error>], requested: [Int])>

    init(_ replies: [Result<AccessGrant, any Error>]) { state = Mutex((replies, [])) }

    var requested: [Int] { state.withLock { $0.requested } }

    func grant(maximumAudioSeconds: Int) async throws -> AccessGrant {
        try state.withLock { state in
            state.requested.append(maximumAudioSeconds)
            guard !state.replies.isEmpty else { throw AccessFailure.serviceUnavailable }
            return try state.replies.removeFirst().get()
        }
    }
}

@MainActor
private final class RecoveryBench {
    private let root = URL.temporaryDirectory.appending(path: "UnfinishedDictations-\(UUID())")
    private let archive: DictationEntry.Archive
    private let service: StubAccessService
    private let streams: SyntheticStreamServer
    private let finished: SharedCount
    let audioBytes: SharedCount
    let cloud = SyntheticLibraryCloud(account: "synthetic-account", profile: SyntheticCapture.profile())
    let store: MumlaDataStore
    let access: MumlaAccess
    let clock = ManualClock()
    let keyboard: DictationInbox
    private(set) var unfinished: UnfinishedDictations
    var inbox: DictationInbox { store.unfinishedDictations }

    init(archive: DictationEntry.Archive = .local, answers: [UnfinishedDictationsTests.Answer], usedSeconds: Int = 0, accountReachable: Bool = true,
         accessStatus: CKAccountStatus = .available) async throws {
        self.archive = archive
        let finished = SharedCount()
        self.finished = finished
        let audioBytes = SharedCount()
        self.audioBytes = audioBytes
        streams = try await SyntheticStreamServer(accepts: { $0 >= answers.count || answers[$0] != .hangUp }) { connection, message in
            if message.type == "audio" { audioBytes.increment(by: message.audioBytes) }
            guard message.type == "finish" else { return [] }
            finished.increment()
            return switch answers[min(connection, answers.count - 1)] {
            case .text: [.send(#"{"type":"result","text":"Synthetic text.","id":"synthetic"}"#)]
            case .refusal: [.send(#"{"type":"error","status":503,"id":"synthetic"}"#)]
            case .failure: [.send(#"{"type":"error","status":502,"id":"synthetic"}"#)]
            case .drop, .hangUp: [.drop]
            case .silence: []
            }
        }
        service = StubAccessService(origin: streams.origin)
        service.alwaysReply("POST /v1/dictations", 201, StubAccessService.grant("synthetic-grant", samples: AccessGrant.maximumAudioSeconds * AccessGrant.sampleRate))
        let identity = FakeAccessIdentity()
        let owner = AccountPartition.name(ownerID: "synthetic-account")
        identity.change(to: accessStatus, account: owner)
        let session = StoredAccessSession(token: "s0", expiresAt: .now + 20 * 86_400, account: owner, subject: FakeAccessIdentity.subject)
        access = MumlaAccess(client: service.client(identity: identity, store: MemoryAccessSessionStore(session)), sleep: { _ in try await Task.sleep(for: .seconds(600)) })
        await cloud.setReachable(accountReachable)
        let cloud = cloud
        store = archive == .local
            ? MumlaDataStore(directoryURL: root.appending(path: "store"), cloudSyncEnabled: false)
            : MumlaDataStore(directoryURL: root.appending(path: "store"), libraryBackend: DictationLibraryBackend(
                makeStore: { try DictationLibraryStore(directory: $0.appending(path: "library"), source: "synthetic", capacityBytes: 64 * 1_024 * 1_024, cloud: cloud) },
                makeArchive: { try DictationArchive(directory: $0.appending(path: "archive"), capacityBytes: 64 * 1_024 * 1_024, cloud: cloud) }
            ))
        keyboard = DictationInbox(root: root.appending(path: "KeyboardCaptures"))
        unfinished = Self.launch(store: store, access: access, keyboard: keyboard, clock: clock)
        setUsedSeconds(usedSeconds)
        if accessStatus == .couldNotDetermine {
            let access = access
            try #require(await eventually { access.state == .iCloudUnavailable(.couldNotDetermine) })
        }
        guard archive == .library, accountReachable else { return }
        let store = store
        _ = await eventually { store.partitionOwner != nil }
        await store.library?.refresh()
    }

    deinit {
        streams.stop()
        try? FileManager.default.removeItem(at: root)
    }

    private static func launch(store: MumlaDataStore, access: MumlaAccess, keyboard: DictationInbox, clock: ManualClock,
                               onRecorded: @escaping @MainActor () -> Void = {}) -> UnfinishedDictations {
        UnfinishedDictations(
            dataStore: store, access: access, keyboard: keyboard,
            settings: { DictationRequest(languages: ["en"], vocabulary: [], style: .clean) }, voice: { _ in nil }, sleep: { try await clock.sleep($0) },
            onRecorded: onRecorded
        )
    }

    func relaunch(onRecorded: @escaping @MainActor () -> Void = {}) {
        unfinished = Self.launch(store: store, access: access, keyboard: keyboard, clock: clock, onRecorded: onRecorded)
    }

    func passTheLastPause(_ id: UUID, in inbox: DictationInbox) throws {
        var entry = try #require(inbox.entry(id))
        entry.lastSentAt = .now - UnfinishedDictations.pauseBeforeLastSend
        try inbox.save(entry)
    }

    var finishes: Int { finished.value }

    var grantRequests: [Int] {
        service.requests.filter { $0.route == "POST /v1/dictations" }.compactMap { try? $0.json([String: Int].self)["maximum_audio_seconds"] }
    }

    var history: [String] {
        (try? ModelContext(store.container).fetch(FetchDescriptor<HistoryEntry>()).map(\.text)) ?? []
    }

    func setUsedSeconds(_ seconds: Int) {
        let resetsAt = Date.now.addingTimeInterval(86_400).ISO8601Format()
        service.alwaysReply("GET /v1/access", 200, """
            {"allowance":{"limit_seconds":3600,"used_seconds":\(seconds),"in_flight_seconds":0,"resets_at":"\(resetsAt)"}}
            """)
    }

    func settled() async -> Bool {
        await eventually { inbox.entries().isEmpty && keyboard.entries().isEmpty }
    }

    func begin(grants: (any DictationGrants)? = nil) async throws -> LiveDictation {
        let id = UUID()
        let grants = grants ?? access
        let grant = GrantedDictation.requestGrant(from: grants)
        return try await unfinished.begin(id: id) { request, voice in
            GrantedDictation.live(request: request, grants: grants, grant: grant, voice: voice, onAudioLimitReached: {})
        }
    }

    func finish(_ live: LiveDictation, duration: Duration) async -> DictationOutcome? {
        let finalize = unfinished.stop(live, duration: duration)
        return await finalize()
    }

    func record(grants: (any DictationGrants)? = nil) async throws -> LiveDictation {
        let live = try await begin(grants: grants)
        live.original.write(try SyntheticCapture.audio(frames: 96_000))
        live.dictation.append(Data(repeating: 1, count: 64_000))
        return live
    }

    func leave(_ leftover: UnfinishedDictationsTests.Leftover, in inbox: DictationInbox, owner: String? = nil, beat secondsAgo: TimeInterval = 120) async throws -> UUID {
        let id = UUID()
        let writer = try DictationCaptureWriter.detached(id: id, plan: .local(languages: ["en"], dictionary: [], style: .clean), source: "synthetic",
                                                         expectedAccount: nil, folder: inbox.captureFolder(id), capacityBytes: DictationInbox.capacityBytes)
        try SyntheticCapture.appendAudio(to: writer)
        var entry = DictationEntry(
            id: id, startedAt: .now, archive: archive, owner: owner ?? store.partitionOwner, state: .writing,
            lease: CaptureLease(bootSession: leftover == .killedWhileRecordingBeforeReboot ? "an-earlier-boot" : BootSession.current, launch: UUID(),
                                beat: ProcessInfo.processInfo.systemUptime - secondsAgo)
        )
        switch leftover {
        case .killedWhileRecording, .killedWhileRecordingBeforeReboot: break
        case .stoppedBeforeSealing:
            try entry.reserveSend(after: 0, in: inbox)
        case .killedAfterSealing:
            try entry.reserveSend(after: 0, in: inbox)
            _ = try await writer.finish()
        case .neverSent, .sentWithoutAnswer, .answered:
            _ = try await writer.finish()
            entry.state = .ready
            entry.disposition = leftover == .neverSent ? .neverDispatched : leftover == .answered ? .complete : .uncertainDispatch
            if leftover == .answered { entry.result = .init(text: "Synthetic answer", unfilteredText: nil, model: "synthetic") }
        }
        try inbox.save(entry)
        return id
    }
}

nonisolated private final class SharedCount: Sendable {
    private let count = Mutex(0)
    var value: Int { count.withLock { $0 } }
    func increment(by value: Int = 1) { count.withLock { $0 += value } }
}
