import Foundation

nonisolated struct CaptureLease: Codable, Equatable, Sendable {
    static let staleBeat: TimeInterval = 15

    let bootSession: String?
    let launch: UUID
    var beat: TimeInterval

    static func current(launch: UUID) -> CaptureLease {
        CaptureLease(bootSession: BootSession.current, launch: launch, beat: ProcessInfo.processInfo.systemUptime)
    }

    func isAbandoned(by launch: UUID, bootSession: String?, uptime: TimeInterval) -> Bool {
        guard self.launch != launch else { return false }
        return isFromEarlierBoot(than: bootSession) || uptime - beat > Self.staleBeat
    }

    func isFromEarlierBoot(than bootSession: String?) -> Bool {
        guard let bootSession, let recorded = self.bootSession else { return false }
        return recorded != bootSession
    }
}

nonisolated enum BootSession {
    static let current: String? = {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0 else { return nil }
        return String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }()
}
