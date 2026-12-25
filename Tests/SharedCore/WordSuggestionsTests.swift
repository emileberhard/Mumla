import Foundation
import SwiftData
import Testing

@Suite("Word suggestions")
@MainActor
final class WordSuggestionsTests {
    private let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    private let zephyrine = WordSuggestion(term: "Zephyrine", heard: ["zeffer een"], count: 12)
    private let quillmere = WordSuggestion(term: "Quillmere", heard: [], count: 3)

    deinit { try? FileManager.default.removeItem(at: directory) }

    private func makeStore() -> MumlaDataStore {
        MumlaDataStore(directoryURL: directory, cloudSyncEnabled: false)
    }

    private func queuedIDs(in store: MumlaDataStore) throws -> [String] {
        try ModelContext(store.container).fetch(FetchDescriptor<VocabularySyncChange>()).map(\.entryID)
    }

    @Test func acceptedWordEntersTheDictionaryAndLeavesTheSuggestions() throws {
        let store = makeStore()
        #expect(try store.suggestWords([quillmere, zephyrine]).kept == ["Quillmere", "Zephyrine"])
        #expect(try store.pendingWordSuggestions() == [zephyrine, quillmere])

        store.addVocabularyTerm(zephyrine.term)

        #expect(store.vocabularyTerms == ["Zephyrine"])
        #expect(try store.pendingWordSuggestions() == [quillmere])
    }

    @Test func refusedWordStaysRefusedAndQueuesItsTombstone() throws {
        let store = makeStore()
        _ = try store.suggestWords([zephyrine])
        store.refuseVocabularyTerm(zephyrine.term)

        #expect(store.vocabularyTerms.isEmpty)
        #expect(try store.pendingWordSuggestions().isEmpty)
        #expect(try queuedIDs(in: store) == [zephyrine.id])

        let rerun = try store.suggestWords([WordSuggestion(term: "ZEPHYRINE", heard: ["zeffer een"], count: 20), quillmere])
        #expect(rerun.kept == ["Quillmere"])
        #expect(rerun.refused == ["ZEPHYRINE"])
        #expect(try store.pendingWordSuggestions() == [quillmere])
        #expect(try store.refusedVocabularyTerms() == ["Zephyrine"])
    }

    @Test func refusedWordAddedByHandComesBack() throws {
        let store = makeStore()
        store.refuseVocabularyTerm("Zephyrine")
        store.addVocabularyTerm("Zephyrine")

        #expect(store.vocabularyTerms == ["Zephyrine"])
        #expect(try store.refusedVocabularyTerms().isEmpty)
    }

    @Test func knownWordIsNeitherSuggestedNorRemovedByALateRefusal() throws {
        let store = makeStore()
        store.addVocabularyTerm("zephyrine")

        let outcome = try store.suggestWords([zephyrine])
        #expect(outcome.known == ["Zephyrine"])
        #expect(outcome.kept.isEmpty)

        store.refuseVocabularyTerm("Zephyrine")
        #expect(store.vocabularyTerms == ["zephyrine"])
    }

    @Test(arguments: [
        #"{"version":0,"suggestions":[{"term":"Zephyrine","heard":[],"count":1}]}"#,
        #"{"version":2,"words":["Zephyrine"]}"#,
        #"{"version":1,"suggestions":[{"term":"Zephyrine"}]}"#,
        #"{"version":1,"suggestions":[{"term":" ","heard":[],"count":1}]}"#,
        "not json",
    ])
    func unreadablePayloadShowsNothingUntilTheNextProducerRun(payload: String) throws {
        let suite = "WordSuggestions-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(payload, forKey: "\(SharedPreferenceKey.wordSuggestions).first")

        let suggestions = WordSuggestions(preferences: CloudPreferenceStore(defaults: defaults))
        suggestions.owner = "first"
        #expect(suggestions.all.isEmpty)

        try suggestions.replace(with: [zephyrine])
        suggestions.owner = "second"
        #expect(suggestions.all.isEmpty)
        suggestions.owner = "first"
        #expect(suggestions.all == [zephyrine])
    }

    @Test func requestsAcceptOnlyBoundedDistinctWords() throws {
        func validate(_ suggestions: [WordSuggestion]?) throws {
            try LibraryAgentRequest(formatVersion: 1, createdAt: .now, operation: "dictionary-suggest", accountHash: nil, text: nil,
                                    limit: nil, offset: nil, id: nil, terms: nil, suggestions: suggestions).validate(now: .now)
        }
        let many = (1...51).map { WordSuggestion(term: "word \($0)", heard: [], count: 1) }
        try validate([])
        try validate(Array(many.dropLast()))
        let rejected: [[WordSuggestion]?] = [
            nil, many, [zephyrine, WordSuggestion(term: "zephyrine", heard: [], count: 1)],
            [WordSuggestion(term: "Zephyrine", heard: ["a", "b", "c", "d"], count: 1)],
            [WordSuggestion(term: "Zephyrine", heard: [], count: 0)],
            [WordSuggestion(term: String(repeating: "z", count: 65), heard: [], count: 1)],
        ]
        for suggestions in rejected {
            #expect(throws: LibraryAgentError.invalidRequest) { try validate(suggestions) }
        }
    }
}
