import Foundation

extension [HistoryEntry] {
    func latestPerRecording() -> [HistoryEntry] {
        var seen = Set<UUID>()
        return filter { entry in
            guard let recording = entry.audioRecordingID else { return true }
            return seen.insert(recording).inserted
        }
    }
}

enum TranscriptTimelineItem: Identifiable {
    case transcript(HistoryEntry)
    case untranscribed(AudioRecording)

    var id: UUID {
        switch self {
        case .transcript(let entry): entry.id
        case .untranscribed(let recording): recording.id
        }
    }

    var createdAt: Date {
        switch self {
        case .transcript(let entry): entry.createdAt
        case .untranscribed(let recording): recording.createdAt
        }
    }
}

enum TranscriptTimeline {
    static func items(visible: [HistoryEntry], hidden: [HistoryEntry], recordings: [AudioRecording]) -> [TranscriptTimelineItem] {
        let transcribed = Set((visible + hidden).compactMap(\.audioRecordingID))
        let untranscribed = recordings.filter { !$0.isHidden && !transcribed.contains($0.id) }
        return (visible.latestPerRecording().map(TranscriptTimelineItem.transcript) + untranscribed.map(TranscriptTimelineItem.untranscribed))
            .sorted { $0.createdAt > $1.createdAt }
    }
}

struct TranscriptDay<Item: Identifiable>: Identifiable {
    let id: Date
    let title: String
    private(set) var entries: [Item]

    static func grouping(_ items: [Item], by date: (Item) -> Date, calendar: Calendar = .current, now: Date = .now) -> [TranscriptDay] {
        var days: [TranscriptDay] = []
        for item in items {
            let day = calendar.startOfDay(for: date(item))
            if days.last?.id == day {
                days[days.count - 1].entries.append(item)
            } else {
                days.append(TranscriptDay(id: day, title: day.transcriptDayTitle(calendar: calendar, now: now), entries: [item]))
            }
        }
        return days
    }
}

extension Date {
    func transcriptDayTitle(calendar: Calendar = .current, now: Date = .now) -> String {
        if calendar.isDate(self, inSameDayAs: now) {
            return String(localized: "Today")
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(self, inSameDayAs: yesterday) {
            return String(localized: "Yesterday")
        }
        if let weekAgo = calendar.date(byAdding: .day, value: -6, to: calendar.startOfDay(for: now)), self >= weekAgo {
            return formatted(.dateTime.weekday(.wide))
        }
        if calendar.isDate(self, equalTo: now, toGranularity: .year) {
            return formatted(.dateTime.weekday(.wide).day().month(.wide))
        }
        return formatted(.dateTime.day().month(.wide).year())
    }
}
