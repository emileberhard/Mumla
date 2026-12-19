import Foundation

nonisolated struct CaptureLease: Codable, Equatable, Sendable {
    static let staleBeat: TimeInterval = 15

    let bootSession: String?
    let launch: UUID
    var beat: TimeInterval

    func isAbandoned(by launch: UUID, bootSession: String?, uptime: TimeInterval) -> Bool {
        guard self.launch != launch else { return false }
        return isFromEarlierBoot(than: bootSession) || uptime - beat > Self.staleBeat
    }

    func isFromEarlierBoot(than bootSession: String?) -> Bool {
        guard let bootSession, let recorded = self.bootSession else { return false }
        return recorded != bootSession
    }
}
