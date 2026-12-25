import SpeakerRecognition
import DictationLibrary
import Foundation
import Observation
import SpeechKit

enum DictationProfileSource: Equatable {
    case sharedProfile(DictationProfile)
    case unverifiedProfile
    case localSettings
}

enum SpokenLanguagesOwner: Equatable {
    enum Unavailable: Equatable {
        case checking
        case signedOut
        case unreachable
    }

    case local
    case profile([String])
    case unavailable(Unavailable)

    func languages(local: [String]) -> [String] {
        switch self {
        case .local: local
        case .profile(let languages): languages
        case .unavailable: []
        }
    }

    func edit(_ languages: [String]) -> SpokenLanguagesEdit {
        switch self {
        case .local: languages.isEmpty ? .ignored : .local(languages)
        case .profile: .profile(languages)
        case .unavailable: .ignored
        }
    }
}

enum SpokenLanguagesEdit: Equatable {
    case local([String])
    case profile([String])
    case ignored
}

struct DictationLibraryBackend {
    let makeStore: @MainActor (_ rootDirectory: URL) throws -> DictationLibraryStore
    let makeArchive: @MainActor (_ rootDirectory: URL) throws -> DictationArchive
    var syncsHistory = false

    static let iCloud = DictationLibraryBackend(
        makeStore: { try UnifiedDictationLibrary.makeStore(rootDirectory: $0, recent: UnifiedDictationLibrary.hostRecentSharing) },
        makeArchive: { root in
            try DictationArchive(
                directory: root.appendingPathComponent("UnifiedDictationArchive", isDirectory: true),
                capacityBytes: 64 * 1_024 * 1_024 * 1_024, containerIdentifier: MumlaDataStore.cloudContainerIdentifier
            )
        },
        syncsHistory: true
    )
}

@MainActor
@Observable
final class UnifiedDictationLibrary {
    let store: DictationLibraryStore
    private let makeArchive: @MainActor (URL) throws -> DictationArchive
    let rootDirectory: URL
    private(set) var profile: DictationProfile?
    private(set) var profileState: DictationProfileState = .unverified
    @ObservationIgnored private lazy var profileWriter = DictationProfileWriter(remote: store) { [weak self] account in
        await self?.profileSaved(account: account)
    }
    private var captures: [UUID: DictationCaptureWriter] = [:]
    private var historyResults: [UUID: DictationResultVersion] = [:]
    private var plans: [UUID: (plan: DictationPlan, account: String?)] = [:]
    private var adopted: [UUID: URL] = [:]
    private var archivalConsentKnown = UserDefaults.standard.bool(forKey: CloudKitEnvironment.directoryName("dictationArchiveConsent"))
    private(set) var accountSession: DictationAccountSession?
    private var archiveSave: Bool?
    @ObservationIgnored private var creatingProfile: DictationAccountSession?
    let archiveRoleEnabled = UserDefaults.standard.bool(forKey: "dictationArchiveRoleEnabled")
    @ObservationIgnored private var publicationRequested = false
    @ObservationIgnored private var lastOutcomeStatus: DictationPublicationStatus?
    @ObservationIgnored private var publicationTask: Task<DictationPublicationStatus, any Error>?
    @ObservationIgnored private let background: any DictationBackgroundExecution
    @ObservationIgnored private lazy var work = DictationLibraryWork(background: background) { [weak self] in
        self?.publicationTask?.cancel()
    }
    private var accountTask: Task<Void, Never>?
    private var outcomeTask: Task<Void, Never>?
    private var reader: DictationArchive?
    private let languages: @MainActor () -> [String]
    private let vocabulary: @MainActor () -> [String]
    private let transcriptStyle: @MainActor () -> TranscriptStyle
    private let onAccountChange: @MainActor (DictationAccountSession?) -> Void
    private let onCapturesChanged: @MainActor () -> Void

    static func makeStore(rootDirectory: URL, recent: DictationRecentSharing?) throws -> DictationLibraryStore {
        try DictationLibraryStore(
            directory: rootDirectory.appendingPathComponent("UnifiedDictation", isDirectory: true),
            source: Self.source, capacityBytes: 512 * 1_024 * 1_024, containerIdentifier: MumlaDataStore.cloudContainerIdentifier,
            recent: recent
        )
    }

