import SwiftData
import SwiftUI

struct DictionaryView: View {
    let suggestions: [WordSuggestion]
    @Environment(DictationCoordinator.self) private var coordinator
    @Query(
        filter: #Predicate<VocabularyEntry> { !$0.isTombstone },
        sort: [SortDescriptor(\VocabularyEntry.text, comparator: .localizedStandard), SortDescriptor(\VocabularyEntry.id)],
        animation: .snappy
    ) private var entries: [VocabularyEntry]
    @State private var answers = 0
    @State private var isAdding = false
    @State private var newTerm = ""

    var body: some View {
        List {
            WordSuggestionsSection(suggestions: suggestions) { suggestion in
                coordinator.dataStore.addVocabularyTerm(suggestion.term)
                answers += 1
            } refuse: { suggestion in
                coordinator.dataStore.refuseVocabularyTerm(suggestion.term)
                answers += 1
            }
            ForEach(entries, id: \.id) { entry in
                NavigationLink {
                    EditVocabularyTermView(entry: entry)
                } label: {
                    Text(entry.text)
                }
            }
            .onDelete { offsets in
                for entry in offsets.map({ entries[$0] }) { coordinator.dataStore.removeVocabularyTerm(entry) }
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: answers)
        .navigationTitle("Dictionary")
        .toolbarTitleDisplayMode(.inlineLarge)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Add Word", systemImage: "plus") {
                    newTerm = ""
                    isAdding = true
                }
            }
        }
        .overlay {
            if entries.isEmpty && suggestions.isEmpty {
                ContentUnavailableView {
                    Label("No Words", systemImage: "character.book.closed")
                } actions: {
                    Button("Add Word") {
                        newTerm = ""
                        isAdding = true
                    }
                    .buttonStyle(.glassProminent)
                }
            }
        }
        .alert("Add Word", isPresented: $isAdding) {
            TextField("Word or phrase", text: $newTerm)
                .textInputAutocapitalization(.words)
                .autocorrectionDisabled()
            Button("Cancel", role: .cancel) {}
            Button("Add") {
                coordinator.dataStore.addVocabularyTerm(newTerm)
            }
            .disabled(VocabularyTerm.displayText(from: newTerm) == nil)
        }
    }
}

private struct EditVocabularyTermView: View {
    @Environment(DictationCoordinator.self) private var coordinator
    @Environment(\.dismiss) private var dismiss
    let entry: VocabularyEntry
    @State private var text: String

    init(entry: VocabularyEntry) {
        self.entry = entry
        _text = State(initialValue: entry.text)
    }

    var body: some View {
        Form {
            Section {
                TextField("Word or phrase", text: $text)
                    .textInputAutocapitalization(.words)
                    .autocorrectionDisabled()
            }

            Section {
                Button("Delete Word", role: .destructive) {
                    coordinator.dataStore.removeVocabularyTerm(entry)
                    dismiss()
                }
            }
        }
        .navigationTitle("Edit Word")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    coordinator.dataStore.updateVocabularyTerm(entry, to: text)
                    dismiss()
                }
                .disabled(VocabularyTerm.displayText(from: text) == nil)
            }
        }
    }
}
