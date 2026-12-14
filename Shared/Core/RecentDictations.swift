import DictationLibrary
import Foundation

nonisolated struct RecentSharingConfiguration: Equatable, Sendable {
    static let environments: Set<String> = ["Production", "Development"]

    let groupIdentifier: String
    let environment: String

    init?(info: [String: Any]) {
        let environment = CloudKitEnvironment.environment(info: info)
        guard let group = info["DictationRecentAppGroup"] as? String, group.hasPrefix("group."),
              Self.environments.contains(environment) else { return nil }
        groupIdentifier = group
        self.environment = environment
    }

    init?(bundle: Bundle) {
        self.init(info: bundle.infoDictionary ?? [:])
    }
}

nonisolated struct RecentOriginalScratch: Sendable {
    static let lifetime: TimeInterval = 3_600
    static let retainedCopies = 8

    let root: URL

    func reserve(_ id: UUID, now: Date = .now) throws -> URL {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try prune(now: now)
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return folder.appendingPathComponent("\(id.uuidString).caf")
    }

    func discard(_ copy: URL) {
        try? FileManager.default.removeItem(at: copy.deletingLastPathComponent())
    }

    func prune(now: Date) throws {
        let folders = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey, .isDirectoryKey])
            .filter { UUID(uuidString: $0.lastPathComponent) != nil }
            .map { ($0, (try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast) }
            .sorted { $0.1 > $1.1 }
        for (index, (folder, created)) in folders.enumerated()
        where index >= Self.retainedCopies - 1 || now.timeIntervalSince(created) > Self.lifetime {
            try FileManager.default.removeItem(at: folder)
        }
    }
}

nonisolated struct RecentFeedSignature: Equatable, Sendable {
    let items: Set<String>

    init(_ updates: [SharedCaptureUpdate]) {
        items = Set(updates.map { update in
            [update.captureID.uuidString, update.results.map(\.id.uuidString).joined(separator: ","),
             update.capture?.audio?.sha256 ?? "-"].joined(separator: "|")
        })
    }
}

@MainActor
final class RecentDictationFeed {
    private var task: Task<Void, Never>?

    init(store: DictationLibraryStore, projection: SharedHistoryProjection, lease: AccountPartitionLease,
         onProjected: @escaping @MainActor (_ inserted: Int, _ duration: Duration) -> Void,
         onFailure: @escaping @MainActor (any Error) -> Void) {
        task = Task {
            var last: RecentFeedSignature?
            for await _ in await store.recentEvents() {
                guard lease.isActive else { return }
                let started = ContinuousClock.now
                do {
                    guard let session = await store.confirmedSession(), session.accountIdentifier == lease.ownerID else { continue }
                    let updates = try await store.recentDictations(session: session).map(SharedDictation.update)
                    let signature = RecentFeedSignature(updates)
                    guard signature != last else { continue }
                    let report = try await projection.apply(updates, lease: lease)
                    if report.conflicts.isEmpty { last = signature }
                    if report.insertedRows > 0 { onProjected(report.insertedRows, ContinuousClock.now - started) }
                    if !report.conflicts.isEmpty { onFailure(AudioArchiveError.conflictingRecording) }
                } catch is CancellationError {
                    return
                } catch {
                    guard lease.isActive else { return }
                    onFailure(error)
                }
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }
}