    nonisolated static var hostRecentSharing: DictationRecentSharing? {
        #if os(iOS)
        guard let configuration = RecentSharingConfiguration(bundle: .main) else { return nil }
        return .reader(groupIdentifier: configuration.groupIdentifier, environment: configuration.environment)
        #else
        nil
        #endif
    }

    init(store: DictationLibraryStore,
         makeArchive: @escaping @MainActor (URL) throws -> DictationArchive = DictationLibraryBackend.iCloud.makeArchive,
         rootDirectory: URL,
         background: any DictationBackgroundExecution,
         languages: @escaping @MainActor () -> [String],
         vocabulary: @escaping @MainActor () -> [String],
         transcriptStyle: @escaping @MainActor () -> TranscriptStyle,
         onAccountChange: @escaping @MainActor (DictationAccountSession?) -> Void,
         onCapturesChanged: @escaping @MainActor () -> Void) {
        self.background = background
        self.store = store
        self.makeArchive = makeArchive
        self.rootDirectory = rootDirectory
        self.languages = languages
        self.vocabulary = vocabulary
        self.transcriptStyle = transcriptStyle
        self.onAccountChange = onAccountChange
        self.onCapturesChanged = onCapturesChanged
        accountTask = Task { [weak self] in
            for await session in await store.accountEvents() {
                guard let self else { return }
                applyAccountSession(session)
            }
        }
        outcomeTask = Task { [weak self] in
            for await outcome in await store.publicationOutcomes() {
                guard let self else { return }
                await received(outcome)
            }
        }
    }

    func refresh() async {
        do {
            _ = try await store.refresh()
            let session = store.accountSession()
            let state = await store.profileState()
            if let session { try store.validateAccountSession(session) }
            guard store.accountSession() == session else { throw DictationLibraryError.accountChanged }
            applyAccountSession(session)
            applyProfileState(state)
            try await publish()
        } catch {
            profileState = await store.profileState()
            if !(error is CancellationError) { notice("Dictation library refresh failed", metadata: DiagnosticError(error).metadata) }
        }
    }

    private func applyProfileState(_ state: DictationProfileState) {
        profileState = state
        switch state {
        case .ready(let snapshot):
            profile = snapshot.profile
            archivalConsentKnown = snapshot.profile.archiveEnabled
            UserDefaults.standard.set(snapshot.profile.archiveEnabled, forKey: CloudKitEnvironment.directoryName("dictationArchiveConsent"))
        case .absent:
            profile = nil
            createProfile()
        case .unverified, .unavailable: break
        }
    }

    private func createProfile() {
        guard let accountSession, creatingProfile != accountSession else { return }
        creatingProfile = accountSession
        let creation = profileWriter.createIfAbsent(newProfile(), account: accountSession)
        Task {
            guard case .failure(let error) = await creation.result, creatingProfile == accountSession else { return }
            creatingProfile = nil
            notice("Dictation profile creation failed", metadata: DiagnosticError(error).metadata)
        }
    }

    private func newProfile() -> DictationProfile {
        DictationProfile(languages: languages(), dictionary: vocabulary())
    }

    var sharesDictations: Bool { archiveSave ?? profile?.archiveEnabled ?? true }

    func setSharesDictations(_ enabled: Bool) {
        guard let accountSession else { return }
        archiveSave = enabled
        let store = store
        let save = profileWriter.submit(.archiveEnabled(enabled), account: accountSession, creatingFrom: newProfile())
        Task {
            if !enabled {
                do { try await store.setRecentSharingEnabled(false, session: accountSession) }
                catch { notice("Recent dictation sharing change failed", metadata: DiagnosticError(error).metadata) }
            }
            let result = await save.result
            if enabled, case .success = result, self.accountSession == accountSession, archiveSave == true {
                do { try await store.setRecentSharingEnabled(true, session: accountSession) }
                catch { notice("Recent dictation sharing change failed", metadata: DiagnosticError(error).metadata) }
            }
            guard self.accountSession == accountSession, archiveSave == enabled else { return }
            archiveSave = nil
            if case .failure(let error) = result { notice("Dictation sharing change failed", metadata: DiagnosticError(error).metadata) }
        }
    }

