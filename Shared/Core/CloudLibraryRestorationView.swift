import SwiftUI

struct CloudLibraryRestorationView: View {
    let dataStore: MumlaDataStore
    @State private var showsCloudRestoreConfirmation = false
    @State private var expectedOwnerID: String?
    @State private var errorMessage: String?

    var body: some View {
        if dataStore.cloudDeletionNeedsDecision {
            VStack(alignment: .leading, spacing: 8) {
                Label("Your dictations were deleted from iCloud", systemImage: "icloud.slash")
                Text("They're still on this device. Sync is paused until you put them back.").font(.caption)
                Button("Put Back in iCloud…") {
                    expectedOwnerID = dataStore.confirmedAccountID
                    showsCloudRestoreConfirmation = true
                }
                if let errorMessage { Text(errorMessage).foregroundStyle(.red) }
            }
            .confirmationDialog("Put this device's dictations back in iCloud?", isPresented: $showsCloudRestoreConfirmation, titleVisibility: .visible) {
                Button("Put Back") {
                    Task {
                        do {
                            guard let expectedOwnerID else { throw CancellationError() }
                            try await dataStore.restoreIntentionallyDeletedCloudLibrary(expectedOwnerID: expectedOwnerID); errorMessage = nil }
                        catch { errorMessage = error.localizedDescription }
                    }
                }
            }
        }
    }
}
