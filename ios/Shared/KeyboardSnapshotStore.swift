import DictationLibrary
import Foundation

nonisolated struct KeyboardDictationSnapshot: Codable, Equatable, Sendable {
    let account: String
    let owner: String
    let request: DictationRequest
    let plan: DictationPlan
    let archive: DictationEntry.Archive
    let expectedAccount: String?
    let source: String
    let voices: VoiceSelection
}

nonisolated struct KeyboardSnapshotStore: Sendable {
    let directory: URL

    static var shared: KeyboardSnapshotStore? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: DictationBridge.appGroupID)
            .map { KeyboardSnapshotStore(directory: $0.appending(path: "KeyboardDictation", directoryHint: .isDirectory)) }
    }

    var snapshotURL: URL { directory.appending(path: "snapshot.json") }
    var voiceProfileURL: URL { directory.appending(path: "VoiceProfile.json") }

    func load() -> KeyboardDictationSnapshot? {
        try? JSONDecoder().decode(KeyboardDictationSnapshot.self, from: Data(contentsOf: snapshotURL))
    }

    func publish(_ snapshot: KeyboardDictationSnapshot?, voiceProfile: URL?) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let profile = snapshot?.voices == .onlyMine ? voiceProfile.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil } : nil
        if let profile {
            let staged = directory.appending(path: "VoiceProfile.json.staged")
            try? FileManager.default.removeItem(at: staged)
            try FileManager.default.copyItem(at: profile, to: staged)
            _ = try FileManager.default.replaceItemAt(voiceProfileURL, withItemAt: staged)
        }
        if let snapshot {
            try JSONEncoder().encode(snapshot).write(to: snapshotURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } else {
            try? FileManager.default.removeItem(at: snapshotURL)
        }
        if profile == nil { try? FileManager.default.removeItem(at: voiceProfileURL) }
    }
}

extension DictationInbox {
    nonisolated static var keyboard: DictationInbox? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: DictationBridge.appGroupID)
            .map { DictationInbox(root: $0.appending(path: "KeyboardCaptures", directoryHint: .isDirectory)) }
    }
}
