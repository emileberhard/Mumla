import SwiftUI

struct HistoryStatisticsSections: View {
    let stats: HistoryStats?

    var body: some View {
        if let stats, stats.entryCount > 0 {
            Section("Statistics") {
                LabeledContent("Transcripts", value: stats.entryCount.formatted())
                LabeledContent("Words", value: stats.wordCount.formatted())
                LabeledContent("On Disk", value: stats.storeSizeInBytes.formatted(.byteCount(style: .file)))
                if let oldest = stats.oldest {
                    LabeledContent("Since", value: oldest.formatted(date: .abbreviated, time: .omitted))
                }
            }
            if stats.entriesPerDevice.count > 1 {
                Section("Devices") {
                    ForEach(stats.entriesPerDevice, id: \.name) { device in
                        LabeledContent(device.name, value: device.count.formatted())
                    }
                }
            }
        }
    }
}
