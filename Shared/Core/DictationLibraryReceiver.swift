import DictationLibrary
import Foundation

actor DictationLibraryReceiver {
    private struct SavedCursor: Codable {
        let cursor: DictationCatalogCursor
        let storeCreatedAt: Date
    }

    private let archive: DictationArchive
    private let store: DictationLibraryStore
    private let projection: SharedHistoryProjection
    private let lease: AccountPartitionLease
    private let onEntries: @MainActor @Sendable ([DictationArchiveEntry]) -> Void
    private let onFailure: @Sendable (any Error) -> Void
    private var mirror: [UUID: DictationArchiveEntry] = [:]
    private var cursor: DictationCatalogCursor?
    private var savedCursor: DictationCatalogCursor?
    private var localChanges = 1
    private var localChangesRead = 0
    private var receiving = false
    private var receiveAgain = false
    private var waiters: [AsyncThrowingStream<Void, any Error>.Continuation] = []
    private var reportedFailure: [String: String]?

    init(archive: DictationArchive, store: DictationLibraryStore, projection: SharedHistoryProjection, lease: AccountPartitionLease,
         onEntries: @escaping @MainActor @Sendable ([DictationArchiveEntry]) -> Void,
         onFailure: @escaping @Sendable (any Error) -> Void) {
        self.archive = archive
        self.store = store
        self.projection = projection
        self.lease = lease
        self.onEntries = onEntries
        self.onFailure = onFailure
    }

    nonisolated func scheduleReceive() {
        Task { _ = await request() }
    }

    nonisolated func localCapturesChanged() {
        Task { _ = await requestIncludingLocalCaptures() }
    }

    func receive() async throws {
        try await request().value
    }

    func requestIncludingLocalCaptures() -> Task<Void, any Error> {
        localChanges += 1
        return request()
    }

    func request() -> Task<Void, any Error> {
        let (completion, waiter) = AsyncThrowingStream<Void, any Error>.makeStream()
        waiters.append(waiter)
        if receiving {
            receiveAgain = true
        } else {
            receiving = true
            Task { await drain() }
        }
        return Task { for try await _ in completion {} }
    }

    private func drain() async {
        repeat {
            receiveAgain = false
            let served = waiters
            waiters = []
            do {
                try await pass()
                for waiter in served { waiter.finish() }
            } catch {
                for waiter in served { waiter.finish(throwing: error) }
            }
        } while receiveAgain
        receiving = false
    }

    private func pass() async throws {
        do {
            try await receiveChanges()
            reportedFailure = nil
        } catch {
            guard lease.isActive, !(error is CancellationError), (error as? LibraryAgentError) != .accountChanged,
                  (error as? DictationLibraryError) != .accountChanged else { throw error }
            let failure = DiagnosticError(error).metadata
            if failure != reportedFailure {
                reportedFailure = failure
                onFailure(error)
            }
            throw error
        }
    }

    private func receiveChanges() async throws {
        let session = try activeSession()
        try await archive.refresh()
        try await archive.publishPendingResults(session: session)
        let loaded = cursor != nil
        let remote: DictationCatalogChanges
        let projected: [DictationArchiveEntry]
        let resumed: Bool
        if let cursor {
            remote = try await archive.changes(since: cursor)
            projected = remote.entries
            resumed = false
        } else {
            remote = try await archive.changes(since: nil)
            savedCursor = loadSavedCursor()
            projected = if let savedCursor { try await archive.changes(since: savedCursor).entries } else { remote.entries }
            resumed = savedCursor != nil
        }
        let localSeen = localChanges
        let readsLocal = remote.isComplete || localSeen != localChangesRead
        guard readsLocal || !remote.entries.isEmpty else { return }
        let local = readsLocal ? try await store.entries() : []
        try activeSession(session)
        var next = remote.isComplete ? [:] : mirror
        for entry in remote.entries {
            next[entry.id] = try next[entry.id].map { try Self.merge(local: $0, remote: entry) } ?? entry
        }
        for entry in local {
            next[entry.id] = try next[entry.id].map { try Self.merge(local: entry, remote: $0) } ?? entry
        }
        let localChanged = local.filter { resumed ? !$0.published : next[$0.id] != mirror[$0.id] }.map(\.id)
        let changedIDs = Set(projected.map(\.id)).union(localChanged)
        let changed = changedIDs.compactMap { next[$0] }
        if !changed.isEmpty { try await projection.apply(changed, lease: lease) }
        if remote.cursor != savedCursor {
            saveCursor(remote.cursor)
            savedCursor = remote.cursor
        }
        let mirrorChanged = !loaded || remote.isComplete || changedIDs.contains { next[$0] != mirror[$0] }
        mirror = next
        cursor = remote.cursor
        localChangesRead = localSeen
        guard mirrorChanged else { return }
        let entries = next.values.sorted { $0.capture.startedAt > $1.capture.startedAt }
        try activeSession(session)
        await onEntries(entries)
    }

    private func activeSession() throws -> DictationAccountSession {
        guard lease.isActive, let session = store.accountSession(), session.accountIdentifier == lease.ownerID else {
            throw LibraryAgentError.accountChanged
        }
        return session
    }

    private func activeSession(_ expected: DictationAccountSession) throws {
        guard try activeSession() == expected else { throw DictationLibraryError.accountChanged }
    }

    private var cursorURL: URL? {
        projection.storeURL?.deletingLastPathComponent().appending(path: "dictation-library-cursor.json")
    }

    private var storeCreatedAt: Date? {
        guard let url = projection.storeURL else { return nil }
        return (try? FileManager.default.attributesOfItem(atPath: url.path))?[.creationDate] as? Date
    }

    private func loadSavedCursor() -> DictationCatalogCursor? {
        guard let cursorURL, let storeCreatedAt, let data = try? Data(contentsOf: cursorURL),
              let saved = try? JSONDecoder().decode(SavedCursor.self, from: data),
              saved.storeCreatedAt == storeCreatedAt else { return nil }
        return saved.cursor
    }

    private func saveCursor(_ cursor: DictationCatalogCursor) {
        guard let cursorURL, let storeCreatedAt else { return }
        do { try JSONEncoder().encode(SavedCursor(cursor: cursor, storeCreatedAt: storeCreatedAt)).write(to: cursorURL, options: .atomic) }
        catch { onFailure(error) }
    }

    nonisolated static func merge(local: DictationArchiveEntry, remote: DictationArchiveEntry) throws -> DictationArchiveEntry {
        guard local.id == remote.id else { throw DictationLibraryError.contentConflict(local.id.uuidString) }
        var results = Dictionary(uniqueKeysWithValues: remote.results.map { ($0.id, $0) })
        for result in local.results {
            if let existing = results[result.id], existing != result { throw DictationLibraryError.contentConflict(result.id.uuidString) }
            results[result.id] = result
        }
        return DictationArchiveEntry(capture: local.capture, results: results.values.sorted { $0.createdAt < $1.createdAt },
            originalURL: local.originalURL ?? remote.originalURL, published: local.published || remote.published)
    }
}
