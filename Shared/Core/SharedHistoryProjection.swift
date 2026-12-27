import DictationLibrary
import Foundation
import SwiftData

nonisolated struct SharedProjectionReport: Equatable, Sendable {
    var appliedCaptures = 0
    var insertedRows = 0
    var conflicts: [UUID] = []
}

actor SharedHistoryProjection {
    static let batchLimit = 200
    private let container: ModelContainer
    private lazy var context: ModelContext = {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        return context
    }()

    init(container: ModelContainer) {
        self.container = container
    }

    func cursor() throws -> DictationCatalogCursor? {
        guard let stored = try storedCursor() else { return nil }
        return try JSONDecoder().decode(DictationCatalogCursor.self, from: stored.cursor)
    }

    @MainActor
    static func mergeDuplicateRecordingsIfNeeded(in container: ModelContainer) throws {
        guard let configuration = container.configurations.first, !configuration.isStoredInMemoryOnly else { return }
        let marker = configuration.url.appendingPathExtension("recordings-merged")
        guard !FileManager.default.fileExists(atPath: marker.path) else { return }

        let context = ModelContext(container)
        context.autosaveEnabled = false
        var query = FetchDescriptor<AudioRecording>()
        query.propertiesToFetch = [\.id]
        var originals: [UUID: AudioRecording] = [:]
        for row in try context.fetch(query) {
            if let original = originals[row.id] {
                if merge(row, into: original) { context.delete(row) }
            } else {
                originals[row.id] = row
            }
        }
        if context.hasChanges { try context.save() }
        try Data().write(to: marker, options: .atomic)
    }

    private static func merge(_ row: AudioRecording, into original: AudioRecording) -> Bool {
        guard let stored = original.info, let incoming = row.info,
              stored.id == original.id, incoming.id == row.id, incoming.id == stored.id,
              stored.source.hasPrefix("unified/"), incoming.source.hasPrefix("unified/"),
              stored.sha256.count == 64, incoming.sha256 == stored.sha256,
              stored.byteCount > 0, incoming.byteCount == stored.byteCount else { return false }
        if stored.durationMilliseconds == nil, incoming.durationMilliseconds != nil {
            original.metadata = row.metadata
            original.createdAt = row.createdAt
        }
        if row.isHidden { original.isHidden = true }
        if row.uploaded { original.uploaded = true }
        if original.syncError == nil { original.syncError = row.syncError }
        return true
    }

    func insertLocal(_ entry: DictationEntry, original: URL, deviceName: String, source: String, lease: AccountPartitionLease) throws {
        try Task.checkCancellation()
        guard lease.isActive else { throw LibraryAgentError.accountChanged }
        let bytes = try Data(contentsOf: original, options: .mappedIfSafe)
        let info = AudioRecordingInfo(
            id: entry.id, createdAt: entry.startedAt, providerRawValue: TranscriptionProviderType.dictation.rawValue,
            providerDisplayName: TranscriptionProviderType.dictationDisplayName, deviceName: deviceName,
            source: "unified/" + source, durationMilliseconds: entry.durationMilliseconds,
            byteCount: bytes.count, sha256: AudioArchive.digest(bytes), fileType: .caf
        )
        let recording = try AudioRecording(info: info)
        do {
            if let existing = try recordings(withIDs: [entry.id]).first {
                guard Self.merge(recording, into: existing) else { throw AudioArchiveError.conflictingRecording }
            } else {
                context.insert(recording)
            }
            guard lease.isActive else { throw LibraryAgentError.accountChanged }
            if context.hasChanges { try context.save() }
        } catch {
            context.rollback()
            throw error
        }
    }

    func insertLocal(_ result: SharedResult, source: String, unfilteredText: String?, lease: AccountPartitionLease) throws {
        try Task.checkCancellation()
        guard lease.isActive else { throw LibraryAgentError.accountChanged }
        let id = result.id
        do {
            if let existing = try context.fetch(FetchDescriptor<HistoryEntry>(predicate: #Predicate { $0.id == id })).first {
                guard existing.text == result.text, existing.audioRecordingID == result.captureID else { throw AudioArchiveError.conflictingRecording }
                if !existing.isShared { existing.isShared = true }
                if existing.unfilteredText == nil, let unfilteredText { existing.unfilteredText = unfilteredText }
            } else {
                let entry = HistoryEntry(id: result.id, text: result.text, createdAt: result.createdAt,
                    providerDisplayName: TranscriptionProviderType.displayName(libraryModelID: result.model),
                    deviceName: source, audioRecordingID: result.captureID)
                entry.isShared = true
                entry.unfilteredText = unfilteredText
                context.insert(entry)
            }
            guard lease.isActive else { throw LibraryAgentError.accountChanged }
            if context.hasChanges { try context.save() }
        } catch {
            context.rollback()
            throw error
        }
    }

    @discardableResult
    func apply(_ updates: [SharedCaptureUpdate], cursor: DictationCatalogCursor? = nil, lease: AccountPartitionLease) throws -> SharedProjectionReport {
        try Task.checkCancellation()
        guard lease.isActive else { throw LibraryAgentError.accountChanged }
        var report = SharedProjectionReport()
        guard !updates.isEmpty || cursor != nil else { return report }
        let captureIDs = Set(updates.map(\.captureID))
        let resultIDs = Set(updates.flatMap { $0.results.map(\.id) })
        do {
            var rowsByCapture: [UUID: [HistoryEntry]] = [:]
            var rowsByID: [UUID: HistoryEntry] = [:]
            for row in try rows(linkedTo: captureIDs) + rows(withIDs: resultIDs) where rowsByID[row.id] == nil {
                rowsByID[row.id] = row
                if let capture = row.audioRecordingID { rowsByCapture[capture, default: []].append(row) }
            }
            var recordings = Dictionary(try self.recordings(withIDs: captureIDs).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for update in updates {
                do {
                    try project(update, rows: rowsByCapture[update.captureID] ?? [], rowsByID: &rowsByID,
                                recordings: &recordings, report: &report)
                    report.appliedCaptures += 1
                } catch AudioArchiveError.conflictingRecording {
                    report.conflicts.append(update.captureID)
                }
            }
            if let cursor { try store(cursor) }
            try Task.checkCancellation()
            guard lease.isActive else { throw LibraryAgentError.accountChanged }
            if context.hasChanges { try context.save() }
            return report
        } catch {
            context.rollback()
            throw error
        }
    }

    private func project(_ update: SharedCaptureUpdate, rows existing: [HistoryEntry], rowsByID: inout [UUID: HistoryEntry],
                         recordings: inout [UUID: AudioRecording], report: inout SharedProjectionReport) throws {
        let captureID = update.captureID
        let recording = recordings[captureID]
        let recordedSource = recording?.info.map { $0.source.hasPrefix("unified/") ? String($0.source.dropFirst(8)) : $0.source }
        let source = update.capture?.source ?? recordedSource
        let selection = SharedDictation.select(update.results, source: source)
        let audio = update.capture?.audio
        try Self.validate(update, selection: selection, recording: recording, rowsByID: rowsByID)
        let captureHidden = recording?.isHidden == true || (!existing.isEmpty && existing.allSatisfy(\.isHidden))
        if let capture = update.capture, let audio {
            if let recording {
                if audio.confirmed, !recording.uploaded { recording.uploaded = true }
            } else {
                let info = AudioRecordingInfo(id: captureID, createdAt: capture.startedAt,
                    providerRawValue: TranscriptionProviderType(libraryModelID: capture.model)?.rawValue ?? capture.model,
                    providerDisplayName: TranscriptionProviderType.displayName(libraryModelID: capture.model),
                    deviceName: capture.source, source: "unified/" + capture.source, durationMilliseconds: nil,
                    byteCount: Int(audio.byteCount), sha256: audio.sha256, fileType: .caf)
                let created = try AudioRecording(info: info, uploaded: audio.confirmed)
                created.isHidden = captureHidden
                context.insert(created)
                recordings[captureID] = created
            }
        }
        let speech = update.results.filter { !$0.failed }
        if update.complete, !speech.isEmpty, speech.allSatisfy({ $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
           let recording = recordings[captureID], !recording.isHidden {
            recording.isHidden = true
        }
        let selected = Set(selection.rows.map(\.id))
        let known = Set(update.results.map(\.id))
        for row in existing where known.contains(row.id) && !selected.contains(row.id) && !selection.withheld.contains(row.id) {
            context.delete(row)
            rowsByID.removeValue(forKey: row.id)
        }
        var placeholders: [String: HistoryEntry] = [:]
        for row in existing where !row.isShared && !known.contains(row.id) {
            placeholders[row.text.trimmingCharacters(in: .whitespacesAndNewlines)] = row
        }
        for result in selection.rows {
            let unfiltered = selection.unfilteredText[result.id]
            if let row = rowsByID[result.id] {
                if row.text != result.text { row.text = result.text }
                if !row.isShared { row.isShared = true }
                if row.unfilteredText == nil, let unfiltered { row.unfilteredText = unfiltered }
                if row.deviceName.isEmpty, let source { row.deviceName = source }
                continue
            }
            let placeholder = placeholders.removeValue(forKey: result.text.trimmingCharacters(in: .whitespacesAndNewlines))
            let row = HistoryEntry(id: result.id, text: result.text, createdAt: result.createdAt,
                providerDisplayName: TranscriptionProviderType.displayName(libraryModelID: result.model),
                deviceName: source ?? "", audioRecordingID: captureID)
            row.isShared = true
            row.isHidden = placeholder?.isHidden ?? (captureHidden && result.role != .retranscription)
            row.unfilteredText = unfiltered ?? placeholder?.unfilteredText
            if let placeholder {
                context.delete(placeholder)
                rowsByID.removeValue(forKey: placeholder.id)
            }
            context.insert(row)
            rowsByID[row.id] = row
            report.insertedRows += 1
        }
    }

    private static func validate(_ update: SharedCaptureUpdate, selection: SharedDictation.Selection, recording: AudioRecording?,
                                 rowsByID: [UUID: HistoryEntry]) throws {
        for result in update.results {
            guard result.captureID == update.captureID else { throw AudioArchiveError.conflictingRecording }
            if let row = rowsByID[result.id], row.audioRecordingID != update.captureID { throw AudioArchiveError.conflictingRecording }
        }
        for result in selection.rows {
            guard let row = rowsByID[result.id] else { continue }
            guard row.text.trimmingCharacters(in: .whitespacesAndNewlines) == result.text.trimmingCharacters(in: .whitespacesAndNewlines) else {
                throw AudioArchiveError.conflictingRecording
            }
        }
        guard let audio = update.capture?.audio else { return }
        guard audio.byteCount > 0, audio.byteCount <= Int64(Int.max), audio.sha256.count == 64 else { throw AudioArchiveError.conflictingRecording }
        if let recording {
            guard let info = recording.info, info.source.hasPrefix("unified/"),
                  info.sha256 == audio.sha256, Int64(info.byteCount) == audio.byteCount else { throw AudioArchiveError.conflictingRecording }
        }
    }

    func hide(captureIDs: Set<UUID>, entryIDs: Set<UUID>, lease: AccountPartitionLease) throws {
        try Task.checkCancellation()
        guard lease.isActive else { throw LibraryAgentError.accountChanged }
        do {
            for row in try rows(linkedTo: captureIDs) + rows(withIDs: entryIDs) where !row.isHidden { row.isHidden = true }
            for recording in try recordings(withIDs: captureIDs) where !recording.isHidden { recording.isHidden = true }
            guard lease.isActive else { throw LibraryAgentError.accountChanged }
            if context.hasChanges { try context.save() }
        } catch {
            context.rollback()
            throw error
        }
    }

    func hideAll(lease: AccountPartitionLease) throws {
        try Task.checkCancellation()
        guard lease.isActive else { throw LibraryAgentError.accountChanged }
        do {
            let unified = Set(try context.fetch(FetchDescriptor<AudioRecording>()).filter(\.isUnified).map { recording in
                if !recording.isHidden { recording.isHidden = true }
                return recording.id
            })
            for row in try context.fetch(FetchDescriptor<HistoryEntry>(predicate: #Predicate { !$0.isHidden }))
            where row.isShared || row.audioRecordingID.map(unified.contains) == true {
                row.isHidden = true
            }
            guard lease.isActive else { throw LibraryAgentError.accountChanged }
            if context.hasChanges { try context.save() }
        } catch {
            context.rollback()
            throw error
        }
    }

    private func rows(linkedTo ids: Set<UUID>) throws -> [HistoryEntry] {
        try Self.chunks(ids).flatMap { chunk in
            try context.fetch(FetchDescriptor<HistoryEntry>(predicate: #Predicate { entry in
                entry.audioRecordingID.flatMap { chunk.contains($0) } ?? false
            }))
        }
    }

    private func rows(withIDs ids: Set<UUID>) throws -> [HistoryEntry] {
        try Self.chunks(ids).flatMap { chunk in
            try context.fetch(FetchDescriptor<HistoryEntry>(predicate: #Predicate { chunk.contains($0.id) }))
        }
    }

    func visibleRecordingIDs(in ids: Set<UUID>) throws -> Set<UUID> {
        Set(try recordings(withIDs: ids).filter { !$0.isHidden && $0.isUnified }.map(\.id))
    }

    private func recordings(withIDs ids: Set<UUID>) throws -> [AudioRecording] {
        try Self.chunks(ids).flatMap { chunk in
            try context.fetch(FetchDescriptor<AudioRecording>(predicate: #Predicate { chunk.contains($0.id) }))
        }
    }

    private nonisolated static func chunks(_ ids: Set<UUID>) -> [[UUID]] {
        let sorted = Array(ids)
        return stride(from: 0, to: sorted.count, by: 256).map { Array(sorted[$0..<min($0 + 256, sorted.count)]) }
    }

    private func storedCursor() throws -> LibraryProjectionCursor? {
        var query = FetchDescriptor<LibraryProjectionCursor>()
        query.fetchLimit = 1
        return try context.fetch(query).first
    }

    private func store(_ cursor: DictationCatalogCursor) throws {
        let data = try JSONEncoder().encode(cursor)
        if let stored = try storedCursor() {
            if stored.cursor != data { stored.cursor = data }
        } else {
            context.insert(LibraryProjectionCursor(cursor: data))
        }
    }
}
