import Foundation

nonisolated struct LaunchAttempt: Codable, Equatable, Sendable {
    let id: UUID
    let documentIdentifier: UUID?
    let createdAt: Date
    var launchReason: DictationRoute.LaunchReason?
}

nonisolated struct LaunchAttempts: Sendable {
    static let claimWindow: TimeInterval = 60

    let root: URL

    static var shared: LaunchAttempts? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: DictationBridge.appGroupID)
            .map { LaunchAttempts(root: $0.appending(path: "Attempts", directoryHint: .isDirectory)) }
    }

    private var pending: URL { root.appending(path: "pending", directoryHint: .isDirectory) }
    private var claimed: URL { root.appending(path: "claimed", directoryHint: .isDirectory) }
    private var started: URL { root.appending(path: "started", directoryHint: .isDirectory) }

    func request(_ attempt: LaunchAttempt) throws {
        try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: true)
        try JSONEncoder().encode(attempt).write(to: pending.appending(path: attempt.id.uuidString), options: .atomic)
    }

    func claim(_ id: UUID, now: Date = Date()) -> LaunchAttempt? {
        let requested = pending.appending(path: id.uuidString)
        guard let attempt = try? JSONDecoder().decode(LaunchAttempt.self, from: Data(contentsOf: requested)),
              attempt.id == id, (0..<Self.claimWindow).contains(now.timeIntervalSince(attempt.createdAt)),
              !FileManager.default.fileExists(atPath: started.appending(path: id.uuidString).path) else { return nil }
        do {
            try FileManager.default.createDirectory(at: claimed, withIntermediateDirectories: true)
            try JSONEncoder().encode(attempt).write(to: claimed.appending(path: id.uuidString), options: .withoutOverwriting)
        } catch {
            return nil
        }
        try? FileManager.default.removeItem(at: requested)
        return attempt
    }

    func newestClaimed(now: Date = Date()) -> LaunchAttempt? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: claimed.path)) ?? []
        return names.compactMap { try? JSONDecoder().decode(LaunchAttempt.self, from: Data(contentsOf: claimed.appending(path: $0))) }
            .filter { now.timeIntervalSince($0.createdAt) < Self.claimWindow }
            .max { $0.createdAt < $1.createdAt }
    }

    func start(_ id: UUID, now: Date = Date()) -> LaunchAttempt? {
        try? FileManager.default.createDirectory(at: started, withIntermediateDirectories: true)
        let destination = started.appending(path: id.uuidString)
        guard rename(claimed.appending(path: id.uuidString).path, destination.path) == 0,
              let attempt = try? JSONDecoder().decode(LaunchAttempt.self, from: Data(contentsOf: destination)),
              now.timeIntervalSince(attempt.createdAt) < Self.claimWindow else { return nil }
        return attempt
    }

    func isExpired(_ id: UUID, now: Date = Date()) -> Bool {
        let files = [pending, claimed, started].map { $0.appending(path: id.uuidString) }
        guard let created = files.lazy.compactMap({ try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate }).first else { return true }
        return now.timeIntervalSince(created) > Self.claimWindow
    }

    func prune(now: Date = Date()) {
        for folder in [pending, claimed, started] {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
                let url = folder.appending(path: name)
                let created = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
                if now.timeIntervalSince(created) > Self.claimWindow { try? FileManager.default.removeItem(at: url) }
            }
        }
    }
}
