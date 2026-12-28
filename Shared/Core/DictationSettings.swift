import DictationLibrary
import Foundation
import Observation
import SpeakerRecognition

@MainActor
@Observable
final class DictationSettings {
    var languages: [String] {
        didSet {
            preferences.set(DictationLanguages.encode(languages), forKey: SharedPreferenceKey.dictationLanguages)
            onChange()
        }
    }

    var voices: VoiceSelection {
        didSet {
            preferences.set(voices.rawValue, forKey: SharedPreferenceKey.voices)
            onChange()
        }
    }

    var transcriptStyle: TranscriptStyle {
        didSet {
            preferences.set(transcriptStyle.rawValue, forKey: SharedPreferenceKey.transcriptStyle)
            onChange()
        }
    }

    private(set) var voiceHistoryLearnedAt: Date?
    @ObservationIgnored var onChange: () -> Void = {}

    private let preferences = CloudPreferenceStore()
    private let access: MumlaAccess
    private let dataStore: MumlaDataStore

    init(access: MumlaAccess, dataStore: MumlaDataStore) {
        self.access = access
        self.dataStore = dataStore
        languages = DictationLanguages.stored(in: preferences)
        voices = VoiceSelection(rawValue: preferences.string(forKey: SharedPreferenceKey.voices)) ?? .onlyMine
        transcriptStyle = TranscriptStyle.stored(in: preferences)
        importLegacyVocabulary()
        preferences.observeRemoteChanges { [weak self] in self?.syncFromCloud(changedKeys: $0) }
        preferences.pushCurrentValues(keys: [SharedPreferenceKey.dictationLanguages, SharedPreferenceKey.voices, SharedPreferenceKey.transcriptStyle])
    }

    var request: DictationRequest {
        DictationRequest(languages: languages, vocabulary: dataStore.vocabularyTerms, style: transcriptStyle)
    }

    private func syncFromCloud(changedKeys: Set<String>?) {
        func changed(_ key: String) -> Bool { changedKeys?.contains(key) ?? true }

        if changed(SharedPreferenceKey.dictationLanguages),
           let synced = DictationLanguages.decode(preferences.string(forKey: SharedPreferenceKey.dictationLanguages)) {
            languages = synced
        }
        if changed(SharedPreferenceKey.customVocabulary) { importLegacyVocabulary() }
        if changed(SharedPreferenceKey.voices),
           let synced = VoiceSelection(rawValue: preferences.string(forKey: SharedPreferenceKey.voices)), synced != voices {
            voices = synced
        }
        if changed(SharedPreferenceKey.transcriptStyle) {
            let synced = TranscriptStyle.stored(in: preferences)
            if synced != transcriptStyle { transcriptStyle = synced }
        }
        if changed(SharedPreferenceKey.voiceForgottenAt) {
            Task {
                do { _ = try await voiceProfileStore() } catch {
                    Diagnostics.error("Voice profile could not be forgotten", category: "voice_filter", error: error)
                }
                onChange()
            }
        }
    }

    private func importLegacyVocabulary() {
        dataStore.importLegacyVocabulary(preferences.legacyStringValues(forKey: SharedPreferenceKey.customVocabulary))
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

    private func setSpokenLanguages(_ codes: [String]) {
        do {
            let edit = try dataStore.library?.editSpokenLanguages(codes, iCloudSignedOut: access.state.isICloudSignedOut)
                ?? dataStore.languageFallback.edit(codes)
            if case .local(let codes) = edit { languages = codes }
        } catch {
            Diagnostics.error("Spoken languages edit failed", category: "dictation_library", error: error)
        }
    }

    // MARK: - Only my voice

    var voiceHistoryTrigger: VoiceHistoryTrigger { VoiceHistoryTrigger(partition: dataStore.partitionID, voices: voices) }

    func onlyMyVoice() async -> OnlyMyVoice? {
        guard voices == .onlyMine else { return nil }
        do {
            guard let store = try await voiceProfileStore() else { return nil }
            return OnlyMyVoice(profile: try await store.profile(), store: store, startedAt: .now) { stage, error in
                Task { @MainActor in
                    Diagnostics.error("Voice filter failed; delivering everyone", category: "voice_filter",
                                      metadata: ["voice_filter_stage": stage.rawValue], error: error)
                }
            }
        } catch {
            Diagnostics.error("Voice profile unavailable", category: "voice_filter", error: error)
            return nil
        }
    }

    func learnVoiceFromHistory() async {
        guard voices == .onlyMine else { return }
        do {
            guard let outcome = try await learnedHistory() else { return }
            voiceHistoryLearnedAt = .now
            onChange()
            if outcome.unreadable > 0 {
                Diagnostics.warning("Learned voice from history with unreadable recordings", category: "voice_filter",
                                    measurements: outcome.measurements)
            } else {
                Diagnostics.info("Learned voice from history", category: "voice_filter", measurements: outcome.measurements)
            }
        } catch where error is CancellationError || Task.isCancelled {
        } catch {
            Diagnostics.error("Voice history could not be learned", category: "voice_filter", error: error)
        }
    }

    private func learnedHistory() async throws -> VoiceHistoryOutcome? {
        let partition = dataStore.partitionID
        guard let store = try await voiceProfileStore(), let window = try await store.beginHistory() else { return nil }
        let started = ContinuousClock.now
        let recordings: [VoiceHistoryRecording]
        do { recordings = try await dataStore.localOriginals() } catch DictationLibraryError.accountChanged {
            throw CancellationError()
        } catch where dataStore.partitionID != partition {
            throw CancellationError()
        }
        guard dataStore.partitionID == partition else { throw CancellationError() }
        let history = try await VoiceHistory.learn(from: recordings, in: window, decode: { try await OriginalAudio.pcm16(from: $0) })
        try Task.checkCancellation()
        guard let learned = try await store.learnHistory(history.candidates, in: window) else { return nil }
        return VoiceHistoryOutcome(checked: history.checked, learned: history.candidates.count, unreadable: history.unreadable,
                                   isTrusted: learned.isTrusted, elapsed: ContinuousClock.now - started)
    }

    func voiceProfileStatus() async -> VoiceProfileStatus? {
        do {
            guard let store = try await voiceProfileStore() else { return nil }
            return VoiceProfileStatus(try await store.profile())
        } catch {
            Diagnostics.error("Voice profile unavailable", category: "voice_filter", error: error)
            return nil
        }
    }

    func forgetMyVoice() async throws {
        defer { onChange() }
        let date = max(voiceForgottenAt ?? .distantPast, .now)
        preferences.set(date, forKey: SharedPreferenceKey.voiceForgottenAt)
        do { try await dataStore.voiceProfiles?.forget(learnedBefore: date) } catch VoiceFilterError.profileUnreadable {}
    }

    private var voiceForgottenAt: Date? { preferences.date(forKey: SharedPreferenceKey.voiceForgottenAt) }

    private func voiceProfileStore() async throws -> VoiceProfileStore? {
        guard let store = dataStore.voiceProfiles else { return nil }
        if let voiceForgottenAt { try await store.forget(learnedBefore: voiceForgottenAt) }
        return store
    }
}
