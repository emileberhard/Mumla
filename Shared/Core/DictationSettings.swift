import DictationLibrary
import Foundation
import Observation
import SpeakerRecognition

@MainActor
@Observable
final class DictationSettings {
    @ObservationIgnored var onChange: (() -> Void)?

    private let access: MumlaAccess
    private let dataStore: MumlaDataStore
    private let preferences = CloudPreferenceStore()

    var languages: [String] {
        didSet {
            preferences.set(DictationLanguages.encode(languages), forKey: SharedPreferenceKey.dictationLanguages)
            onChange?()
        }
    }

    var voices: VoiceSelection {
        didSet {
            preferences.set(voices.rawValue, forKey: SharedPreferenceKey.voices)
            onChange?()
        }
    }

    var transcriptStyle: TranscriptStyle {
        didSet {
            preferences.set(transcriptStyle.rawValue, forKey: SharedPreferenceKey.transcriptStyle)
            onChange?()
        }
    }

    private(set) var voiceChangedAt: Date?

    init(access: MumlaAccess, dataStore: MumlaDataStore) {
        self.access = access
        self.dataStore = dataStore
        languages = DictationLanguages.stored(in: preferences)
        voices = VoiceSelection(rawValue: preferences.string(forKey: SharedPreferenceKey.voices)) ?? .onlyMine
        transcriptStyle = TranscriptStyle.stored(in: preferences)
        importLegacyVocabulary()
        preferences.observeRemoteChanges { [weak self] changedKeys in
            self?.syncFromCloud(changedKeys: changedKeys)
        }
        preferences.pushCurrentValues(keys: [SharedPreferenceKey.dictationLanguages, SharedPreferenceKey.voices, SharedPreferenceKey.transcriptStyle])
    }

    var request: DictationRequest {
        DictationRequest(languages: languages, vocabulary: dataStore.vocabularyTerms, style: transcriptStyle)
    }

    // MARK: - Spoken languages

    var spokenLanguagesOwner: SpokenLanguagesOwner {
        dataStore.library?.spokenLanguagesOwner(iCloudSignedOut: access.state.isICloudSignedOut) ?? dataStore.languageFallback
    }

    var spokenLanguages: [String] {
        spokenLanguagesOwner.languages(local: languages)
    }

    func addSpokenLanguage(_ code: String) {
        guard !spokenLanguages.contains(code) else { return }
        setSpokenLanguages(spokenLanguages + [code])
    }

    func removeSpokenLanguages(_ codes: Set<String>) {
        setSpokenLanguages(spokenLanguages.filter { !codes.contains($0) })
    }

    private func setSpokenLanguages(_ languages: [String]) {
        let edit: SpokenLanguagesEdit
        do {
            edit = try dataStore.library?.editSpokenLanguages(languages, iCloudSignedOut: access.state.isICloudSignedOut)
                ?? dataStore.languageFallback.edit(languages)
        } catch {
            SharedDiagnostics.error("Spoken languages edit failed", category: "dictation_library", error: error)
            return
        }
        if case .local(let languages) = edit { self.languages = languages }
    }

    // MARK: - Only my voice

    private var voiceProfiles: VoiceProfiles { VoiceProfiles(preferences: preferences, dataStore: dataStore) }

    func onlyMyVoice(for recording: UUID) async -> OnlyMyVoice? {
        guard voices == .onlyMine else { return nil }
        do {
            return try await voiceProfiles.voice(for: recording) { stage, error in
                Task { @MainActor in
                    SharedDiagnostics.error("Voice filter failed; delivering everyone", category: "voice_filter",
                                            metadata: ["voice_filter_stage": stage.rawValue], error: error)
                }
            }
        } catch {
            SharedDiagnostics.error("Voice profile unavailable", category: "voice_filter", error: error)
            return nil
        }
    }

    func ownVoiceReference() async -> OwnVoiceReference? {
        voices == .onlyMine ? await learnedVoice() : nil
    }

