import SwiftUI

struct OfflineDictationsView: View {
    let unfinished: UnfinishedDictations
    @State private var choosing = false
    @State private var failed = false

    var body: some View {
        if !unfinished.offlineDictations.isEmpty {
            Button("Recover Offline Dictation…") { choosing = true }
                .confirmationDialog("Which recording should be added to this iCloud account?", isPresented: $choosing, titleVisibility: .visible) {
                    ForEach(unfinished.offlineDictations) { recording in
                        Button {
                            do { try unfinished.recover(recording) }
                            catch { failed = true }
                        } label: {
                            Text(recording.startedAt, format: .dateTime.year().month().day().hour().minute().second())
                        }
                    }
                }
                .alert("Couldn't add the recording", isPresented: $failed) {}
                .padding(.bottom, 8)
        }
    }
}
