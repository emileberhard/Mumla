import Foundation
import SwiftData

enum HistoryPaging {
    static let pageSize = 60

    static func prefetchIDs<Row: Identifiable>(_ rows: [Row]) -> Set<Row.ID> {
        Set(rows.suffix(pageSize / 2).map(\.id))
    }

    static func newestVisible(matching query: String, limit: Int) -> FetchDescriptor<HistoryEntry> {
        var descriptor = FetchDescriptor(
            predicate: HistoryEntry.visible(matching: query),
            sortBy: [SortDescriptor(\HistoryEntry.createdAt, order: .reverse)]
        )
        descriptor.fetchLimit = limit
        return descriptor
    }

    static func newestRecordings(limit: Int) -> FetchDescriptor<AudioRecording> {
        var descriptor = FetchDescriptor(sortBy: [SortDescriptor(\AudioRecording.createdAt, order: .reverse)])
        descriptor.fetchLimit = limit
        return descriptor
    }

    static func transcripts(of page: [AudioRecording], limit: Int) -> FetchDescriptor<HistoryEntry> {
        let start = page.count == limit ? page.last?.createdAt ?? .distantPast : .distantPast
        return FetchDescriptor(
            predicate: #Predicate { !$0.isHidden && $0.audioRecordingID != nil && $0.createdAt >= start },
            sortBy: [SortDescriptor(\HistoryEntry.createdAt, order: .reverse)]
        )
    }

    static func latestTranscripts(_ newestFirst: [HistoryEntry]) -> [UUID: String] {
        var texts: [UUID: String] = [:]
        for entry in newestFirst {
            if let id = entry.audioRecordingID, texts[id] == nil { texts[id] = entry.text }
        }
        return texts
    }
}
