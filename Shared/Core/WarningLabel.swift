import SwiftUI

struct WarningLabel: View {
    let text: Text
    var systemImage = "exclamationmark.triangle.fill"

    var body: some View {
        Label {
            text
        } icon: {
            Image(systemName: systemImage)
                .foregroundStyle(.orange)
        }
    }
}
