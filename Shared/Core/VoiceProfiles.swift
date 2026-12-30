import DictationLibrary
import Foundation
import SpeakerRecognition
import VoiceLibrary

struct VoiceProfiles {
    let preferences: CloudPreferenceStore
    let dataStore: MumlaDataStore

    func voice(for recording: UUID, onFailure: @escaping @Sendable (VoiceFilterStage, DiagnosticError) -> Void) async throws -> OnlyMyVoice? {
        guard let store = dataStore.voiceProfiles else { return nil }
        return OnlyMyVoice(voice: try await store.voice(recording: recording, startedAt: .now), onFailure: onFailure)
    }

    func reference() async throws -> OwnVoiceReference? {
        try await dataStore.voiceProfiles?.profile().reference
    }

    func sync(sharesSamples: @escaping @MainActor () async -> Bool) async throws -> Bool {
        guard let store = dataStore.voiceProfiles, let sync = dataStore.voiceSync else { return false }
        let legacyForget = preferences.legacyVoiceForgottenAt
        if let legacyForget { try await store.forget(learnedBefore: legacyForget) }
        try await sync.sync { await sharesSamples() }
        if legacyForget != nil, dataStore.voiceSync === sync { preferences.removeLegacyVoiceForgottenAt() }
        return true
    }

    func learnFromHistory() async throws -> VoiceHistoryOutcome? {
        let partition = dataStore.partitionID
        guard let store = dataStore.voiceProfiles else { return nil }
        if let sync = dataStore.voiceSync, await !sync.hasReadICloud { return nil }
        guard try await !store.profile().isTrusted else { return nil }
        let started = ContinuousClock.now
        let recordings: [VoiceHistoryRecording]
        do { recordings = try await dataStore.voiceHistory() } catch DictationLibraryError.accountChanged {
            throw CancellationError()
        } catch where dataStore.partitionID != partition {
            throw CancellationError()
        }
        guard dataStore.partitionID == partition else { throw CancellationError() }
        guard let history = try await store.learn(from: recordings) else { return nil }
        return VoiceHistoryOutcome(history: history, isTrusted: try await store.profile().isTrusted, elapsed: ContinuousClock.now - started)
    }

    func status() async throws -> VoiceProfileStatus? {
        guard let store = dataStore.voiceProfiles else { return nil }
        return VoiceProfileStatus(try await store.profile())
    }

    func forget() async throws {
        guard let store = dataStore.voiceProfiles else { throw DictationLibraryError.accountUnavailable }
        do { try await store.forget(learnedBefore: .now) } catch VoiceFilterError.profileUnreadable {}
    }
}

nonisolated enum VoiceProfileStatus: Sendable {
    case learning
    case learned

    init(_ profile: VoiceProfile) { self = profile.isTrusted ? .learned : .learning }

    var title: LocalizedStringResource {
        switch self {
        case .learning: "Learning"
        case .learned: "Learned"
        }
    }
}

nonisolated struct VoiceHistoryOutcome: Sendable {
    let history: VoiceHistory
    let isTrusted: Bool
    let elapsed: Duration

    var measurements: [String: Int] {
        ["voice_history_checked": history.checked, "voice_history_learned": history.learned, "voice_history_unavailable": history.unavailable,
         "voice_history_trusted": isTrusted ? 1 : 0, "voice_history_ms": elapsed.wholeMilliseconds]
    }
}

nonisolated struct VoiceUpkeepTrigger: Hashable {
    let partition: UUID
    let voices: VoiceSelection
    let libraryCaughtUp: Bool
    let sharesDictations: Bool
}
