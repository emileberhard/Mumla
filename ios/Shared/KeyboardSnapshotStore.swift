import DictationLibrary
import Foundation
import SpeakerRecognition

nonisolated struct KeyboardDictationSnapshot: Codable, Equatable, Sendable {
    let owner: String
    let request: DictationRequest
    let plan: DictationPlan
    let archive: DictationEntry.Archive
    let expectedAccount: String?
    let source: String
    let voices: VoiceSelection
    let ownVoice: OwnVoiceReference?

    var withoutVoice: Self {
        Self(owner: owner, request: request, plan: plan, archive: archive, expectedAccount: expectedAccount, source: source, voices: voices,
             ownVoice: nil)
    }
}

nonisolated struct KeyboardSnapshotStore: Sendable {
    let directory: URL

    static var shared: KeyboardSnapshotStore? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: DictationBridge.appGroupID)
            .map { KeyboardSnapshotStore(directory: $0.appending(path: "KeyboardDictation", directoryHint: .isDirectory)) }
    }

    var snapshotURL: URL { directory.appending(path: "snapshot.json") }

    func load() -> KeyboardDictationSnapshot? {
        try? JSONDecoder().decode(KeyboardDictationSnapshot.self, from: Data(contentsOf: snapshotURL))
    }

    func publish(_ snapshot: KeyboardDictationSnapshot) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var excluded = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try excluded.setResourceValues(values)
        try removeCopiedProfile()
        try JSONEncoder().encode(snapshot).write(to: snapshotURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func withdrawVoice() throws {
        guard let snapshot = load(), snapshot.ownVoice != nil else { return }
        try publish(snapshot.withoutVoice)
    }

    func remove() throws {
        try Self.removeIfPresent(snapshotURL)
        try removeCopiedProfile()
    }

    private func removeCopiedProfile() throws {
        for name in ["VoiceProfile.json", "VoiceProfile.json.staged"] {
            try Self.removeIfPresent(directory.appending(path: name))
        }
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
