import Foundation

nonisolated enum DictationRoute: Equatable, Sendable {
    enum LaunchReason: String, Codable, Error {
        case noSession = "no_session"
        case sessionExpired = "session_expired"
        case sessionUnreadable = "session_unreadable"
        case sessionRejected = "session_rejected"
        case noSnapshot = "no_snapshot"
        case accountChanged = "account_changed"
        case storage
        case microphone
    }

    case keyboard
    case app
    case launch(LaunchReason)

    static func resolve(blocker: LaunchReason?, appIsLive: Bool, appInForeground: Bool) -> Self {
        if appIsLive, appInForeground { return .app }
        guard let blocker else { return .keyboard }
        return appIsLive ? .app : .launch(blocker)
    }
}
