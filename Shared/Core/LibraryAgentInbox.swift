import DictationLibrary
import Foundation
import SwiftData
#if os(iOS)
import UIKit
#endif

nonisolated struct LibraryAgentRequest: Codable, Sendable {
    nonisolated enum Operation: String, Codable, Sendable {
        case status, deliveries, list, search, audio, export
        case legacyInspect = "legacy-inspect"
        case legacyReconcile = "legacy-reconcile"
        case dictionaryList = "dictionary-list"
        case dictionaryAdd = "dictionary-add"
        case dictionaryRemove = "dictionary-remove"
        case dictionarySuggest = "dictionary-suggest"
        case dictionarySuggestions = "dictionary-suggestions"
    }

    let formatVersion: Int
    let createdAt: Date
    let operation: Operation
    let accountHash: String?
    let text: String?
    let limit: Int?
    let offset: Int?
    let id: UUID?
    let terms: [String]?
    var suggestions: [WordSuggestion]?

    func validate(now: Date) throws {
        guard formatVersion == 1, abs(createdAt.timeIntervalSince(now)) < 600,
              (1...200).contains(limit ?? 50), (offset ?? 0) >= 0,
              (text?.utf8.count ?? 0) <= 4_096 else { throw LibraryAgentError.invalidRequest }
        let isComplete = switch operation {
        case .search: text?.isEmpty == false
        case .audio: id != nil
        case .legacyReconcile: accountHash?.count == 64
        case .dictionaryAdd, .dictionaryRemove:
            terms?.isEmpty == false && terms?.allSatisfy({ VocabularyTerm.identifier(for: $0) != nil }) == true
        case .dictionarySuggest: suggestions.map(WordSuggestion.areValid) == true
        case .status, .deliveries, .list, .export, .legacyInspect, .dictionaryList, .dictionarySuggestions: true
        }
        guard isComplete else { throw LibraryAgentError.invalidRequest }
    }

    var runsAlone: Bool { operation == .legacyReconcile }
    var hasTimeLimit: Bool { operation != .export && !runsAlone }
}

nonisolated enum LibraryAgentError: String, LocalizedError {
    case invalidRequest, busy, accountChanged, unavailable, responseTooLarge, timedOut, capacity
    var errorDescription: String? {
        switch self {
        case .invalidRequest: "The request is invalid or expired. Create a new request."
        case .busy: "A reconciliation must run alone. Wait for active commands to finish."
        case .capacity: "All 32 command slots are occupied. Completed requests expire after one hour."
        case .accountChanged: "The verified iCloud account changed. Inspect the library again."
        case .unavailable: "The library is unavailable. Open Mumla and check Settings."
        case .responseTooLarge: "The result exceeds the command budget. Request a smaller page."
        case .timedOut: "iCloud did not answer in time. A dictionary change may already be saved; list the dictionary before repeating it."
        }
    }
}

@MainActor
final class LibraryAgentInbox {
    private struct Running {
        let runsAlone: Bool
        let responseURL: URL
        let work: Task<Void, Never>
        let limit: Task<Void, Never>?
    }

    private let directory: URL
    private let timeLimit: Duration
    private let execute: @MainActor (LibraryAgentRequest) async throws -> Data
    private var running: [UUID: Running] = [:]
    #if os(iOS)
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    #endif

    init(directory: URL, timeLimit: Duration = .seconds(300), execute: @escaping @MainActor (LibraryAgentRequest) async throws -> Data) {
        self.directory = directory
        self.timeLimit = timeLimit
        self.execute = execute
    }

