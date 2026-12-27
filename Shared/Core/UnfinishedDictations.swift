import DictationLibrary
import Foundation
import Network
import Observation
import SpeechKit

struct DictationInboxSource {
    let inbox: DictationInbox
    let name: String
    var abandonedAfter = DictationInbox.abandonedAfter
}

@MainActor
final class LiveDictation {
    let id: UUID
    let original: OriginalAudioWriter
    let dictation: GrantedDictation
    let request: DictationRequest
    fileprivate(set) var entry: DictationEntry
    fileprivate var isClosed = false
    fileprivate var beat: Task<Void, Never>?
    fileprivate private(set) var inputDrain: Task<Void, Never>?
    private var sealing: Task<URL, any Error>?

    fileprivate init(entry: DictationEntry, original: OriginalAudioWriter, dictation: GrantedDictation, request: DictationRequest) {
        id = entry.id
        self.entry = entry
        self.original = original
        self.dictation = dictation
        self.request = request
    }

    func drainInput(_ task: Task<Void, Never>) {
        precondition(inputDrain == nil && sealing == nil)
        inputDrain = task
    }

    fileprivate func seal() -> Task<URL, any Error> {
        if let sealing { return sealing }
        let sealing = Task { [original, inputDrain] in
            await inputDrain?.value
            return try await original.finish()
        }
        self.sealing = sealing
        return sealing
    }
}

@MainActor
@Observable
final class UnfinishedDictations {
    struct OfflineDictation: Identifiable {
        let id: UUID
        let startedAt: Date
        fileprivate let partition: UUID
    }

    private(set) var offlineDictations: [OfflineDictation] = []

    static let maximumUncertainDispatches = 3
    static let shortestDictation: Duration = .milliseconds(500)
    static let pauseBeforeLastSend: TimeInterval = 600
    private static let beatInterval: Duration = .seconds(20)
    private static let accountWait: Duration = .seconds(10)

    private enum Settlement {
        case done
        case needsText
        case later
    }

    private let dataStore: MumlaDataStore
    private let access: MumlaAccess
    private let app: DictationInboxSource
    private let sources: [DictationInboxSource]
    private let launch: UUID
    private let settings: @MainActor () -> DictationRequest
    private let voice: @MainActor () async -> OnlyMyVoice?
    private let onRecorded: @MainActor () -> Void
    private let work = DictationLibraryWork(background: AppDictationBackgroundExecution(), onExpiration: {})
    private let passing = DictationLibraryWork(background: AppDictationBackgroundExecution(), onExpiration: {})
    private let sleep: @MainActor (Duration) async throws -> Void
    @ObservationIgnored private(set) lazy var retries = TranscriptionRetries(sleep: sleep) { [weak self] in await self?.pass() ?? false }
    private var busy: Set<UUID> = []
    private var reported: Set<UUID> = []
    @ObservationIgnored private var triggers: [Task<Void, Never>] = []

    init(
        dataStore: MumlaDataStore, access: MumlaAccess, keyboard: DictationInbox? = nil, launch: UUID = UUID(),
        settings: @escaping @MainActor () -> DictationRequest, voice: @escaping @MainActor () async -> OnlyMyVoice?,
        sleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        onRecorded: @escaping @MainActor () -> Void = {}
    ) {
        self.dataStore = dataStore
        self.access = access
        self.launch = launch
        self.settings = settings
        self.voice = voice
        self.sleep = sleep
        self.onRecorded = onRecorded
        #if os(iOS)
        app = DictationInboxSource(inbox: dataStore.unfinishedDictations, name: "realtime", abandonedAfter: 0)
        #else
        app = DictationInboxSource(inbox: dataStore.unfinishedDictations, name: "realtime")
        #endif
        sources = [app] + (keyboard.map { [DictationInboxSource(inbox: $0, name: "keyboard")] } ?? [])
    }

    deinit {
        triggers.forEach { $0.cancel() }
    }

