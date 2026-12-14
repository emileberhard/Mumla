import Foundation
import SwiftData

enum HistoryPaging {
    static let pageSize = 60
    static let captureLead: TimeInterval = 3_600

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

    static func timelineStart(of page: [HistoryEntry], hasMore: Bool) -> Date {
        hasMore ? page.last?.createdAt ?? .distantPast : .distantPast
    }

    static func recordings(since start: Date) -> FetchDescriptor<AudioRecording> {
        FetchDescriptor(predicate: #Predicate { $0.createdAt >= start }, sortBy: [SortDescriptor(\AudioRecording.createdAt, order: .reverse)])
    }

    static func hiddenTranscripts(since start: Date) -> FetchDescriptor<HistoryEntry> {
        FetchDescriptor(predicate: #Predicate { $0.isHidden && $0.createdAt >= start })
    }
}
