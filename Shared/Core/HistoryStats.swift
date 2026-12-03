import Foundation
import SwiftData

extension HistoryEntry {
    static func visible(matching searchText: String) -> Predicate<HistoryEntry> {
        searchText.isEmpty
            ? #Predicate { !$0.isHidden }
            : #Predicate { !$0.isHidden && $0.text.localizedStandardContains(searchText) }
    }
}

/// Aggregates shown in the history UI on both platforms. A pure function of
/// the already-fetched entries plus the store's size on disk.
nonisolated struct HistoryStats: Sendable {
    let entryCount: Int
    let wordCount: Int
    let oldest: Date?
    let storeSizeInBytes: Int64
    let entriesPerDevice: [(name: String, count: Int)]

    init(entries: [HistoryEntry], storeSizeInBytes: Int64) {
        entryCount = entries.count
        wordCount = entries.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }
        oldest = entries.map(\.createdAt).min()
        self.storeSizeInBytes = storeSizeInBytes
        entriesPerDevice = Dictionary(grouping: entries, by: { DictationLibraryPresentation.sourceName($0.deviceName) })
            .map { (name: $0.key.isEmpty ? String(localized: "Unknown") : $0.key, count: $0.value.count) }
            .sorted {
                $0.count == $1.count
                    ? $0.name.localizedStandardCompare($1.name) == .orderedAscending
                    : $0.count > $1.count
            }
    }

    @concurrent
    static func load(from container: ModelContainer, storeSizeInBytes: Int64) async throws -> HistoryStats {
        var descriptor = FetchDescriptor<HistoryEntry>(predicate: HistoryEntry.visible(matching: ""))
        descriptor.propertiesToFetch = [\.text, \.createdAt, \.deviceName]
        return HistoryStats(entries: try ModelContext(container).fetch(descriptor), storeSizeInBytes: storeSizeInBytes)
    }
}
