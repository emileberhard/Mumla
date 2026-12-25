import SwiftData
import SwiftUI

struct PendingWordSuggestions<Content: View>: View {
    private let suggestions: [WordSuggestion]
    private let content: ([WordSuggestion]) -> Content
    @Query private var answered: [VocabularyEntry]

    init(_ suggestions: [WordSuggestion], @ViewBuilder content: @escaping ([WordSuggestion]) -> Content) {
        self.suggestions = suggestions
        self.content = content
        let ids = suggestions.map(\.id)
        _answered = Query(filter: #Predicate<VocabularyEntry> { ids.contains($0.id) }, animation: .snappy)
    }

    var body: some View {
        content(suggestions.pending(answeredIDs: Set(answered.map(\.id))))
    }
}

struct WordSuggestionsSection: View {
    let suggestions: [WordSuggestion]
    let add: (WordSuggestion) -> Void
    let refuse: (WordSuggestion) -> Void
    @State private var lastRefused: WordSuggestion?

    var body: some View {
        if !suggestions.isEmpty || lastRefused != nil {
            Section {
                ForEach(suggestions) { suggestion in
                    WordSuggestionRow(suggestion: suggestion) {
                        withAnimation(.snappy) {
                            lastRefused = nil
                            add(suggestion)
                        }
                    } refuse: {
                        withAnimation(.snappy) {
                            lastRefused = suggestion
                            refuse(suggestion)
                        }
                    }
                }
            } header: {
                HStack {
                    Text("\(suggestions.count) New Words?")
                        .contentTransition(.numericText(countsDown: true))
                    Spacer()
                    if let lastRefused {
                        Button {
                            withAnimation(.snappy) {
                                self.lastRefused = nil
                                add(lastRefused)
                            }
                        } label: {
                            Label(lastRefused.term, systemImage: "arrow.uturn.backward")
                        }
                        .font(.subheadline)
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Add \(lastRefused.term) After All")
                    }
                }
            }
        }
    }
}

private struct WordSuggestionRow: View {
    let suggestion: WordSuggestion
    let add: () -> Void
    let refuse: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(spacing: 12))
        layout {
            VStack(alignment: .leading, spacing: 2) {
                Text(suggestion.term)
                    .font(.title2.weight(.semibold))
                if !suggestion.heard.isEmpty {
                    Text(misheard)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spokenLabel)

            HStack(spacing: 12) {
                Button("Don't Add \(suggestion.term)", systemImage: "xmark", action: refuse)
                    .buttonStyle(.bordered)
                    #if os(iOS)
                    .tint(.primary)
                    #endif
                Button("Add \(suggestion.term)", systemImage: "checkmark", action: add)
                    .buttonStyle(.borderedProminent)
            }
            .labelStyle(.iconOnly)
            .buttonBorderShape(.circle)
            .controlSize(.large)
            .fontWeight(.semibold)
        }
        .padding(.vertical, 4)
    }

    private var misheard: AttributedString {
        suggestion.heard.reduce(into: AttributedString()) { text, spelling in
            if !text.characters.isEmpty { text += AttributedString("   ") }
            var struck = AttributedString(spelling.replacing(" ", with: "\u{00A0}"))
            struck.swiftUI.strikethroughStyle = .single
            text += struck
        }
    }

    private var spokenLabel: Text {
        suggestion.heard.isEmpty
            ? Text(suggestion.term)
            : Text("\(suggestion.term), heard as \(suggestion.heard.formatted(.list(type: .or)))")
    }
}
