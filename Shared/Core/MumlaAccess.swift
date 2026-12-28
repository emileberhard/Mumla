import CloudKit
import Foundation
import Observation
import SpeechKit

@MainActor
@Observable
final class MumlaAccess {
    enum State: Equatable {
        case checking
        case available(Allowance)
        case iCloudUnavailable(CKAccountStatus)
        case serviceUnavailable

        var isICloudSignedOut: Bool { self == .iCloudUnavailable(.noAccount) }
        var isTransientlyUnavailable: Bool { self == .serviceUnavailable || self == .iCloudUnavailable(.temporarilyUnavailable) || self == .iCloudUnavailable(.couldNotDetermine) }

        var blockingFailure: AccessFailure? {
            switch self {
            case .iCloudUnavailable(let status) where AccessFailure.iCloudUnavailable(status).refusesDictation: .iCloudUnavailable(status)
            case .available(let allowance) where allowance.isExhausted: .allowanceExhausted
            case .available, .checking, .iCloudUnavailable, .serviceUnavailable: nil
            }
        }

        var blocksDictation: Bool { blockingFailure != nil }
    }

    enum Plan: Equatable, Sendable {
        case free(proLimit: Duration)
        case pro
        case notOffered
    }

    struct Allowance: Equatable, Sendable {
        let limit: Duration
        let used: Duration
        let resetsAt: Date
        let plan: Plan

        var remaining: Duration { max(.zero, limit - used) }
        var isExhausted: Bool { used >= limit }
    }

    private(set) var state: State
    private(set) var accountGeneration = 0
    @ObservationIgnored private let client: AccessClient?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var recheckTask: Task<Void, Never>?
    @ObservationIgnored private let sleep: @MainActor (Duration) async throws -> Void
    @ObservationIgnored private var accountObserver: (any NSObjectProtocol)?

    init(client: AccessClient? = .live(), sleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.client = client
        self.sleep = sleep
        state = client == nil ? .serviceUnavailable : .checking
        #if DEBUG
        if let preview = Self.debugState(named: UserDefaults.standard.string(forKey: "MumlaDebugAccessState")) {
            state = preview
            return
        }
        #endif
        guard client != nil else { return }
        accountObserver = NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.accountChanged() }
        }
        refreshInBackground()
    }

    func refreshInBackground() {
        guard refreshTask == nil else { return }
        recheckTask?.cancel()
        recheckTask = nil
        refreshTask = Task {
            await refresh()
            guard !Task.isCancelled else { return }
            refreshTask = nil
            recheckWhileUnavailable(failures: 1)
        }
    }

    private func recheckWhileUnavailable(failures: Int) {
        guard client != nil, state.isTransientlyUnavailable,
              let delay = DictationRetrySchedule.delay(afterFailures: failures) else { return }
        recheckTask = Task {
            do { try await sleep(delay) } catch { return }
            await refresh()
            guard !Task.isCancelled else { return }
            recheckWhileUnavailable(failures: failures + 1)
        }
    }

    func refresh() async {
        guard let client else { return }
        if case .available = state {} else { state = .checking }
        let generation = accountGeneration
        do {
            let allowance = try await client.allowance()
            if generation == accountGeneration { state = .available(allowance) }
        } catch let failure as AccessFailure {
            if generation == accountGeneration { apply(failure) }
        } catch is CancellationError {
        } catch {
            if generation == accountGeneration { state = .serviceUnavailable }
        }
    }

    var sessionOwner: AccessClient.SessionOwner? { get async { await client?.sessionOwner } }

    func accountToken() async throws -> UUID {
        guard let client else { throw AccessFailure.serviceUnavailable }
        return try await client.accountToken()
    }

    func submitPurchase(signedTransaction: String) async throws {
        guard let client else { throw AccessFailure.serviceUnavailable }
        let generation = accountGeneration
        let allowance = try await client.submitPurchase(signedTransaction: signedTransaction)
        guard generation == accountGeneration else { throw CancellationError() }
        state = .available(allowance)
    }

    func grant(maximumAudioSeconds: Int) async throws -> AccessGrant {
        guard let client else { throw AccessFailure.serviceUnavailable }
        let generation = accountGeneration
        do {
            let (grant, allowance) = try await client.reserve(maximumAudioSeconds: maximumAudioSeconds)
            guard generation == accountGeneration else { throw CancellationError() }
            state = .available(allowance)
            return grant
        } catch let failure as AccessFailure {
            guard generation == accountGeneration else { throw CancellationError() }
            apply(failure)
            throw failure
        }
    }

    private func apply(_ failure: AccessFailure) {
        switch failure {
        case .iCloudUnavailable(let status): state = .iCloudUnavailable(status)
        case .serviceUnavailable: state = .serviceUnavailable
        case .allowanceExhausted, .allowanceBusy: refreshInBackground()
        }
    }

    private func accountChanged() async {
        accountGeneration += 1
        refreshTask?.cancel()
        refreshTask = nil
        state = .checking
        await client?.accountMayHaveChanged()
        refreshInBackground()
    }

    #if DEBUG
    func preview(_ name: String) {
        state = Self.debugState(named: name) ?? .checking
    }

    private static func debugState(named name: String?) -> State? {
        let resetsAt = Calendar.current.dateInterval(of: .month, for: .now)?.end ?? .now
        func allowance(used minutes: Int) -> State {
            .available(Allowance(limit: .seconds(3600), used: .seconds(minutes * 60), resetsAt: resetsAt, plan: .free(proLimit: .seconds(108_000))))
        }
        func pro(used minutes: Int) -> State {
            .available(Allowance(limit: .seconds(108_000), used: .seconds(minutes * 60), resetsAt: resetsAt, plan: .pro))
        }
        switch name {
        case "available": return allowance(used: 18)
        case "low": return allowance(used: 56)
        case "spent": return allowance(used: 60)
        case "pro": return pro(used: 240)
        case "proLow": return pro(used: 1_760)
        case "noAccount": return .iCloudUnavailable(.noAccount)
        case "restricted": return .iCloudUnavailable(.restricted)
        case "temporarilyUnavailable": return .iCloudUnavailable(.temporarilyUnavailable)
        case "offline": return .serviceUnavailable
        default: return nil
        }
    }
    #endif
}

extension MumlaAccess: nonisolated DictationGrants {}