    private func received(_ outcome: DictationPublicationOutcome) async {
        let previous = lastOutcomeStatus
        if let status = outcome.status { lastOutcomeStatus = status }
        logPublication(outcome, previous: previous)
        if outcome.trigger == .request || outcome.status.map({ $0.pendingCaptureCount < (previous?.pendingCaptureCount ?? .max) }) == true {
            onCapturesChanged()
        }
        let session = accountSession
        let state = await store.profileState()
        guard store.accountSession() == session, accountSession == session else { return }
        applyProfileState(state)
    }

    private func applyAccountSession(_ session: DictationAccountSession?) {
        guard accountSession != session else { return }
        accountSession = session
        profile = nil
        historyResults = [:]
        profileState = .unverified
        archiveSave = nil
        creatingProfile = nil
        reader = nil
        profileWriter.accountChanged()
        if let session { profileWriter.retryLanguages(account: session) }
        onAccountChange(session)
    }

    var languagesSave: SpokenLanguagesSave? { profileWriter.languagesSave }

    func updateProfile(_ edit: DictationProfileEdit, account: DictationAccountSession, creatingFrom base: DictationProfile) async throws {
        try await profileWriter.submit(edit, account: account, creatingFrom: base).value
    }

    private func profileSaved(account: DictationAccountSession) async {
        guard accountSession == account else { return }
        do { try store.validateAccountSession(account) } catch { return }
        applyProfileState(await store.profileState())
    }

    func spokenLanguagesOwner(iCloudSignedOut: Bool) -> SpokenLanguagesOwner {
        if case .saving(let languages) = profileWriter.languagesSave { return .profile(languages) }
        return Self.spokenLanguagesOwner(for: profileState, archivalConsentKnown: archivalConsentKnown, iCloudSignedOut: iCloudSignedOut)
    }

    func editSpokenLanguages(_ languages: [String], iCloudSignedOut: Bool) throws -> SpokenLanguagesEdit {
        let edit = spokenLanguagesOwner(iCloudSignedOut: iCloudSignedOut).edit(languages)
        guard case .profile(let languages) = edit else { return edit }
        guard let accountSession else {
            profileWriter.failWithoutAccount(languages)
            throw DictationLibraryError.accountUnavailable
        }
        profileWriter.saveLanguages(languages, account: accountSession)
        return edit
    }

    nonisolated static func dictationProfileSource(for state: DictationProfileState, archivalConsentKnown: Bool) -> DictationProfileSource {
        if case .ready(let snapshot) = state { return .sharedProfile(snapshot.profile) }
        return archivalConsentKnown ? .unverifiedProfile : .localSettings
    }

    nonisolated static func spokenLanguagesOwner(for state: DictationProfileState, archivalConsentKnown: Bool, iCloudSignedOut: Bool) -> SpokenLanguagesOwner {
        switch dictationProfileSource(for: state, archivalConsentKnown: archivalConsentKnown) {
        case .sharedProfile(let profile): .profile(profile.languages)
        case .localSettings: .local
        case .unverifiedProfile:
            switch state {
            case .unavailable: .unavailable(iCloudSignedOut ? .signedOut : .unreachable)
            case .absent, .unverified, .ready: .unavailable(.checking)
            }
        }
    }

    static func capabilities(style: TranscriptStyle) throws -> DictationCapabilities {
        let model = TranscriptionProviderType.dictation.libraryModelID
        return try DictationCapabilities(
            models: [model], fallbackModel: model, supportsCleanup: false,
            modelOptions: [model: ["transcribeStyle": style.rawValue]]
        )
    }

    nonisolated struct PreparedCapture: Sendable {
        let id: UUID
        let plan: DictationPlan
        let writer: DictationCaptureWriter?
        let library: UnifiedDictationLibrary
    }

    nonisolated static let source = "wisprclone"

