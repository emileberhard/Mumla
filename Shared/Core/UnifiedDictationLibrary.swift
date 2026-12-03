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
        case noSharedProfile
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

@MainActor
@Observable
final class UnifiedDictationLibrary {
    let store: DictationLibraryStore
    let rootDirectory: URL
    private(set) var profile: DictationProfile?
    private(set) var profileState: DictationProfileState = .unverified
    @ObservationIgnored private lazy var profileWriter = DictationProfileWriter(remote: store) { [weak self] account in
        await self?.profileSaved(account: account)
    }
    private var captures: [UUID: DictationCaptureWriter] = [:]
    private var historyResults: [UUID: DictationResultVersion] = [:]
    private var plans: [UUID: (plan: DictationPlan, account: String?)] = [:]
    private var archivalConsentKnown = UserDefaults.standard.bool(forKey: "dictationArchiveConsent")
    private(set) var accountSession: DictationAccountSession?
    private(set) var heldCaptures: [DictationHeldCapture] = []
    private(set) var entries: [DictationArchiveEntry] = []
    private(set) var publicationStatus: DictationPublicationStatus?
    private(set) var archiveRefreshedAt: Date?
    private(set) var lastExportURL: URL?
    var lastError: String?
    var archiveRoleEnabled: Bool {
        didSet {
            UserDefaults.standard.set(archiveRoleEnabled, forKey: "dictationArchiveRoleEnabled")
            onArchiveRoleChanged()
        }
    }
    @ObservationIgnored private var publicationRequested = false
    @ObservationIgnored private var lastOutcomeStatus: DictationPublicationStatus?
    @ObservationIgnored private var publicationError: String?
    @ObservationIgnored private var publicationTask: Task<DictationPublicationStatus, any Error>?
    @ObservationIgnored private let background: any DictationBackgroundExecution
    @ObservationIgnored private lazy var work = DictationLibraryWork(background: background) { [weak self] in
        self?.publicationTask?.cancel()
    }
    private var accountTask: Task<Void, Never>?
    private var outcomeTask: Task<Void, Never>?
    private var reader: DictationArchive?
    private let vocabulary: @MainActor () -> [String]
    private let onAccountChange: @MainActor (DictationAccountSession?) -> Void
    private let onCapturesChanged: @MainActor () -> Void
    private let onExportRequested: @MainActor () async throws -> URL
    private let onArchiveRoleChanged: @MainActor () -> Void

    static func makeStore(rootDirectory: URL) throws -> DictationLibraryStore {
        try DictationLibraryStore(
            directory: rootDirectory.appendingPathComponent("UnifiedDictation", isDirectory: true),
            source: "wisprclone", capacityBytes: 512 * 1_024 * 1_024, containerIdentifier: MumlaDataStore.cloudContainerIdentifier
        )
    }

