import Foundation
import SpeechKit

nonisolated struct DictationEntry: Codable, Equatable, Sendable {
    enum Archive: String, Codable, Sendable {
        case library
        case local
    }

    enum State: String, Codable, Sendable {
        case writing
        case ready
    }

    struct Result: Codable, Equatable, Sendable {
        let text: String
        let unfilteredText: String?
        let model: String
    }

    let id: UUID
    let startedAt: Date
    var archive: Archive
    var owner: String?
    var pendingOwner: String?
    var state: State
    var lease: CaptureLease
    var durationMilliseconds: Int?
    var disposition: DictationDisposition?
    var result: Result?
    var uncertainDispatches: Int? = 0
    var lastSentAt: Date?

    var sends: Int { uncertainDispatches ?? (disposition == nil || disposition == .uncertainDispatch ? 1 : 0) }

    mutating func reserveSend(after sent: Int, in inbox: DictationInbox) throws {
        guard disposition != .canceled else { throw CancellationError() }
        uncertainDispatches = sent + 1
        lastSentAt = .now
        try inbox.save(self)
    }

    mutating func apply(_ outcome: DictationOutcome) {
        disposition = outcome.disposition
        uncertainDispatches = outcome.uncertainDispatches
        lastSentAt = outcome.uncertainDispatches > 0 ? .now : nil
        result = outcome.spoken
    }
}

nonisolated extension DictationOutcome {
    var spoken: DictationEntry.Result? {
        guard let transcript, TranscriptSoundEvents.containsSpeech(transcript.text) else { return nil }
        return .init(text: transcript.text, unfilteredText: transcript.unfilteredText, model: model)
    }
}

nonisolated struct DictationInbox: Sendable {
    static let capacityBytes: Int64 = 240_000_000
    static let abandonedAfter: TimeInterval = 60

    let root: URL

    func captureFolder(_ id: UUID) -> URL {
        root.appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    func entryURL(_ id: UUID) -> URL {
        let path = root.appending(path: "\(id.uuidString).attempt.json")
        let canceled = path.appendingPathExtension("canceled")
        return FileManager.default.fileExists(atPath: canceled.path) ? canceled : path
    }

    func save(_ entry: DictationEntry) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = entryURL(entry.id)
        do {
            try JSONEncoder().encode(entry).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            if entry.disposition == .canceled, url.pathExtension != "canceled" {
                try FileManager.default.moveItem(at: url, to: url.appendingPathExtension("canceled"))
            }
            throw error
        }
    }

    func entry(_ id: UUID) -> DictationEntry? {
        let url = entryURL(id)
        guard var entry = try? JSONDecoder().decode(DictationEntry.self, from: Data(contentsOf: url)) else { return nil }
        if url.pathExtension == "canceled" { entry.disposition = .canceled }
        return entry
    }

    func entries() -> [DictationEntry] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.filter { $0.hasSuffix(".attempt.json") || $0.hasSuffix(".attempt.json.canceled") }
            .compactMap { UUID(uuidString: String($0.prefix { $0 != "." })) }.compactMap(entry)
    }

    func remove(_ id: UUID) throws {
        let folder = captureFolder(id)
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
        try? FileManager.default.removeItem(at: entryURL(id))
    }

    static func isOrphaned(_ entry: DictationEntry, launch: UUID, bootSession: String? = BootSession.current,
                           uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        entry.state == .writing && entry.lease.isAbandoned(by: launch, bootSession: bootSession, uptime: uptime)
    }

    static func isAdoptable(_ entry: DictationEntry, launch: UUID, bootSession: String? = BootSession.current,
                            uptime: TimeInterval = ProcessInfo.processInfo.systemUptime, after silence: TimeInterval = abandonedAfter) -> Bool {
        entry.state == .ready
            || entry.lease.isAbandoned(by: launch, bootSession: bootSession, uptime: uptime, after: silence)
    }
}