    func capturePlan(context: DictationContext) async throws -> (plan: DictationPlan, account: String?)? {
        let frozenSession = accountSession
        let capabilities = try Self.capabilities(style: transcriptStyle())
        let state = await store.profileState()
        switch Self.dictationProfileSource(for: state, archivalConsentKnown: archivalConsentKnown) {
        case .sharedProfile:
            let plan = try await currentPlan(context: context)
            guard store.accountSession() == frozenSession, accountSession == frozenSession,
                  case .ready(let snapshot) = state else { throw DictationLibraryError.accountChanged }
            return (plan, snapshot.accountIdentifier)
        case .unverifiedProfile:
            return (DictationPlan(unverifiedProfile: DictationProfile(languages: [], dictionary: []), context: context, capabilities: capabilities), nil)
        case .localSettings:
            return nil
        }
    }

    func adoptKeyboardCapture(id: UUID, folder: URL) async throws -> URL {
        if FileManager.default.fileExists(atPath: folder.path) { _ = try await store.adopt(folder: folder) }
        guard let original = try await store.entry(for: id)?.originalURL else { throw DictationLibraryError.accountUnavailable }
        adopted[id] = original
        return original
    }

    func prepareCapture(context: DictationContext) async throws -> PreparedCapture? {
        guard let (plan, account) = try await capturePlan(context: context) else { return nil }
        let writer = plan.archiveEnabled ? try await store.beginCapture(plan: plan) : nil
        let id = writer?.id ?? UUID()
        if let writer { captures[id] = writer }
        plans[id] = (plan, account)
        return PreparedCapture(id: id, plan: plan, writer: writer, library: self)
    }

    private func currentPlan(context: DictationContext) async throws -> DictationPlan {
        try await store.makePlan(context: context, capabilities: try Self.capabilities(style: transcriptStyle()), dictionary: vocabulary())
    }

    func original(for id: UUID) async throws -> URL {
        guard let session = accountSession else { throw DictationLibraryError.accountUnavailable }
        try store.validateAccountSession(session)
        let ownership = try await store.ownership(ofCapture: id)
        try store.validateAccountSession(session)
        guard ownership != .otherAccount else { throw DictationLibraryError.accountChanged }
        if let writer = captures[id], FileManager.default.fileExists(atPath: writer.originalURL.path) { return writer.originalURL }
        if ownership != .unknown, let entry = try await store.entry(for: id), let url = entry.originalURL,
           FileManager.default.fileExists(atPath: url.path) {
            try store.validateAccountSession(session)
            return url
        }
        if Self.hostRecentSharing != nil {
            do {
                if let copy = try await recentOriginal(for: id, session: session) { return copy }
            } catch is CancellationError {
                throw CancellationError()
            } catch DictationLibraryError.accountChanged {
                throw DictationLibraryError.accountChanged
            } catch {
                notice("Recent original unavailable", metadata: DiagnosticError(error).metadata)
            }
        }
        try store.validateAccountSession(session)
        let url = try await archive().original(for: id)
        try store.validateAccountSession(session)
        return url
    }

    private func recentOriginal(for id: UUID, session: DictationAccountSession) async throws -> URL? {
        let scratch = RecentOriginalScratch(root: FileManager.default.temporaryDirectory.appendingPathComponent("RecentOriginals", isDirectory: true))
        let destination = try scratch.reserve(id)
        do {
            guard try await store.copyRecentOriginal(for: id, to: destination, session: session) else {
                scratch.discard(destination)
                return nil
            }
            try store.validateAccountSession(session)
            return destination
        } catch {
            scratch.discard(destination)
            throw error
        }
    }

    func entry(for id: UUID) async throws -> DictationArchiveEntry? {
        guard let session = accountSession else { throw DictationLibraryError.accountUnavailable }
        try store.validateAccountSession(session)
        let local = try await store.entry(for: id)
        let remote = try await archive().entry(for: id)
        try store.validateAccountSession(session)
        switch (local, remote) {
        case let (local?, remote?): return try DictationLibraryReceiver.merge(local: local, remote: remote)
        case let (local?, nil): return local
        case let (nil, remote): return remote
        }
    }

