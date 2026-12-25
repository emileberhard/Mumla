import CloudKit
import DictationLibrary
import Foundation

nonisolated enum KeyboardAccount: Equatable, Sendable {
    case unconfirmed
    case confirmed(owner: String)
    case signedOut

    init(access: MumlaAccess.State, owner: String?) {
        if case .iCloudUnavailable(let status) = access, AccessFailure.iCloudUnavailable(status).refusesDictation {
            self = .signedOut
        } else {
            self = owner.map(Self.confirmed) ?? .unconfirmed
        }
    }
}

extension KeyboardAccessState {
    init?(_ state: MumlaAccess.State) {
        switch state {
        case .checking: return nil
        case .available(let allowance): self = allowance.isExhausted ? .allowanceSpent(resetsAt: allowance.resetsAt) : .available
        case .iCloudUnavailable(.noAccount): self = .iCloudSignedOut
        case .iCloudUnavailable(let status): self = AccessFailure.iCloudUnavailable(status).refusesDictation ? .iCloudUnavailable : .serviceUnavailable
        case .serviceUnavailable: self = .serviceUnavailable
        }
    }
}

@MainActor
final class KeyboardSnapshotPublisher {
    private let store: KeyboardSnapshotStore
    private let snapshot: @MainActor (_ owner: String) async throws -> KeyboardDictationSnapshot
    private let voiceProfile: @MainActor () -> URL?
    private var account = KeyboardAccount.unconfirmed
    private var profile: DictationProfile?
    private var publication: Task<Void, Never>?

    init(store: KeyboardSnapshotStore, snapshot: @escaping @MainActor (_ owner: String) async throws -> KeyboardDictationSnapshot,
         voiceProfile: @escaping @MainActor () -> URL?) {
        self.store = store
        self.snapshot = snapshot
        self.voiceProfile = voiceProfile
    }

    func follow(_ account: KeyboardAccount, profile: DictationProfile?) {
        let previous = self.account
        guard account != previous || profile != self.profile else { return }
        self.account = account
        self.profile = profile
        switch (previous, account) {
        case (_, .confirmed): publish()
        case (_, .signedOut), (.confirmed, .unconfirmed): remove()
        case (_, .unconfirmed): break
        }
    }

    @discardableResult func publish() -> Task<Void, Never>? {
        guard case .confirmed(let owner) = account else { return nil }
        publication?.cancel()
        let task = Task {
            do {
                let snapshot = try await snapshot(owner)
                try Task.checkCancellation()
                try store.publish(snapshot, voiceProfile: voiceProfile())
                DarwinNotifications.post(DictationBridge.Event.stateChanged)
            } catch where error is CancellationError || Task.isCancelled {
            } catch {
                CrashReporting.capture(message: "Keyboard dictation snapshot not published", context: "keyboard_capture", error: error)
            }
        }
        publication = task
        return task
    }

    private func remove() {
        publication?.cancel()
        do { try store.remove() } catch {
            CrashReporting.capture(message: "Keyboard dictation snapshot not removed", context: "keyboard_capture", error: error)
        }
        DarwinNotifications.post(DictationBridge.Event.stateChanged)
    }
}
