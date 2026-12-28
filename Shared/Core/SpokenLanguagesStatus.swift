import SwiftUI

struct SpokenLanguagesStatus: View {
    let owner: SpokenLanguagesOwner
    let library: UnifiedDictationLibrary

    var body: some View {
        switch owner {
        case .unavailable(.checking):
            LabeledContent("Loading your languages from iCloud") {
                ProgressView()
                    .controlSize(.small)
            }
        case .unavailable(.signedOut):
            Label("Sign in to iCloud to change your languages.", systemImage: "icloud.slash")
        case .unavailable(.unreachable):
            WarningLabel(text: Text("Can't reach iCloud to load your languages."), systemImage: "exclamationmark.icloud")
        case .local, .profile:
            switch library.languagesSave {
            case .saving:
                LabeledContent("Saving") {
                    ProgressView()
                        .controlSize(.small)
                }
            case .failed:
                WarningLabel(text: Text("Couldn't save your languages."))
            case nil:
                EmptyView()
            }
        }
    }
}
