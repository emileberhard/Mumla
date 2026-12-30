import DictationLibrary
import Foundation

nonisolated enum LibraryReceiveEvent: Equatable, Sendable {
    case checking
    case received(captures: Int)
    case completed(changed: Bool)
    case failed(LibraryFailure)
}

nonisolated enum LibraryReceipt: Hashable, Sendable {
    case pending, failed, completed

    mutating func record(_ event: LibraryReceiveEvent) {
        switch event {
        case .completed: self = .completed
        case .failed where self == .pending: self = .failed
        case .checking, .received, .failed: break
        }
    }
}

nonisolated struct LibraryFailure: Equatable, Sendable {
    let message: String
    let metadata: [String: String]

    init(_ error: any Error) {
        message = String(localized: "iCloud check failed")
        metadata = DiagnosticError(error).metadata
    }
}

actor DictationArchiveReader {
    private let create: @Sendable () throws -> DictationArchive
    private var archive: DictationArchive?

    init(create: @escaping @Sendable () throws -> DictationArchive) {
        self.create = create
    }

    func open() throws -> DictationArchive {
        if let archive { return archive }
        let opened = try create()
        archive = opened
        return opened
    }
}

actor DictationLibraryReceiver {
    private enum Pass: Int, Comparable {
        case local, full
        static func < (lhs: Pass, rhs: Pass) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    private struct Waiter {
        let pass: Pass
        let continuation: AsyncThrowingStream<Void, any Error>.Continuation
    }

    private let reader: DictationArchiveReader
    private let store: DictationLibraryStore
    private let projection: SharedHistoryProjection
    private let lease: AccountPartitionLease
    private let onEvent: @MainActor @Sendable (LibraryReceiveEvent) -> Void
    private let onFailure: @Sendable (any Error) -> Void
    private var localChanges = 1
    private var localChangesRead = 0
    private var running: Pass?
    private var pending: Pass?
    private var waiters: [Waiter] = []
    private var reportedFailure: [String: String]?
    private var received = Set<UUID>()
    private var lastPassChanged = false

    init(reader: DictationArchiveReader, store: DictationLibraryStore, projection: SharedHistoryProjection, lease: AccountPartitionLease,
         onEvent: @escaping @MainActor @Sendable (LibraryReceiveEvent) -> Void = { _ in },
         onFailure: @escaping @Sendable (any Error) -> Void) {
        self.reader = reader
        self.store = store
        self.projection = projection
        self.lease = lease
        self.onEvent = onEvent
        self.onFailure = onFailure
    }

    nonisolated func scheduleReceive() {
        Task { _ = await request(.full) }
    }

    nonisolated func localCapturesChanged() {
        Task {
            await markLocalChanges()
            _ = await request(.local)
        }
    }

    @discardableResult
    func receive() async throws -> Bool {
        try await request(.full).value
        return lastPassChanged
    }

    private func markLocalChanges() { localChanges += 1 }

    private func request(_ pass: Pass) -> Task<Void, any Error> {
        let (completion, continuation) = AsyncThrowingStream<Void, any Error>.makeStream()
        waiters.append(Waiter(pass: pass, continuation: continuation))
        if running != nil {
            pending = max(pending ?? pass, pass)
        } else {
            running = pass
            Task { await drain(pass) }
        }
        return Task { for try await _ in completion {} }
    }

    private func drain(_ first: Pass) async {
        var pass = first
        while true {
            running = pass
            let served = waiters.filter { $0.pass <= pass }
            waiters.removeAll { $0.pass <= pass }
            do {
                try await perform(pass)
                for waiter in served { waiter.continuation.finish() }
            } catch {
                for waiter in served { waiter.continuation.finish(throwing: error) }
            }
            if let next = pending ?? waiters.map(\.pass).max() {
                pending = nil
                pass = next
            } else {
                running = nil
                return
            }
        }
    }

    private func perform(_ pass: Pass) async throws {
        do {
            let session = try activeSession()
            if pass == .full {
                received = []
                await onEvent(.checking)
            }
            var changed = try await projectDisk(session: session)
            if pass == .full {
                let archive = try await reader.open()
                try activeSession(session)
                let report = try await archive.refresh { [weak self] ids in
                    try await self?.pageReceived(ids, session: session)
                }
                try activeSession(session)
                changed = changed || !received.isEmpty
                if !report.problems.isEmpty { throw LibraryReceiveProblems(count: report.problems.count) }
                try await archive.publishPendingResults(session: session)
                lastPassChanged = changed
                await onEvent(.completed(changed: changed))
            }
            reportedFailure = nil
        } catch {
            guard lease.isActive, !(error is CancellationError), (error as? LibraryAgentError) != .accountChanged,
                  (error as? DictationLibraryError) != .accountChanged else { throw error }
            if pass == .full { await onEvent(.failed(LibraryFailure(error))) }
            let failure = DiagnosticError(error).metadata
            if failure != reportedFailure {
                reportedFailure = failure
                onFailure(error)
            }
            throw error
        }
    }

    private func pageReceived(_ ids: Set<UUID>, session: DictationAccountSession) async throws {
        try activeSession(session)
        received.formUnion(ids)
        await onEvent(.received(captures: received.count))
        _ = try await projectCatalog(session: session)
    }

    private func projectDisk(session: DictationAccountSession) async throws -> Bool {
        var changed = try await projectCatalog(session: session)
        let localSeen = localChanges
        if localSeen != localChangesRead {
            let unpublished = try await store.unpublishedEntries()
            try activeSession(session)
            for start in stride(from: 0, to: unpublished.count, by: SharedHistoryProjection.batchLimit) {
                let batch = unpublished[start..<min(start + SharedHistoryProjection.batchLimit, unpublished.count)]
                let report = try await projection.apply(batch.map(SharedDictation.update), lease: lease)
                guard report.conflicts.isEmpty else { throw AudioArchiveError.conflictingRecording }
                changed = changed || report.insertedRows > 0
                try activeSession(session)
            }
            localChangesRead = localSeen
        }
        return changed
    }

    private func projectCatalog(session: DictationAccountSession) async throws -> Bool {
        let cursor = try await projection.cursor()
        let projection = projection
        let lease = lease
        let inserted = Counter()
        let archive = try await reader.open()
        try activeSession(session)
        let next = try await archive.projectChanges(since: cursor, session: session) { entries, unpaired in
            guard lease.isActive else { throw LibraryAgentError.accountChanged }
            let updates = SharedDictation.updates(entries: entries, unpaired: unpaired)
            for start in stride(from: 0, to: updates.count, by: SharedHistoryProjection.batchLimit) {
                let report = try await projection.apply(Array(updates[start..<min(start + SharedHistoryProjection.batchLimit, updates.count)]), lease: lease)
                await inserted.add(report.appliedCaptures, conflicts: report.conflicts.count)
            }
        }
        try activeSession(session)
        guard await inserted.conflicts == 0 else { throw AudioArchiveError.conflictingRecording }
        if next != cursor { try await projection.apply([], cursor: next, lease: lease) }
        return await inserted.value > 0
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

nonisolated struct LibraryReceiveProblems: Error, Equatable, Sendable {
    let count: Int
}

private actor Counter {
    private(set) var value = 0
    private(set) var conflicts = 0

    func add(_ count: Int, conflicts: Int) {
        value += count
        self.conflicts += conflicts
    }
}
