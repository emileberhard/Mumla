import Foundation
import Observation
import SwiftData

nonisolated struct WordSuggestion: Codable, Hashable, Identifiable, Sendable {
    let term: String
    let heard: [String]
    let count: Int

    var id: String { VocabularyTerm.identifier(for: term) ?? "" }

    static func areValid(_ suggestions: [WordSuggestion]) -> Bool {
        suggestions.count <= 50 && Set(suggestions.map(\.id)).count == suggestions.count && suggestions.allSatisfy { suggestion in
            suggestion.count > 0 && suggestion.heard.count <= 3 && ([suggestion.term] + suggestion.heard).allSatisfy {
                VocabularyTerm.displayText(from: $0) != nil && $0.count <= 64
            }
        }
    }
}

nonisolated extension [WordSuggestion] {
    func pending(answeredIDs: Set<String>) -> [WordSuggestion] {
        filter { !answeredIDs.contains($0.id) }
            .sorted { $0.count == $1.count ? $0.term < $1.term : $0.count > $1.count }
    }
}

nonisolated struct WordSuggestionPayload: Codable {
    private static let currentVersion = 1

    let version: Int
    let suggestions: [WordSuggestion]

    static func encode(_ suggestions: [WordSuggestion]) throws -> String {
        String(decoding: try JSONEncoder().encode(WordSuggestionPayload(version: currentVersion, suggestions: suggestions)), as: UTF8.self)
    }

    static func decode(_ text: String) -> [WordSuggestion] {
        guard let payload = try? JSONDecoder().decode(WordSuggestionPayload.self, from: Data(text.utf8)),
              payload.version == currentVersion, WordSuggestion.areValid(payload.suggestions) else { return [] }
        return payload.suggestions
    }
}

@MainActor
@Observable
final class WordSuggestions {
    private(set) var all: [WordSuggestion] = []
    @ObservationIgnored private let preferences: CloudPreferenceStore?
    var owner: String? { didSet { reload() } }
    private var key: String? { owner.map { "\(SharedPreferenceKey.wordSuggestions).\($0)" } }

    init(preferences: CloudPreferenceStore?) {
        self.preferences = preferences
        preferences?.observeRemoteChanges { [weak self] changedKeys in
            guard let self, let key = self.key, changedKeys?.contains(key) ?? true else { return }
            reload()
        }
    }

    func replace(with suggestions: [WordSuggestion]) throws {
        if let key { preferences?.set(try WordSuggestionPayload.encode(suggestions), forKey: key) }
        all = suggestions
    }

    private func reload() {
        guard let preferences, let key else { all = []; return }
        all = WordSuggestionPayload.decode(preferences.string(forKey: key))
    }
}

extension MumlaDataStore {
    struct WordSuggestionOutcome {
        let kept: [String]
        let known: [String]
        let refused: [String]
    }

    func suggestWords(_ suggestions: [WordSuggestion]) throws -> WordSuggestionOutcome {
        let answers = Dictionary(uniqueKeysWithValues: try answers(to: suggestions).map { ($0.id, $0.isTombstone) })
        let kept = suggestions.filter { answers[$0.id] == nil }
        try wordSuggestions.replace(with: kept)
        return WordSuggestionOutcome(
            kept: kept.map(\.term),
            known: suggestions.filter { answers[$0.id] == false }.map(\.term),
            refused: suggestions.filter { answers[$0.id] == true }.map(\.term)
        )
    }

    func pendingWordSuggestions() throws -> [WordSuggestion] {
        let suggestions = wordSuggestions.all
        return suggestions.pending(answeredIDs: Set(try answers(to: suggestions).map(\.id)))
    }

    func refusedVocabularyTerms() throws -> [String] {
        try container.mainContext.fetch(FetchDescriptor<VocabularyEntry>(
            predicate: #Predicate { $0.isTombstone }, sortBy: [SortDescriptor(\.normalizedText)]
        )).map(\.text)
    }

    private func answers(to suggestions: [WordSuggestion]) throws -> [VocabularyEntry] {
        let ids = suggestions.map(\.id)
        return try container.mainContext.fetch(FetchDescriptor<VocabularyEntry>(predicate: #Predicate { ids.contains($0.id) }))
    }
}
