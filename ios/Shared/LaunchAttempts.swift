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

    private func freshAttempt(at url: URL, now: Date) -> LaunchAttempt? {
        guard let attempt = try? JSONDecoder().decode(LaunchAttempt.self, from: Data(contentsOf: url)),
              (0..<Self.claimWindow).contains(now.timeIntervalSince(attempt.createdAt)) else { return nil }
        return attempt
    }

    func claim(_ id: UUID, now: Date = Date()) -> LaunchAttempt? {
        let requested = pending.appending(path: id.uuidString)
        guard let attempt = freshAttempt(at: requested, now: now), attempt.id == id,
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
        func newest(in folder: URL) -> LaunchAttempt? {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            return names.compactMap { freshAttempt(at: folder.appending(path: $0), now: now) }
                .max { $0.createdAt < $1.createdAt }
        }

        guard let attempt = newest(in: claimed) else { return nil }
        if let last = newest(in: started), last.createdAt >= attempt.createdAt { return nil }
        return attempt
    }

    func start(_ id: UUID, now: Date = Date()) -> LaunchAttempt? {
        guard let attempt = newestClaimed(now: now), attempt.id == id else { return nil }
        try? FileManager.default.createDirectory(at: started, withIntermediateDirectories: true)
        let destination = started.appending(path: id.uuidString)
        guard rename(claimed.appending(path: id.uuidString).path, destination.path) == 0 else { return nil }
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