    private func learnedVoice() async -> OwnVoiceReference? {
        do { return try await voiceProfiles.reference() } catch {
            SharedDiagnostics.error("Voice profile unavailable", category: "voice_filter", error: error)
            return nil
        }
    }

    var voiceUpkeepTrigger: VoiceUpkeepTrigger {
        VoiceUpkeepTrigger(partition: dataStore.partitionID, voices: voices, libraryCaughtUp: dataStore.libraryCaughtUp,
                           sharesDictations: dataStore.library?.confirmedSharesDictations == true)
    }

    func keepVoiceCurrent() async {
        var pause = Duration.seconds(60)
        while !Task.isCancelled {
            await syncVoice()
            if voices == .onlyMine, dataStore.libraryCaughtUp, await searchHistoryForVoice() { await syncVoice() }
            try? await Task.sleep(for: pause, clock: .continuous)
            pause = min(pause * 2, .seconds(3_600))
        }
    }

    @discardableResult func syncVoice() async -> Bool {
        let known = await learnedVoice()
        let isSynced: Bool
        do {
            let library = dataStore.library
            isSynced = try await voiceProfiles.sync { [weak self] in
                guard let self, voices == .onlyMine, let library, await library.verifySharesDictations() else { return false }
                return voices == .onlyMine && dataStore.library === library
            }
        } catch {
            isSynced = false
            if !(error is CancellationError), !Task.isCancelled {
                SharedDiagnostics.error("Voice could not be synced", category: "voice_filter", error: error)
            }
        }
        if await learnedVoice() != known { voiceChanged() }
        return isSynced
    }

    private func voiceChanged() {
        voiceChangedAt = .now
        onChange?()
    }

    private func searchHistoryForVoice() async -> Bool {
        do {
            guard let outcome = try await voiceProfiles.learnFromHistory() else { return false }
            voiceChanged()
            if outcome.history.unavailable > 0 {
                SharedDiagnostics.warning("Learned voice from history with unavailable recordings", category: "voice_filter",
                                          measurements: outcome.measurements)
            } else {
                SharedDiagnostics.info("Learned voice from history", category: "voice_filter", measurements: outcome.measurements)
            }
            return outcome.isTrusted
        } catch where error is CancellationError || Task.isCancelled {
        } catch {
            SharedDiagnostics.error("Voice history could not be learned", category: "voice_filter", error: error)
        }
        return false
    }

    func voiceProfileStatus() async -> VoiceProfileStatus? {
        do { return try await voiceProfiles.status() } catch {
            SharedDiagnostics.error("Voice profile unavailable", category: "voice_filter", error: error)
            return nil
        }
    }

    func forgetMyVoice() async throws -> Bool {
        let partition = dataStore.partitionID
        do {
            defer { voiceChanged() }
            try await voiceProfiles.forget()
        }
        return await syncVoice() && dataStore.partitionID == partition
    }

    // MARK: - iCloud

    private func syncFromCloud(changedKeys: Set<String>?) {
        func shouldSync(_ key: String) -> Bool {
            changedKeys?.contains(key) ?? true
        }

        if shouldSync(SharedPreferenceKey.dictationLanguages),
           let synced = DictationLanguages.decode(preferences.string(forKey: SharedPreferenceKey.dictationLanguages)) {
            languages = synced
        }
        if shouldSync(SharedPreferenceKey.customVocabulary) {
            importLegacyVocabulary()
        }
        if shouldSync(SharedPreferenceKey.voices),
           let synced = VoiceSelection(rawValue: preferences.string(forKey: SharedPreferenceKey.voices)), synced != voices {
            voices = synced
        }
        if shouldSync(SharedPreferenceKey.transcriptStyle) {
            let synced = TranscriptStyle.stored(in: preferences)
            if synced != transcriptStyle { transcriptStyle = synced }
        }
    }

    private func importLegacyVocabulary() {
        dataStore.importLegacyVocabulary(preferences.legacyStringValues(forKey: SharedPreferenceKey.customVocabulary))
    }
}