    @discardableResult
    func handle(_ url: URL) -> Bool {
        guard url.scheme == "mumla", url.host == "agent" else { return false }
        guard url.query == nil, url.fragment == nil,
              let id = UUID(uuidString: String(url.path.dropFirst())),
              url.path == "/" + id.uuidString else { return true }
        let folder = directory.appendingPathComponent(id.uuidString, isDirectory: true)
        let requestURL = folder.appendingPathComponent("request.json")
        let responseURL = folder.appendingPathComponent("response.json")
        guard isRegularDirectory(folder), isRegularFile(requestURL), !FileManager.default.fileExists(atPath: responseURL.path),
              running[id] == nil else { return true }
        do {
            try prune(excluding: folder)
            let size = try requestURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= 16_384 else { throw LibraryAgentError.invalidRequest }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            guard let request = try? decoder.decode(LibraryAgentRequest.self, from: Data(contentsOf: requestURL)) else {
                throw LibraryAgentError.invalidRequest
            }
            try request.validate(now: .now)
            guard request.runsAlone ? running.isEmpty : !running.values.contains(where: \.runsAlone) else { throw LibraryAgentError.busy }
            #if os(iOS)
            if backgroundTask == .invalid {
                backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Library agent command") { [weak self] in
                    self?.expire()
                }
            }
            #endif
            let work = Task {
                let result: Result<Data, any Error>
                do {
                    let data = try await execute(request)
                    try Task.checkCancellation()
                    guard data.count <= 8 * 1_024 * 1_024 else { throw LibraryAgentError.responseTooLarge }
                    result = .success(data)
                } catch { result = .failure(error) }
                finish(id, with: result)
            }
            let limit = request.hasTimeLimit ? Task {
                do { try await Task.sleep(for: timeLimit) } catch { return }
                finish(id, with: .failure(LibraryAgentError.timedOut))
            } : nil
            running[id] = Running(runsAlone: request.runsAlone, responseURL: responseURL, work: work, limit: limit)
        } catch {
            try? respond(to: responseURL, id: id, result: .failure(error))
        }
        return true
    }

    private func finish(_ id: UUID, with result: Result<Data, any Error>) {
        guard let finished = running.removeValue(forKey: id) else { return }
        finished.work.cancel()
        finished.limit?.cancel()
        try? respond(to: finished.responseURL, id: id, result: result)
        #if os(iOS)
        if running.isEmpty { endBackgroundTask() }
        #endif
    }

    #if os(iOS)
    private func expire() {
        for command in running.values { command.work.cancel() }
        endBackgroundTask()
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
    #endif

    private func respond(to url: URL, id: UUID, result: Result<Data, any Error>) throws {
        var object: [String: Any] = ["formatVersion": 1, "requestID": id.uuidString]
        switch result {
        case .success(let data):
            object["ok"] = true
            object["data"] = try JSONSerialization.jsonObject(with: data)
        case .failure(let error):
            object["ok"] = false
            let value = error as NSError
            object["error"] = ["code": (error as? LibraryAgentError)?.rawValue ?? "libraryFailure",
                               "domain": value.domain, "number": value.code,
                               "message": (error as? LibraryAgentError)?.localizedDescription ?? "The library operation failed. Check Mumla Settings; no source data was removed."]
        }
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func prune(excluding active: URL) throws {
        let folders = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
        for folder in folders where folder != active {
            guard let id = UUID(uuidString: folder.lastPathComponent), running[id] == nil, isRegularDirectory(folder) else { continue }
            let date = try folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantFuture
            if date < Date.now.addingTimeInterval(-3_600) { try FileManager.default.removeItem(at: folder) }
        }
        let remaining = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        guard remaining.count <= 32 else { throw LibraryAgentError.capacity }
    }

    private func isRegularDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return values.isDirectory == true && values.isSymbolicLink != true
    }

    private func isRegularFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }
}

