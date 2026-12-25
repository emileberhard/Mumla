enum FlowState: Sendable, Equatable {
    case idle
    case recording
    case processing
    case success
    case notice(message: String)
    case error(message: String)
}
