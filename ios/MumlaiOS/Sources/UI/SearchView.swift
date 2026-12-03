import SwiftData
import SwiftUI

struct SearchView: View {
    @Query(
        filter: #Predicate<VocabularyEntry> { !$0.isTombstone },
        sort: [SortDescriptor(\VocabularyEntry.text, comparator: .localizedStandard)]
    ) private var terms: [VocabularyEntry]
    @State private var query = ""
    @State private var searchedQuery = ""
    @State private var path: [TranscriptRoute] = []

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if query.isEmpty {
                    List {
                        if !terms.isEmpty {
                            Section("Dictionary") {
                                ForEach(terms, id: \.id) { term in
                                    Button {
                                        query = term.text
                                    } label: {
                                        Label(term.text, systemImage: "magnifyingglass")
                                            .foregroundStyle(.primary)
                                    }
                                }
                            }
                        }
                    }
                } else if !searchedQuery.isEmpty {
                    SearchResults(query: searchedQuery) { path.append(.transcript($0)) }
                }
            }
            .listStyle(.plain)
            .navigationTitle("Search")
            .toolbarTitleDisplayMode(.inlineLarge)
            .transcriptDestinations()
        }
        .searchable(text: $query, prompt: "Search transcripts")
        .task(id: query) {
            if !query.isEmpty, !searchedQuery.isEmpty {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            }
            searchedQuery = query
        }
    }
}

private struct SearchResults: View {
    let query: String
    let open: (UUID) -> Void

    var body: some View {
        VisibleHistoryPages(query: query) { entries, loadMore in
            let results = entries.latestPerRecording()
            let prefetch = HistoryPaging.prefetchIDs(results)
            List(results) { entry in
                TranscriptRow(entry: entry) { open(entry.id) }
                    .onAppear { if prefetch.contains(entry.id) { loadMore?() } }
            }
            .overlay {
                if results.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
        }
        .id(query)
    }
}