    init(store: DictationLibraryStore,
         rootDirectory: URL,
         background: any DictationBackgroundExecution,
         vocabulary: @escaping @MainActor () -> [String],
         onAccountChange: @escaping @MainActor (DictationAccountSession?) -> Void,
         onCapturesChanged: @escaping @MainActor () -> Void,
         onExportRequested: @escaping @MainActor () async throws -> URL,
         onArchiveRoleChanged: @escaping @MainActor () -> Void) {
        self.background = background
        self.store = store
        self.rootDirectory = rootDirectory
        self.vocabulary = vocabulary
        self.onAccountChange = onAccountChange
        self.onCapturesChanged = onCapturesChanged
        self.onExportRequested = onExportRequested
        self.onArchiveRoleChanged = onArchiveRoleChanged
        archiveRoleEnabled = UserDefaults.standard.bool(forKey: "dictationArchiveRoleEnabled")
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
            heldCaptures = try await unassignedCaptures()
            for entry in try await store.entries() where plans[entry.id] == nil {
                plans[entry.id] = (entry.capture.plan, session?.accountIdentifier)
            }
            publicationStatus = try await publish()
            heldCaptures = try await unassignedCaptures()
            lastError = nil
        } catch {
            profileState = await store.profileState()
            publicationStatus = try? await store.status()
            if !(error is CancellationError) { lastError = error.localizedDescription }
        }
    }

    private func unassignedCaptures() async throws -> [DictationHeldCapture] {
        try await store.heldCaptures().filter { $0.reason == .unverifiedPlan }
    }

    private func applyProfileState(_ state: DictationProfileState) {
        profileState = state
        switch state {
        case .ready(let snapshot):
            profile = snapshot.profile
            archivalConsentKnown = snapshot.profile.archiveEnabled
            UserDefaults.standard.set(snapshot.profile.archiveEnabled, forKey: "dictationArchiveConsent")
        case .absent: profile = nil
        case .unverified, .unavailable: break
        }
    }

    private func received(_ outcome: DictationPublicationOutcome) async {
        let previous = lastOutcomeStatus
        if let status = outcome.status {
            lastOutcomeStatus = status
            publicationStatus = status
        }
        logPublication(outcome, previous: previous)
        if outcome.trigger == .request || outcome.status.map({ $0.pendingCaptureCount < (previous?.pendingCaptureCount ?? .max) }) == true {
            onCapturesChanged()
        }
        if let error = outcome.error {
            lastError = error.localizedDescription
            publicationError = lastError
        } else if let publicationError, lastError == publicationError {
            lastError = nil
            self.publicationError = nil
        }
        let session = accountSession
        let state = await store.profileState()
        guard store.accountSession() == session, accountSession == session else { return }
        applyProfileState(state)
        if let status = outcome.status, status.heldCaptureCount != previous?.heldCaptureCount ?? 0 {
            do { heldCaptures = try await unassignedCaptures() }
            catch { lastError = error.localizedDescription }
        }
    }

    private func applyAccountSession(_ session: DictationAccountSession?) {
        guard accountSession != session else { return }
        accountSession = session
        profile = nil
        historyResults = [:]
        profileState = .unverified
        entries = []
        archiveRefreshedAt = nil
        lastExportURL = nil
        publicationStatus = nil
        lastError = nil
        reader = nil
        profileWriter.accountChanged()
        onAccountChange(session)
    }

    var languagesSave: SpokenLanguagesSave? { profileWriter.languagesSave }

    func retrySpokenLanguages() {
        guard profileWriter.retryLanguages(account: accountSession) == nil else { return }
        Task {
            await refresh()
            profileWriter.retryLanguages(account: accountSession)
        }
    }

    func updateProfile(_ edit: DictationProfileEdit, account: DictationAccountSession, creatingFrom base: DictationProfile) async throws {
        try await profileWriter.submit(edit, account: account, creatingFrom: base).value
    }

    private func profileSaved(account: DictationAccountSession) async {
        guard accountSession == account else { return }
        do { try store.validateAccountSession(account) } catch { return }
        applyProfileState(await store.profileState())
        publicationStatus = try? await store.status()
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
            case .absent: .unavailable(.noSharedProfile)
            case .unavailable: .unavailable(iCloudSignedOut ? .signedOut : .unreachable)
            case .unverified, .ready: .unavailable(.checking)
            }
        }
    }

    func reconcileHeldCapture(_ id: UUID, expectedAccount: DictationAccountSession) async throws {
        try await store.reconcileHeldCapture(id: id, session: expectedAccount)
        heldCaptures = try await unassignedCaptures()
        publicationStatus = try await publish()
    }

    static func capabilities() throws -> DictationCapabilities {
        let model = TranscriptionProviderType.dictation.libraryModelID
        return try DictationCapabilities(
            models: [model], fallbackModel: model, supportsCleanup: false,
            modelOptions: [model: ["transcribeStyle": "clean"]]
        )
    }

    nonisolated struct PreparedCapture: Sendable {
        let id: UUID
        let plan: DictationPlan
        let writer: DictationCaptureWriter?
        let library: UnifiedDictationLibrary
    }

    func prepareCapture(context: DictationContext) async throws -> PreparedCapture? {
        let frozenSession = accountSession
        let capabilities = try Self.capabilities()
        let state = await store.profileState()
        let plan: DictationPlan
        var account: String?
        switch Self.dictationProfileSource(for: state, archivalConsentKnown: archivalConsentKnown) {
        case .sharedProfile:
            plan = try await currentPlan(context: context)
            guard store.accountSession() == frozenSession, accountSession == frozenSession,
                  case .ready(let snapshot) = state else { throw DictationLibraryError.accountChanged }
            account = snapshot.accountIdentifier
        case .unverifiedProfile:
            var localProfile = DictationProfile(languages: [], dictionary: [])
            localProfile.archiveEnabled = true
            plan = DictationPlan(unverifiedProfile: localProfile, context: context, capabilities: capabilities)
        case .localSettings:
            return nil
        }
        let writer = plan.archiveEnabled ? try await store.beginCapture(plan: plan) : nil
        let id = writer?.id ?? UUID()
        if let writer { captures[id] = writer }
        plans[id] = (plan, account)
        return PreparedCapture(id: id, plan: plan, writer: writer, library: self)
    }

    private func currentPlan(context: DictationContext) async throws -> DictationPlan {
        try await store.makePlan(context: context, capabilities: try Self.capabilities(), dictionary: vocabulary())
    }

    func receivedEntries(_ entries: [DictationArchiveEntry]) {
        self.entries = entries
        archiveRefreshedAt = .now
    }

    func original(for id: UUID) async throws -> URL {
        guard let session = accountSession else { throw DictationLibraryError.accountUnavailable }
        try store.validateAccountSession(session)
        if try await store.ownership(ofCapture: id) == .otherAccount { throw DictationLibraryError.accountChanged }
        if let writer = captures[id], FileManager.default.fileExists(atPath: writer.originalURL.path) { return writer.originalURL }
        if let entry = try await store.entries().first(where: { $0.id == id }), let url = entry.originalURL,
           FileManager.default.fileExists(atPath: url.path) { return url }
        return try await archive().original(for: id)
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
        captures.first { $0.value.originalURL == originalURL }?.key
    }

    func historyResult(for captureID: UUID, text: String) -> DictationResultVersion? {
        guard let result = historyResults[captureID],
              result.text.trimmingCharacters(in: .whitespacesAndNewlines) == text.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return result
    }

    func plan(for id: UUID) -> DictationPlan? { plans[id]?.plan }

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
        do {
            let status = try await store.publishPending()
            publicationStatus = status
            return status
        } catch {
            publicationStatus = try? await store.status()
            throw error
        }
    }

    private func logPublication(_ outcome: DictationPublicationOutcome, previous: DictationPublicationStatus?) {
        let status = outcome.status
        let failures = status?.failures ?? []
        let heldBefore = previous?.heldCaptureCount ?? 0
        let failed = outcome.error != nil || !failures.isEmpty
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

    func releaseUploadedOriginals(session: DictationAccountSession) async throws {
        try store.validateAccountSession(session)
        _ = try await store.releasePublishedOriginals(finishedBefore: .now, session: session)
        publicationStatus = try await store.status()
        onCapturesChanged()
    }

    private enum ResultDestination {
        case producer
        case archive(DictationArchive, DictationAccountSession)
    }

    @discardableResult
    private func recordProviderResult(destination: ResultDestination, captureID: UUID, text: String, model: String, plan: DictationPlan) async throws -> DictationResultVersion {
        let result = DictationResultVersion(
            id: UUID(), captureID: captureID, createdAt: .now, kind: .providerOutput,
            text: text, model: model, contextWasUsed: false, parentResultID: nil, plan: plan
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
                do {
                    try await archive.publishPendingResults(session: session)
                    publicationStatus = try await store.status()
                } catch { lastError = error.localizedDescription }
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
            guard let plan = plan(for: id), plan.dictionary.isEmpty, plan.languages.isEmpty, !plan.cleanupEnabled else {
                throw DictationLibraryError.accountUnavailable
            }
        case .otherAccount: throw DictationLibraryError.accountChanged
        case .unknown: throw DictationLibraryError.invalidCapture(id)
        }
    }

    func recordProviderOutput(_ text: String, captureID: UUID, model: String) async throws {
        guard let plan = plan(for: captureID) else { return }
        if plan.archiveEnabled {
            try await recordProviderResult(destination: .producer, captureID: captureID, text: text, model: model, plan: plan)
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
        guard let entry = entries.first(where: { $0.id == id }) else { throw DictationLibraryError.invalidCapture(id) }
        let plan = profile != nil ? try await currentPlan(context: entry.capture.plan.context) : entry.capture.plan
        let wav = try await OriginalAudio.providerWAV(from: original(for: id), fileType: .caf)
        try store.validateAccountSession(session)
        try Task.checkCancellation()
        let transcript = try await transcriber.transcribe(wav: wav, languageHints: plan.languages, customVocabulary: plan.dictionary)
        let result = try await recordProviderResult(destination: destination, captureID: id, text: transcript.text,
                                                    model: TranscriptionProviderType.dictation.batchResultModelID, plan: plan)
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
        try await profileWriter.restoreCachedProfile(account: session).value
        publicationStatus = try await publish()
    }

    func exportArchive() async throws -> URL {
        guard let session = accountSession else { throw DictationLibraryError.accountUnavailable }
        let result = try await onExportRequested()
        try store.validateAccountSession(session)
        lastExportURL = result
        return result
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
        let manifest = try await reader.export(to: rootDirectory.appendingPathComponent("DictationLibraryExports", isDirectory: true))
        return manifest.directory
    }

    func archive() throws -> DictationArchive {
        if let reader { return reader }
        let reader = try DictationArchive(
            directory: rootDirectory.appendingPathComponent("UnifiedDictationArchive", isDirectory: true),
            capacityBytes: 64 * 1_024 * 1_024 * 1_024, containerIdentifier: MumlaDataStore.cloudContainerIdentifier
        )
        self.reader = reader
        return reader
    }
}

extension DictationProfile {
    init(languages: [String], dictionary: [String]) {
        self.init(
            archiveEnabled: false, preferredModel: TranscriptionProviderType.dictation.libraryModelID,
            languages: languages, dictionary: dictionary, cleanupEnabled: false, outputLanguage: nil, thinkingLevel: "low"
        )
    }
}