    func start() {
        guard triggers.isEmpty else { return }
        triggers = [
            Task { [weak self, dataStore] in
                for await owner in Observations({ dataStore.partitionOwner }) {
                    guard let self else { return }
                    if owner != nil { retries.retryNow() } else { offlineDictations = [] }
                }
            },
            Task { [weak self, access] in
                var blocked = false
                var limit = Duration.zero
                for await state in Observations({ access.state }) {
                    guard case .available(let allowance) = state else {
                        blocked = blocked || state.blocksDictation
                        continue
                    }
                    if !allowance.isExhausted, blocked || allowance.limit > limit { self?.retries.retryNow() }
                    blocked = allowance.isExhausted
                    limit = allowance.limit
                }
            },
            Task { [weak self, access] in
                var connected = true
                for await path in NWPathMonitor() {
                    let satisfied = path.status == .satisfied
                    if satisfied, !connected {
                        access.refreshInBackground()
                        self?.retries.retryNow()
                    }
                    connected = satisfied
                }
            },
        ]
        retries.retryNow()
    }

    func retryInBackground() async {
        dataStore.refreshAccount()
        let deadline = ContinuousClock.now + Self.accountWait
        while !dataStore.canSettleDictations, ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
        }
        await retries.retryAndWait()
    }

    func begin(id: UUID = UUID(), dictation makeDictation: @MainActor (DictationRequest, Task<OnlyMyVoice?, Never>) -> GrantedDictation) async throws -> LiveDictation {
        let partition = dataStore.partitionID
        let owner = dataStore.partitionOwner
        let profile = Task { await self.voice() }
        let planned = await plannedCapture()
        let sessionOwner = owner == nil && dataStore.library != nil ? await access.sessionOwner : nil
        guard owner == nil || dataStore.partitionID == partition else { throw CancellationError() }
        let settings = settings()
        let request = planned.map { DictationRequest(plan: $0.plan, fallbackStyle: settings.style) } ?? settings
        let plan = try planned?.plan ?? .local(languages: settings.languages, dictionary: settings.vocabulary, style: settings.style)
        var entry = DictationEntry(
            id: id, startedAt: .now, archive: planned?.plan.archiveEnabled == true ? .library : .local,
            owner: dataStore.partitionOwner ?? planned?.account.map(AccountPartition.name(ownerID:)),
            state: .writing, lease: .current(launch: launch)
        )
        if entry.owner == nil {
            switch sessionOwner {
            case .verified(let account): entry.owner = account
            case .cached(let account): entry.pendingOwner = account
            case nil: break
            }
        }
        try app.inbox.save(entry)
        let original: OriginalAudioWriter
        do {
            original = try OriginalAudioWriter(DictationCaptureWriter.detached(
                id: id, plan: plan, source: UnifiedDictationLibrary.source, expectedAccount: planned?.account,
                folder: app.inbox.captureFolder(id), capacityBytes: DictationInbox.capacityBytes
            ))
        } catch {
            remove(entry, in: app)
            throw error
        }
        let dictation = LiveDictation(entry: entry, original: original, dictation: makeDictation(request, profile), request: request)
        dictation.beat = Task { [weak self, weak dictation] in
            while true {
                do { try await Task.sleep(for: Self.beatInterval) } catch { return }
                guard let self, let dictation, !dictation.isClosed else { return }
                dictation.entry.lease.beat = ProcessInfo.processInfo.systemUptime
                save(dictation.entry, in: app)
            }
        }
        return dictation
    }

    func stop(_ dictation: LiveDictation, duration: Duration) -> @MainActor () async -> DictationOutcome? {
        guard !dictation.isClosed else { return { nil } }
        dictation.entry.durationMilliseconds = Int(duration / .milliseconds(1))
        do { try dictation.entry.reserveSend(after: 0, in: app.inbox) } catch {
            report("Live send could not be counted", error: error, entry: dictation.entry)
        }
        return { await self.finish(dictation, duration: duration) }
    }

    private func finish(_ dictation: LiveDictation, duration: Duration) async -> DictationOutcome? {
        await dictation.inputDrain?.value
        guard !dictation.isClosed else { return nil }
        work.begin()
        defer { work.end() }
        let isShort = duration < Self.shortestDictation
        let sealing = dictation.seal()
        let outcome = await dictation.dictation.finish { sent in
            guard !isShort else { throw DictationLibraryError.noAudio }
            let url = try await sealing.value
            guard !dictation.isClosed else { throw CancellationError() }
            try dictation.entry.reserveSend(after: sent, in: self.app.inbox)
            return url
        }
        guard !dictation.isClosed else { return nil }
        dictation.entry.apply(outcome)
        if isShort, dictation.entry.result == nil { dictation.entry.disposition = .complete }
        save(dictation.entry, in: app)
        close(dictation)
        return outcome
    }

    func cancel(_ dictation: LiveDictation) {
        guard !dictation.isClosed else { return }
        dictation.entry.disposition = .canceled
        save(dictation.entry, in: app)
        Task { await dictation.dictation.cancel() }
        close(dictation)
    }

    func abandon(_ dictation: LiveDictation) {
        guard !dictation.isClosed else { return }
        Task { await dictation.dictation.cancel() }
        close(dictation)
    }

    func recover(_ recording: OfflineDictation) throws {
        guard recording.partition == dataStore.partitionID, let owner = dataStore.partitionOwner,
              var entry = app.inbox.entry(recording.id), entry.owner == nil, entry.pendingOwner == nil,
              DictationInbox.isAdoptable(entry, launch: launch, after: app.abandonedAfter) else {
            throw DictationLibraryError.accountChanged
        }
        entry.owner = owner
        entry.archive = .local
        try app.inbox.save(entry)
        retries.retryNow()
    }

    func transcribeAgain(_ id: UUID) async throws {
        defer { access.refreshInBackground() }
        if let source = sources.first(where: { $0.inbox.entry(id) != nil }), busy.insert(id).inserted {
            defer { busy.remove(id) }
            guard var entry = source.inbox.entry(id) else { return }
            switch await settle(entry, in: source) {
            case .done: return
            case .later: throw DictationLibraryError.accountUnavailable
            case .needsText:
                if let failure = await send(&entry, in: source) { throw failure }
                guard entry.result != nil else { throw AudioArchiveError.noSpeech }
                return
            }
        }
        guard retries.claim(id) else { return }
        defer { retries.release(id) }
        try await dataStore.retranscribe(id, request: settings()) { [access, voice] original, request in
            let outcome = await GrantedDictation.transcribe(original: original, request: request, grants: access, voice: await voice())
            if let failure = outcome.failure { throw failure }
            guard let result = outcome.spoken else { throw AudioArchiveError.noSpeech }
            return result
        }
        onRecorded()
    }

    private func plannedCapture() async -> (plan: DictationPlan, account: String?)? {
        do { return try await dataStore.openedLibrary()?.capturePlan(context: .prose) } catch {
            report("Library capture plan unavailable", error: error)
            return nil
        }
    }

    private func currentRequest() async -> DictationRequest {
        let settings = settings()
        return await plannedCapture().map { DictationRequest(plan: $0.plan, fallbackStyle: settings.style) } ?? settings
    }

    private func close(_ dictation: LiveDictation) {
        dictation.isClosed = true
        dictation.beat?.cancel()
        if dictation.entry.durationMilliseconds == nil {
            dictation.entry.durationMilliseconds = Int(Date.now.timeIntervalSince(dictation.entry.startedAt) * 1_000)
        }
        busy.insert(dictation.id)
        work.begin()
        Task {
            defer { work.end() }
            do { _ = try await dictation.seal().value } catch DictationLibraryError.noAudio {} catch {
                if error is IncompleteLibraryCapture, dictation.entry.disposition != .canceled, dictation.entry.result == nil {
                    dictation.entry.disposition = .incomplete
                }
                report("Original audio could not be sealed", error: error, entry: dictation.entry)
            }
            dictation.entry.state = .ready
            save(dictation.entry, in: app)
            let settlement = await settle(dictation.entry, in: app)
            busy.remove(dictation.id)
            if settlement != .done { retries.retryLater() }
        }
    }

    private func pass() async -> Bool {
        passing.begin()
        defer { passing.end() }
        let owner = dataStore.partitionOwner
        var waiting = sources.flatMap { source in source.inbox.entries().map { (source: source, entry: $0) } }
            .filter { $0.entry.lease.launch != launch || $0.entry.state == .ready }
            .sorted { $0.entry.startedAt > $1.entry.startedAt }
        var stillWaiting = false
        if let owner {
            for index in waiting.indices {
                let (source, entry) = waiting[index]
                guard source.inbox.root == app.inbox.root, entry.owner == nil, let pending = entry.pendingOwner,
                      !busy.contains(entry.id), DictationInbox.isAdoptable(entry, launch: launch, after: source.abandonedAfter) else { continue }
                var resolved = entry
                resolved.pendingOwner = nil
                if pending == owner { resolved.owner = owner }
                do {
                    try app.inbox.save(resolved)
                    waiting[index].entry = resolved
                } catch {
                    report("Could not resolve the offline recording account", error: error, entry: entry)
                    stillWaiting = true
                }
            }
        }
        offlineDictations = waiting.compactMap { source, entry in
            guard owner != nil, source.inbox.root == app.inbox.root, entry.owner == nil, entry.pendingOwner == nil,
                  DictationInbox.isAdoptable(entry, launch: launch, after: source.abandonedAfter) else { return nil }
            return OfflineDictation(id: entry.id, startedAt: entry.startedAt, partition: dataStore.partitionID)
        }
        guard dataStore.canSettleDictations else {
            if !waiting.isEmpty { dataStore.refreshAccount() }
            return !waiting.isEmpty
        }
        for (source, found) in waiting where found.owner == owner {
            guard busy.insert(found.id).inserted else { continue }
            defer { busy.remove(found.id) }
            guard var entry = source.inbox.entry(found.id) else { continue }
            guard DictationInbox.isAdoptable(entry, launch: launch, after: source.abandonedAfter) else {
                stillWaiting = true
                continue
            }
            if entry.disposition == nil, entry.result == nil, entry.lastSentAt == nil, (entry.uncertainDispatches ?? 0) == 0 {
                entry.disposition = .incomplete
                do { try source.inbox.save(entry) } catch {
                    report("Recovered recording could not be marked for manual transcription", error: error, entry: entry)
                    stillWaiting = true
                    continue
                }
            }
            switch await settle(entry, in: source) {
            case .done: continue
            case .later: stillWaiting = true
            case .needsText:
                guard Self.maySendAgain(entry) else {
                    remove(entry, in: source)
                    continue
                }
                guard hasMinutes(for: entry), !Self.isBeforeLastSend(entry) else {
                    stillWaiting = true
                    continue
                }
                guard let failure = await send(&entry, in: source) else { continue }
                stillWaiting = stillWaiting || source.inbox.entry(entry.id) != nil
                if failure is CancellationError || AccessFailure(in: failure) != nil { return true }
            }
        }
        return stillWaiting
    }

    private func settle(_ entry: DictationEntry, in source: DictationInboxSource) async -> Settlement {
        guard dataStore.canSettleDictations, entry.owner == dataStore.partitionOwner else { return .later }
        do {
            do { try await importAudio(of: entry, from: source) } catch DictationLibraryError.noAudio {
                guard entry.owner == dataStore.partitionOwner else { return .later }
                if let result = entry.result {
                    guard dataStore.record(text: result.text, unfilteredText: result.unfilteredText, createdAt: entry.startedAt) != nil else {
                        throw AudioArchiveError.transcriptNotSaved
                    }
                    onRecorded()
                }
                remove(entry, in: source)
                return .done
            }
            switch entry.disposition {
            case .complete:
                if let result = entry.result {
                    try await dataStore.recordTranscript(result, for: entry)
                    onRecorded()
                } else {
                    dataStore.hideRecording(entry.id)
                }
            case .canceled, .incomplete: break
            case .neverDispatched, .uncertainDispatch, nil:
                guard try !dataStore.needsTranscript(entry.id) else { return .needsText }
            }
            remove(entry, in: source)
            return .done
        } catch {
            if reported.insert(entry.id).inserted { report("Dictation could not be saved yet", error: error, entry: entry) }
            return .later
        }
    }

    private func importAudio(of entry: DictationEntry, from source: DictationInboxSource) async throws {
        let folder = source.inbox.captureFolder(entry.id)
        if FileManager.default.fileExists(atPath: folder.appending(path: "capture.json").path) {
            try await Self.seal(folder)
        } else if entry.archive == .local, try !dataStore.hasRecording(entry.id) {
            throw DictationLibraryError.noAudio
        }
        try await dataStore.importCapture(entry, folder: folder, source: source.name)
    }

    @concurrent private static func seal(_ folder: URL) async throws {
        do { _ = try DictationCaptureWriter.sealedOriginal(in: folder) } catch CocoaError.fileReadNoSuchFile { throw DictationLibraryError.noAudio }
    }

    private func send(_ entry: inout DictationEntry, in source: DictationInboxSource) async -> (any Error)? {
        guard retries.claim(entry.id) else { return CancellationError() }
        defer { retries.release(entry.id) }
        let original: URL
        do { original = try await dataStore.audioFile(for: entry.id) } catch {
            report("Saved dictation could not be read", error: error, entry: entry)
            return error
        }
        let request = await currentRequest()
        let voice = await voice()
        guard entry.owner == dataStore.partitionOwner else { return DictationLibraryError.accountChanged }
        let unsent = entry
        let sent = entry.sends
        do { try entry.reserveSend(after: sent, in: source.inbox) } catch {
            report("Resend could not be saved", error: error, entry: entry)
            return error
        }
        let outcome = await GrantedDictation.transcribe(original: original, request: request, grants: access, voice: voice)
        guard outcome.disposition != .canceled else { return CancellationError() }
        entry = unsent
        entry.apply(outcome)
        if outcome.uncertainDispatches == 0 { entry.lastSentAt = unsent.lastSentAt }
        entry.uncertainDispatches = sent + outcome.uncertainDispatches
        save(entry, in: source)
        guard let failure = outcome.failure else {
            access.refreshInBackground()
            note("Saved dictation transcribed", entry: entry)
            if await settle(entry, in: source) != .done { retries.retryLater() }
            return nil
        }
        report("Saved dictation was not transcribed", error: failure, entry: entry)
        if !Self.maySendAgain(entry) || Self.isPermanent(failure) { remove(entry, in: source) }
        return failure
    }

    private func hasMinutes(for entry: DictationEntry) -> Bool {
        guard case .available(let allowance) = access.state, allowance.resetsAt > .now else { return true }
        return !allowance.isExhausted && allowance.remaining >= .milliseconds(entry.durationMilliseconds ?? 0)
    }

    private static func isPermanent(_ failure: any Error) -> Bool {
        switch failure {
        case AccessTranscriptionError.recordingTooLong, AccessTranscriptionError.unsupportedAudio: true
        default: false
        }
    }

    private static func maySendAgain(_ entry: DictationEntry) -> Bool {
        entry.sends < maximumUncertainDispatches
    }

    private static func isBeforeLastSend(_ entry: DictationEntry) -> Bool {
        guard entry.sends == maximumUncertainDispatches - 1, let sentAt = entry.lastSentAt else { return false }
        return (0..<pauseBeforeLastSend).contains(Date.now.timeIntervalSince(sentAt))
    }

    private func save(_ entry: DictationEntry, in source: DictationInboxSource) {
        do { try source.inbox.save(entry) } catch { report("Unfinished dictation could not be saved", error: error, entry: entry) }
    }

    private func remove(_ entry: DictationEntry, in source: DictationInboxSource) {
        do { try source.inbox.remove(entry.id) } catch { report("Finished dictation could not be removed", error: error, entry: entry) }
        note("Dictation settled", entry: entry)
    }

    private static func metadata(_ entry: DictationEntry?) -> [String: String] {
        guard let entry else { return [:] }
        return ["recording_id": entry.id.uuidString, "disposition": entry.disposition?.rawValue ?? "none", "archive": entry.archive.rawValue,
                "uncertain_dispatches": String(entry.sends)]
    }

    private func note(_ message: StaticString, entry: DictationEntry) {
        #if os(iOS)
        CrashReporting.breadcrumb(message, category: "recovery", metadata: Self.metadata(entry))
        #else
        AppDiagnostics.info(message, category: "recovery", metadata: Self.metadata(entry))
        #endif
    }

    private func report(_ message: StaticString, error: any Error, entry: DictationEntry? = nil) {
        #if os(iOS)
        CrashReporting.capture(message: message, context: "recovery", error: error, metadata: Self.metadata(entry))
        #else
        AppDiagnostics.error(message, category: "recovery", metadata: Self.metadata(entry), error: error)
        #endif
    }
}