    func fullCatalog() async throws -> (entries: [DictationArchiveEntry], unpaired: [DictationResultVersion]) {
        guard let session = accountSession else { throw DictationLibraryError.accountUnavailable }
        try store.validateAccountSession(session)
        let collected = CatalogCollector()
        _ = try await archive().projectChanges(since: nil, session: session) { entries, unpaired in
            await collected.add(entries, unpaired)
        }
        var merged = Dictionary(await collected.entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for entry in try await store.unpublishedEntries() {
            merged[entry.id] = try merged[entry.id].map { try DictationLibraryReceiver.merge(local: entry, remote: $0) } ?? entry
        }
        try store.validateAccountSession(session)
        let loose = Dictionary(grouping: await collected.unpaired, by: \.captureID)
        var unpaired: [DictationResultVersion] = []
        for (id, results) in loose {
            guard let entry = merged[id] else { unpaired += results; continue }
            let known = Set(entry.results.map(\.id))
            merged[id] = DictationArchiveEntry(capture: entry.capture, results: entry.results + results.filter { !known.contains($0.id) },
                                                originalURL: entry.originalURL, published: entry.published)
        }
        try store.validateAccountSession(session)
        return (Array(merged.values), unpaired)
    }

    func localOriginals() async throws -> [VoiceHistoryRecording] {
        guard let session = accountSession else { throw DictationLibraryError.accountUnavailable }
        try store.validateAccountSession(session)
        return try await store.entries().compactMap { entry in
            guard let url = entry.originalURL, let finishedAt = entry.capture.finishedAt else { return nil }
            return VoiceHistoryRecording(url: url, startedAt: entry.capture.startedAt, finishedAt: finishedAt)
        }
    }

    func captureID(for originalURL: URL) -> UUID? {
        captures.first { $0.value.originalURL == originalURL }?.key ?? adopted.first { $0.value == originalURL }?.key
    }

    func historyResult(for captureID: UUID, text: String) -> DictationResultVersion? {
        guard let result = historyResults[captureID],
              result.text.trimmingCharacters(in: .whitespacesAndNewlines) == text.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return result
    }

    func plan(for id: UUID) async -> DictationPlan? {
        if let prepared = plans[id] { return prepared.plan }
        guard let capture = try? await store.capture(id: id) else { return nil }
        plans[id] = (capture.plan, capture.account?.accountIdentifier)
        return capture.plan
    }

    func finish(_ writer: DictationCaptureWriter) async throws {
        try await work.perform {
            do {
                _ = try await writer.finish()
                requestPublication()
            } catch DictationLibraryError.noAudio {
                notice("Dictation ended without audio", metadata: ["capture_id": writer.id.uuidString])
                throw DictationLibraryError.noAudio
            }
        }
    }

    @discardableResult
    private func requestPublication() -> Task<DictationPublicationStatus, any Error> {
        publicationRequested = true
        if let publicationTask { return publicationTask }
        work.begin()
        guard work.canPublish else {
            publicationRequested = false
            work.end()
            return Task { throw CancellationError() }
        }
        let task = Task { [self] in
            defer { publicationTask = nil; publicationRequested = false; work.end() }
            do {
                var status: DictationPublicationStatus
                repeat {
                    try Task.checkCancellation()
                    publicationRequested = false
                    status = try await performPublication()
                } while publicationRequested
                return status
            }
        }
        publicationTask = task
        return task
    }

    @discardableResult
    func publish() async throws -> DictationPublicationStatus {
        try await requestPublication().value
    }

    private func performPublication() async throws -> DictationPublicationStatus {
        try await store.publishPending()
    }

    private func logPublication(_ outcome: DictationPublicationOutcome, previous: DictationPublicationStatus?) {
        let status = outcome.status
        let failures = status?.failures ?? []
        let heldBefore = previous?.heldCaptureCount ?? 0
        let recentFailure = status?.recentSharingFailure
        let failed = outcome.error != nil || !failures.isEmpty || recentFailure != nil
        guard failed || (status.map { $0.heldCaptureCount != heldBefore } ?? false) else { return }
        var metadata = ["trigger": String(describing: outcome.trigger),
                        "duration_ms": String(Self.milliseconds(outcome.duration)),
                        "next_attempt_ms": outcome.nextAttempt.map { String(Self.milliseconds($0)) } ?? "none",
                        "pending_count": status.map { String($0.pendingCaptureCount) } ?? "unknown",
                        "held_count": status.map { String($0.heldCaptureCount) } ?? "unknown",
                        "held_before": String(heldBefore),
                        "failure_count": String(failures.count)]
        for (index, failure) in failures.prefix(3).enumerated() {
            metadata["failure_\(index + 1)_capture_id"] = failure.captureID.uuidString
            for (key, value) in DiagnosticError(failure.error).metadata { metadata["failure_\(index + 1)_\(key)"] = value }
        }
        if let recentFailure {
            for (key, value) in DiagnosticError(recentFailure).metadata { metadata["recent_\(key)"] = value }
        }
        if let error = outcome.error { metadata.merge(DiagnosticError(error).metadata) { _, new in new } }
        if failed { notice("Dictation library publication failed", metadata: metadata) }
        else { notice("Dictation library held captures changed", metadata: metadata) }
    }

    private nonisolated static func milliseconds(_ duration: Duration) -> Int64 {
        duration.components.seconds * 1_000 + duration.components.attoseconds / 1_000_000_000_000_000
    }

    private func notice(_ message: StaticString, metadata: [String: String]) {
        #if os(iOS)
        CrashReporting.breadcrumb(message, category: "dictation_library", metadata: metadata)
        #else
        AppDiagnostics.info(message, category: "dictation_library", metadata: metadata)
        #endif
    }

    private enum ResultDestination {
        case producer
        case archive(DictationArchive, DictationAccountSession)
    }

    @discardableResult
    private func recordProviderResult(destination: ResultDestination, captureID: UUID, text: String, model: String, plan: DictationPlan,
                                      delivery: DictationResultDelivery) async throws -> DictationResultVersion {
        let result = DictationResultVersion(
            id: UUID(), captureID: captureID, createdAt: .now, kind: .providerOutput,
            text: text, model: model, contextWasUsed: false, parentResultID: nil, plan: plan, delivery: delivery
        )
        work.begin()
        defer { work.end() }
        switch destination {
        case .producer:
            try await store.addResult(result)
            requestPublication()
        case .archive(let archive, let session):
            try await archive.addResult(result, session: session)
            work.begin()
            Task {
                defer { work.end() }
                do { try await archive.publishPendingResults(session: session) }
                catch { notice("Dictation library result publication failed", metadata: DiagnosticError(error).metadata) }
            }
        }
        historyResults[captureID] = result
        return result
    }

    func validateProviderCapture(_ id: UUID) async throws {
        if let prepared = plans[id], !prepared.plan.archiveEnabled {
            try Task.checkCancellation()
            guard let account = prepared.account else { throw DictationLibraryError.accountUnavailable }
            if let session = store.accountSession(), session.accountIdentifier != account { throw DictationLibraryError.accountChanged }
            return
        }
        switch try await store.ownership(ofCapture: id) {
        case .current, .awaitingVerification: try await store.validateCapture(id: id)
        case .held:
            guard let plan = await plan(for: id), plan.dictionary.isEmpty, plan.languages.isEmpty, !plan.cleanupEnabled else {
                throw DictationLibraryError.accountUnavailable
            }
        case .otherAccount: throw DictationLibraryError.accountChanged
        case .unknown: throw DictationLibraryError.invalidCapture(id)
        }
    }

    func recordProviderOutput(_ text: String, captureID: UUID, model: String) async throws {
        guard let plan = await plan(for: captureID) else { return }
        if plan.archiveEnabled {
            try await recordProviderResult(destination: .producer, captureID: captureID, text: text, model: model, plan: plan, delivery: .selected)
        }
        try await validateProviderCapture(captureID)
        try Task.checkCancellation()
    }

    func retranscribe(_ id: UUID, using transcriber: AccessTranscriber) async throws
        -> (result: DictationResultVersion, source: String, unfilteredText: String?)
    {
        guard let session = accountSession else { throw DictationLibraryError.accountUnavailable }
        try store.validateAccountSession(session)
        let destination: ResultDestination
        switch try await store.ownership(ofCapture: id) {
        case .current, .awaitingVerification, .held: destination = .producer
        case .unknown: destination = .archive(try archive(), session)
        case .otherAccount: throw DictationLibraryError.accountChanged
        }
        guard let entry = try await entry(for: id) else { throw DictationLibraryError.invalidCapture(id) }
        let plan = profile != nil ? try await currentPlan(context: entry.capture.plan.context) : entry.capture.plan
        let wav = try await OriginalAudio.providerWAV(from: original(for: id), fileType: .caf)
        try store.validateAccountSession(session)
        try Task.checkCancellation()
        let transcript = try await transcriber.transcribe(wav: wav, languageHints: plan.languages, customVocabulary: plan.dictionary,
                                                          style: TranscriptStyle(plan: plan, fallback: transcriptStyle()))
        let result = try await recordProviderResult(destination: destination, captureID: id, text: transcript.text,
                                                    model: TranscriptionProviderType.dictation.batchResultModelID, plan: plan,
                                                    delivery: .retranscription)
        try store.validateAccountSession(session)
        try Task.checkCancellation()
        onCapturesChanged()
        return (result, entry.capture.source, transcript.unfilteredText)
    }

    func reseedRetainedLibrary() async throws {
        guard let session = accountSession else { throw DictationLibraryError.accountUnavailable }
        try store.validateAccountSession(session)
        _ = try await store.reseedPublication(session: session)
        try store.validateAccountSession(session)
        let report = try await archive().reseedPublication(session: session)
        guard report.missingOriginalCaptureIDs.isEmpty else {
            throw SpeechKitError.invalidRequest(String(localized: "Restoration is incomplete: \(report.missingOriginalCaptureIDs.count) original recordings are unavailable."))
        }
        guard report.unpairedResultCaptureIDs.isEmpty else {
            throw SpeechKitError.invalidRequest(String(localized: "Restoration is incomplete: \(report.unpairedResultCaptureIDs.count) transcripts are still waiting for their recordings."))
        }
        try await profileWriter.restoreCachedProfile(account: session).value
        try await publish()
    }

    private func retainOriginals(reader: DictationArchive, entries: [DictationArchiveEntry]) async throws {
        let currentBytes = try await CombinedArchiveExporter.allocatedBytes(at: rootDirectory)
        let missingBytes = entries.filter { $0.originalURL == nil }.reduce(Int64(0)) { $0 + ($1.capture.originalByteCount ?? 0) }
        guard currentBytes + 2 * missingBytes <= CombinedArchiveExporter.capacityBytes else {
            throw DictationLibraryError.capacityExceeded(limit: CombinedArchiveExporter.capacityBytes, used: currentBytes)
        }
        let report = try await reader.retainAllOriginals()
        guard !report.capacityExceeded, report.failures.isEmpty else {
            throw SpeechKitError.invalidRequest(String(localized: "The archival copy is incomplete: \(report.failures.count) originals could not be retained."))
        }
    }

    func exportUnifiedArchive() async throws -> URL {
        let reader = try archive()
        try await retainOriginals(reader: reader, entries: try await reader.entries())
        let export = try await reader.export(to: rootDirectory.appendingPathComponent("DictationLibraryExports", isDirectory: true))
        let pending = export.manifest.completeness.unpairedResultCaptureIDs?.count ?? 0
        guard pending == 0 else { throw UnifiedArchiveIncomplete(pendingCaptureCount: pending) }
        return export.directory
    }

    func archive() throws -> DictationArchive {
        if let reader { return reader }
        let reader = try makeArchive(rootDirectory)
        self.reader = reader
        return reader
    }
}

nonisolated struct UnifiedArchiveIncomplete: LocalizedError, Equatable {
    let pendingCaptureCount: Int
    var errorDescription: String? {
        String(localized: "The archive is incomplete: \(pendingCaptureCount) transcripts are still waiting for their recordings. The last complete backup is kept.")
    }
}

private actor CatalogCollector {
    private(set) var entries: [DictationArchiveEntry] = []
    private(set) var unpaired: [DictationResultVersion] = []

    func add(_ entries: [DictationArchiveEntry], _ unpaired: [DictationResultVersion]) {
        self.entries += entries
        self.unpaired += unpaired
    }
}

extension DictationProfile {
    init(languages: [String], dictionary: [String]) {
        self.init(
            archiveEnabled: true, preferredModel: TranscriptionProviderType.dictation.libraryModelID,
            languages: languages, dictionary: dictionary, cleanupEnabled: false, outputLanguage: nil, thinkingLevel: "low"
        )
    }
}
