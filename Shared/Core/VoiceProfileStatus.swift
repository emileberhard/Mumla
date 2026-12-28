import Foundation
import SpeakerRecognition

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
    let checked: Int
    let learned: Int
    let unreadable: Int
    let isTrusted: Bool
    let elapsed: Duration

    var measurements: [String: Int] {
        ["voice_history_checked": checked, "voice_history_learned": learned, "voice_history_unreadable": unreadable,
         "voice_history_trusted": isTrusted ? 1 : 0, "voice_history_ms": Int(elapsed / .milliseconds(1))]
    }
}

nonisolated struct VoiceHistoryTrigger: Hashable {
    let partition: UUID
    let voices: VoiceSelection
}
