import Foundation

nonisolated enum DictationRoute: Equatable, Sendable {
    enum LaunchReason: String, Sendable {
        case noSession = "no_session"
        case sessionRejected = "session_rejected"
        case noSnapshot = "no_snapshot"
        case accountChanged = "account_changed"
        case storage
        case microphone
    }

    case keyboard
    case app
    case launch(LaunchReason)

    static func resolve(blocker: LaunchReason?, appIsLive: Bool) -> Self {
        guard let blocker else { return .keyboard }
        return appIsLive ? .app : .launch(blocker)
    }
}
