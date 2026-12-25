import DictationLibrary
import Foundation

nonisolated struct KeyboardDictationSnapshot: Codable, Equatable, Sendable {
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

    func publish(_ snapshot: KeyboardDictationSnapshot, voiceProfile: URL?) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if snapshot.voices == .onlyMine, let voiceProfile, FileManager.default.fileExists(atPath: voiceProfile.path) {
            let staged = directory.appending(path: "VoiceProfile.json.staged")
            try? FileManager.default.removeItem(at: staged)
            try FileManager.default.copyItem(at: voiceProfile, to: staged)
            _ = try FileManager.default.replaceItemAt(voiceProfileURL, withItemAt: staged)
        } else {
            try Self.removeIfPresent(voiceProfileURL)
        }
        try JSONEncoder().encode(snapshot).write(to: snapshotURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func remove() throws {
        try Self.removeIfPresent(snapshotURL)
        try Self.removeIfPresent(voiceProfileURL)
    }

    private static func removeIfPresent(_ url: URL) throws {
        do { try FileManager.default.removeItem(at: url) } catch CocoaError.fileNoSuchFile {}
    }
}

extension DictationInbox {
    nonisolated static var keyboard: DictationInbox? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: DictationBridge.appGroupID)
            .map { DictationInbox(root: $0.appending(path: "KeyboardCaptures", directoryHint: .isDirectory)) }
    }
}
