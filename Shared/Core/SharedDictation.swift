import DictationLibrary
import Foundation

nonisolated struct SharedResult: Equatable, Sendable {
    enum Role: Equatable, Sendable {
        case selected, unfiltered, retranscription, unmarked
    }

    let id: UUID
    let captureID: UUID
    let createdAt: Date
    let text: String
    let model: String
    let parentResultID: UUID?
    let role: Role
    let failed: Bool

    var isDisplayable: Bool { !failed && role != .unfiltered && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

nonisolated struct SharedAudio: Equatable, Sendable {
    let byteCount: Int64
    let sha256: String
    let confirmed: Bool
}

nonisolated struct SharedCapture: Equatable, Sendable {
    let id: UUID
    let source: String
    let startedAt: Date
    let model: String
    let audio: SharedAudio?
}

nonisolated struct SharedCaptureUpdate: Equatable, Sendable {
    let capture: SharedCapture?
    let captureID: UUID
    let results: [SharedResult]
    let complete: Bool
}

nonisolated enum SharedDictation {
    static let voicePairSources: Set<String> = ["RemoteCoder", "remotecoder"]

    static func result(_ result: DictationResultVersion) -> SharedResult {
        let role: SharedResult.Role = switch result.delivery {
        case .selected: .selected
        case .unfiltered: .unfiltered
        case .retranscription: .retranscription
        case nil: .unmarked
        }
        return SharedResult(id: result.id, captureID: result.captureID, createdAt: result.createdAt, text: result.text,
                            model: result.model, parentResultID: result.parentResultID, role: role, failed: result.kind == .failure)
    }

    static func update(_ entry: DictationArchiveEntry) -> SharedCaptureUpdate {
        let capture = entry.capture
        var audio: SharedAudio?
        if let sha = capture.originalSHA256, let bytes = capture.originalByteCount {
            audio = SharedAudio(byteCount: bytes, sha256: sha, confirmed: entry.published)
        }
        let results = entry.results.map(result)
        let model = entry.results.first { $0.kind == .providerOutput }?.model ?? capture.plan.effectiveModel
        return SharedCaptureUpdate(
            capture: SharedCapture(id: capture.id, source: capture.source, startedAt: capture.startedAt, model: model, audio: audio),
            captureID: capture.id, results: results, complete: true
        )
    }

    static func updates(entries: [DictationArchiveEntry], unpaired: [DictationResultVersion]) -> [SharedCaptureUpdate] {
        let paired = Set(entries.map(\.id))
        let loose = Dictionary(grouping: unpaired.filter { !paired.contains($0.captureID) }, by: \.captureID)
        return entries.map(update) + loose.map { captureID, results in
            SharedCaptureUpdate(capture: nil, captureID: captureID, results: results.map(result), complete: false)
        }
    }

    static func update(_ recent: RecentDictation) -> SharedCaptureUpdate {
        let result = recent.result.map {
            SharedResult(id: $0.id, captureID: recent.captureID, createdAt: $0.createdAt, text: $0.text, model: $0.model,
                         parentResultID: $0.parentResultID, role: .selected, failed: false)
        }
        let audio = recent.audio.map { SharedAudio(byteCount: $0.byteCount, sha256: $0.sha256, confirmed: false) }
        return SharedCaptureUpdate(
            capture: SharedCapture(id: recent.captureID, source: recent.source, startedAt: recent.startedAt,
                                   model: result?.model ?? "", audio: audio),
            captureID: recent.captureID, results: result.map { [$0] } ?? [], complete: false
        )
    }

    struct Selection: Equatable, Sendable {
        let rows: [SharedResult]
        let unfilteredText: [UUID: String]
        let withheld: Set<UUID>
    }

    static func select(_ results: [SharedResult], source: String?) -> Selection {
        let byID = Dictionary(results.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var parents = Set<UUID>()
        var unfiltered: [UUID: String] = [:]
        var withheld = Set<UUID>()
        for result in results where !result.failed {
            guard let parentID = result.parentResultID, let parent = byID[parentID], parent.captureID == result.captureID else { continue }
            let marked = parent.role == .unfiltered && (result.role == .selected || result.role == .unmarked)
            let legacyPair = parent.role == .unmarked && result.role == .unmarked && !parent.failed
                && source.map(voicePairSources.contains) == true
            guard marked || legacyPair else { continue }
            parents.insert(parent.id)
            if !parent.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { unfiltered[result.id] = parent.text }
        }
        for result in results where result.role == .unmarked && source == nil { withheld.insert(result.id) }
        let rows = results.filter { $0.isDisplayable && !parents.contains($0.id) && !withheld.contains($0.id) }
        let rowIDs = Set(rows.map(\.id))
        return Selection(rows: rows, unfilteredText: unfiltered.filter { rowIDs.contains($0.key) }, withheld: withheld)
    }
}
