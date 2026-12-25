import Foundation

nonisolated struct KeyboardAttempt: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable {
        case writing
        case ready
    }

    struct Result: Codable, Equatable, Sendable {
        let text: String
        let unfilteredText: String?
        let model: String
    }

    let id: UUID
    let startedAt: Date
    let archive: KeyboardCaptureArchive
    let owner: String
    var state: State
    var lease: CaptureLease
    var durationMilliseconds: Int?
    var disposition: DictationDisposition?
    var result: Result?
}

nonisolated struct KeyboardInbox: Sendable {
    static let capacityBytes: Int64 = 240_000_000

    let root: URL

    static var shared: KeyboardInbox? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: DictationBridge.appGroupID)
            .map { KeyboardInbox(root: $0.appending(path: "KeyboardCaptures", directoryHint: .isDirectory)) }
    }

    func captureFolder(_ id: UUID) -> URL {
        root.appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    func attemptURL(_ id: UUID) -> URL {
        root.appending(path: "\(id.uuidString).attempt.json")
    }

    func save(_ attempt: KeyboardAttempt) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(attempt).write(to: attemptURL(attempt.id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func attempts() -> [KeyboardAttempt] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.filter { $0.hasSuffix(".attempt.json") }.compactMap { name in
            try? JSONDecoder().decode(KeyboardAttempt.self, from: Data(contentsOf: root.appending(path: name)))
        }
    }

    func remove(_ id: UUID) throws {
        let folder = captureFolder(id)
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
        try? FileManager.default.removeItem(at: attemptURL(id))
    }

    static func isOrphaned(_ attempt: KeyboardAttempt, launch: UUID, bootSession: String? = BootSession.current,
                           uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        attempt.state == .writing && attempt.lease.isAbandoned(by: launch, bootSession: bootSession, uptime: uptime)
    }

    static func isAdoptable(_ attempt: KeyboardAttempt, bootSession: String? = BootSession.current) -> Bool {
        attempt.state == .ready || attempt.lease.isFromEarlierBoot(than: bootSession)
    }
}