nonisolated struct LibraryAgentHistory: Encodable, Sendable {
    let id: UUID
    let text: String
    let createdAt: Date
    let audioRecordingID: UUID?
    let source: String
    let providerDisplayName: String?
    let model: String?
    let kind: String?
    let delivery: String?
    let parentResultID: UUID?

    init(_ entry: HistoryEntry) {
        id = entry.id
        text = entry.text
        createdAt = entry.createdAt
        audioRecordingID = entry.audioRecordingID
        source = "wisprclone-legacy"
        providerDisplayName = entry.providerDisplayName
        model = nil
        kind = nil
        delivery = nil
        parentResultID = nil
    }

    init(source: String, result: DictationResultVersion) {
        id = result.id
        text = result.text
        createdAt = result.createdAt
        audioRecordingID = result.captureID
        self.source = source
        providerDisplayName = nil
        model = result.model
        kind = result.kind.rawValue
        delivery = result.delivery?.rawValue
        parentResultID = result.parentResultID
    }

    static func shared(entries: [DictationArchiveEntry], unpaired: [DictationResultVersion],
                       hiddenResultIDs: Set<UUID>, hiddenCaptureIDs: Set<UUID>) -> [LibraryAgentHistory] {
        let groups: [(source: String?, results: [DictationResultVersion])] = entries.map { ($0.capture.source as String?, $0.results) }
            + Dictionary(grouping: unpaired, by: \.captureID).values.map { (nil as String?, $0) }
        return groups.flatMap { source, results -> [LibraryAgentHistory] in
            let byID = Dictionary(results.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return SharedDictation.select(results.map(SharedDictation.result), source: source).rows.compactMap { row -> LibraryAgentHistory? in
                guard !hiddenResultIDs.contains(row.id),
                      !hiddenCaptureIDs.contains(row.captureID) || row.role == .retranscription,
                      let result = byID[row.id] else { return nil }
                return LibraryAgentHistory(source: source ?? "", result: result)
            }
        }
    }
}

actor LibraryHistoryReader {
    private var unified: [Data: Bool] = [:]
    private var cachedBytes = 0

    private func isUnified(_ recording: AudioRecording) -> Bool {
        let metadata = recording.metadata
        if let result = unified[metadata] { return result }
        let result = recording.isUnified
        if unified.count < 32_768, cachedBytes + metadata.count <= 16 * 1_024 * 1_024 {
            unified[metadata] = result
            cachedBytes += metadata.count
        }
        return result
    }

    func page(in container: ModelContainer,
              catalog: (entries: [DictationArchiveEntry], unpaired: [DictationResultVersion]),
              request: LibraryAgentRequest) throws -> (total: Int, rows: [LibraryAgentHistory]) {
        try Task.checkCancellation()
        let context = ModelContext(container)
        let history = FetchDescriptor<HistoryEntry>(predicate: #Predicate { !$0.isShared || $0.isHidden })
        var hiddenResults = Set<UUID>()
        var sharedIDs = Set<UUID>()
        var hiddenCaptures = Set<UUID>()
        for recording in try context.fetch(FetchDescriptor<AudioRecording>()) where isUnified(recording) {
            sharedIDs.insert(recording.id)
            if recording.isHidden { hiddenCaptures.insert(recording.id) }
        }
        try Task.checkCancellation()
        var entries = [LibraryAgentHistory]()
        func matches(_ text: String) -> Bool {
            guard let query = request.text else { return true }
            return text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        for entry in try context.fetch(history) {
            if entry.isHidden {
                hiddenResults.insert(entry.id)
            } else if entry.audioRecordingID.map(sharedIDs.contains) != true, matches(entry.text) {
                entries.append(LibraryAgentHistory(entry))
            }
        }
        try Task.checkCancellation()
        entries += LibraryAgentHistory.shared(entries: catalog.entries, unpaired: catalog.unpaired,
                                             hiddenResultIDs: hiddenResults, hiddenCaptureIDs: hiddenCaptures).filter { matches($0.text) }
        entries.sort { $0.createdAt == $1.createdAt ? $0.id.uuidString < $1.id.uuidString : $0.createdAt > $1.createdAt }
        try Task.checkCancellation()
        return (entries.count, Array(entries.dropFirst(request.offset ?? 0).prefix(request.limit ?? 50)))
    }
}
