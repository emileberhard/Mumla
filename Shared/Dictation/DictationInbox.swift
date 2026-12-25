import Foundation

nonisolated struct DictationEntry: Codable, Equatable, Sendable {
    enum Archive: String, Codable, Sendable {
        case library
        case local
    }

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
    let archive: Archive
    var owner: String?
    var state: State
    var lease: CaptureLease
    var durationMilliseconds: Int?
    var disposition: DictationDisposition?
    var result: Result?
    var uncertainDispatches: Int?
    var lastSentAt: Date?

    mutating func apply(_ outcome: DictationOutcome) {
        disposition = outcome.disposition
        uncertainDispatches = outcome.uncertainDispatches
        if outcome.uncertainDispatches > 0 { lastSentAt = .now }
    }
}

nonisolated struct DictationInbox: Sendable {
    static let capacityBytes: Int64 = 240_000_000
    static let abandonedAfter: TimeInterval = 60

    let root: URL

    func captureFolder(_ id: UUID) -> URL {
        root.appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    func entryURL(_ id: UUID) -> URL {
        root.appending(path: "\(id.uuidString).attempt.json")
    }

    func save(_ entry: DictationEntry) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(entry).write(to: entryURL(entry.id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func entry(_ id: UUID) -> DictationEntry? {
        try? JSONDecoder().decode(DictationEntry.self, from: Data(contentsOf: entryURL(id)))
    }

    func entries() -> [DictationEntry] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.filter { $0.hasSuffix(".attempt.json") }.compactMap { name in
            try? JSONDecoder().decode(DictationEntry.self, from: Data(contentsOf: root.appending(path: name)))
        }
    }

    func remove(_ id: UUID) throws {
        let folder = captureFolder(id)
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
        try? FileManager.default.removeItem(at: entryURL(id))
    }

    static func isOrphaned(_ entry: DictationEntry, launch: UUID, bootSession: String? = BootSession.current,
                           uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        entry.state == .writing && entry.lease.isAbandoned(by: launch, bootSession: bootSession, uptime: uptime)
    }

    static func isAdoptable(_ entry: DictationEntry, launch: UUID, bootSession: String? = BootSession.current,
                            uptime: TimeInterval = ProcessInfo.processInfo.systemUptime, after silence: TimeInterval = abandonedAfter) -> Bool {
        entry.state == .ready
            || entry.lease.isAbandoned(by: launch, bootSession: bootSession, uptime: uptime, after: silence)
    }
}
