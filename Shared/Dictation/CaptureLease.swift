import Foundation

nonisolated struct CaptureLease: Codable, Equatable, Sendable {
    static let staleBeat: TimeInterval = 15

    let bootSession: String?
    let launch: UUID
    var process: pid_t?
    var beat: TimeInterval

    static func current(launch: UUID) -> CaptureLease {
        #if os(macOS)
        let process: pid_t? = getpid()
        #else
        let process: pid_t? = nil
        #endif
        return CaptureLease(bootSession: BootSession.current, launch: launch, process: process, beat: ProcessInfo.processInfo.systemUptime)
    }

    func isAbandoned(by launch: UUID, bootSession: String?, uptime: TimeInterval, after silence: TimeInterval = staleBeat) -> Bool {
        guard self.launch != launch else { return false }
        return isFromEarlierBoot(than: bootSession) || processIsGone || uptime - beat > silence
    }

    private var processIsGone: Bool {
        guard let process else { return false }
        return kill(process, 0) != 0 && errno == ESRCH
    }

    private func isFromEarlierBoot(than bootSession: String?) -> Bool {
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
