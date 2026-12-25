import Foundation

nonisolated struct KeyboardRequirements {
    let grants: KeyboardGrants
    let snapshot: KeyboardDictationSnapshot
    let inbox: DictationInbox

    init(grants: KeyboardGrants?, rejectedSession: String?, snapshots: KeyboardSnapshotStore?, inbox: DictationInbox?,
         neededBytes: Int64 = DictationInbox.capacityBytes) throws(DictationRoute.LaunchReason) {
        guard let grants else { throw .noSession }
        guard grants.session.token != rejectedSession else { throw .sessionRejected }
        guard let snapshot = snapshots?.load() else { throw .noSnapshot }
        guard snapshot.owner == grants.session.account else { throw .accountChanged }
        guard let inbox, Self.hasRoom(for: neededBytes, at: inbox.root) else { throw .storage }
        self.grants = grants
        self.snapshot = snapshot
        self.inbox = inbox
    }

    private static func hasRoom(for bytes: Int64, at root: URL) -> Bool {
        let folder = FileManager.default.fileExists(atPath: root.path) ? root : root.deletingLastPathComponent()
        func capacity(_ key: URLResourceKey) -> URLResourceValues? { try? folder.resourceValues(forKeys: [key]) }
        if let free = capacity(.volumeAvailableCapacityKey)?.volumeAvailableCapacity, free >= bytes { return true }
        guard let reclaimable = capacity(.volumeAvailableCapacityForImportantUsageKey)?.volumeAvailableCapacityForImportantUsage else { return true }
        return reclaimable >= bytes
    }
}
