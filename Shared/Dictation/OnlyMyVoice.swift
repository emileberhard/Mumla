import Foundation
import SpeakerRecognition

nonisolated enum VoiceSelection: String, Codable, CaseIterable, Identifiable, Sendable {
    case onlyMine
    case everyone

    var id: Self { self }

    var title: LocalizedStringResource {
        switch self {
        case .onlyMine: "Only Mine"
        case .everyone: "Everyone"
        }
    }

    var systemImage: String {
        switch self {
        case .onlyMine: "person.wave.2"
        case .everyone: "person.2.wave.2"
        }
    }
}

nonisolated struct OnlyMyVoice: Sendable {
    let profile: VoiceProfile
    let store: VoiceProfileStore
    let startedAt: Date
    let onFailure: @Sendable (VoiceFilterStage, DiagnosticError) -> Void

    var speakers: AccessSpeakers? { profile.isTrusted ? .onRequest : nil }
}

extension VoiceFilterOutcome {
    nonisolated var metadata: [String: String] {
        ["voice_filter": path.rawValue, "voice_labels": String(labelCount), "voice_labels_dropped": String(droppedCount)]
    }
}
