import Foundation
import Observation

/// Keyboard-side view of dictation: mirrors the keyboard's own capture and the
/// app's published state, routes each tap, and delivers results.
@MainActor
@Observable
final class KeyboardBridgeClient {
    enum OwnershipReason: String {
        case appeared
        case startRequested = "start_requested"
        case stopRequested = "stop_requested"
    }

    struct LocalCapture: Equatable {
        var phase: DictationPhase
        var recordingStartDate: Date?
        var recordingDeadline: Date?
        var level: Double
        var isOpening = false
        var attemptID: UUID?
    }

    private(set) var phase: DictationPhase = .idle
    private(set) var appPhase: DictationPhase = .idle
    private(set) var recordingStartDate: Date?
    private(set) var recordingDeadline: Date?
    private(set) var appIsAlive = false
    private(set) var appInForeground = false
    private(set) var sessionActive = false
    private(set) var audioLevel: Double = 0
    private(set) var errorMessage = ""
    private(set) var access: KeyboardAccessState = .checking
    private(set) var recentTranscripts: [String] = []
    private(set) var heldResult: DeliveryResult?
    var hasFullAccess = false
    var needsInputModeSwitchKey = true
    var preflight: DictationRoute.LaunchReason?
    private var microphoneUnavailable = false
    var local = LocalCapture(phase: .idle, recordingStartDate: nil, recordingDeadline: nil, level: 0) {
        didSet {
            var levelOnly = local
            levelOnly.level = oldValue.level
            if levelOnly == oldValue, isLocal {
                audioLevel = local.level
            } else if local != oldValue {
                refresh()
            }
        }
    }

    /// Inserts each fresh result at most once while this keyboard owns
    /// delivery; returning false leaves the result for the next keyboard.
    var onTranscript: ((String) -> Bool)?
    var documentIdentifier: (() -> UUID?)?
    var startLocal: ((LaunchAttempt) -> Void)?
    var stopLocal: (() -> Void)?
    var cancelLocal: (() -> Void)?

    let clientID = String(UUID().uuidString.prefix(8))

    private static var activeClientCount = 0

    private let sharedDefaults: UserDefaults?
    private var isActive = false
    private var stateObserver: DarwinNotificationObserver?
    private var levelTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var reportedDeliveryDecision: String?
    private var reportedLaunchReason: DictationRoute.LaunchReason?

    init(sharedDefaults: UserDefaults? = DictationBridge.sharedDefaults) {
        self.sharedDefaults = sharedDefaults
    }

    var route: DictationRoute {
        .resolve(blocker: preflight ?? (microphoneUnavailable ? .microphone : nil), appIsLive: appIsAlive && sessionActive, appInForeground: appInForeground)
    }

    var canDictateNow: Bool {
        guard hasFullAccess, !accessBlocksDictation else { return false }
        if case .launch = route { return local.phase != .idle }
        return true
    }

    var accessBlocksDictation: Bool {
        access.blocksDictation()
    }

    private var isLocal: Bool { local.phase != .idle }

#if DEBUG
    func applyPreviewSnapshot(_ snapshot: KeyboardPreviewSnapshot) {
        phase = snapshot.phase
        appPhase = snapshot.phase
        recordingStartDate = snapshot.phase == .recording ? Date() : nil
        appIsAlive = snapshot.appIsAlive
        sessionActive = snapshot.sessionActive
        audioLevel = snapshot.audioLevel
        errorMessage = snapshot.errorMessage
        access = snapshot.access
        hasFullAccess = snapshot.hasFullAccess
        needsInputModeSwitchKey = snapshot.needsInputModeSwitchKey
        preflight = snapshot.sessionActive ? nil : .noSession
    }
#endif

    func activate() {
        microphoneUnavailable = false
        if !isActive {
            isActive = true
            Self.activeClientCount += 1
            reportLifecycle("Keyboard bridge activated")
        }
        if stateObserver == nil {
            stateObserver = DarwinNotificationObserver(name: DictationBridge.Event.stateChanged) { [weak self] in
                self?.refresh()
            }
        }
        refresh()
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(DictationBridge.livenessInterval))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                self?.refresh()
            }
        }
    }

    func deactivate() {
        if isActive {
            isActive = false
            Self.activeClientCount -= 1
            reportLifecycle("Keyboard bridge deactivated")
        }
        stateObserver = nil
        refreshTask?.cancel()
        refreshTask = nil
        levelTask?.cancel()
        levelTask = nil
        reportedLaunchReason = nil
        appPhase = .idle
        publishPhase(.idle)
    }

    func claimTranscripts(_ reason: OwnershipReason) {
        guard isActive, hasFullAccess, let defaults = sharedDefaults else { return }

        let previousOwner = defaults.string(forKey: DictationBridge.DefaultsKey.deliveryOwner)
        defaults.set(clientID, forKey: DictationBridge.DefaultsKey.deliveryOwner)
        defaults.synchronize()
        if previousOwner != clientID {
            CrashReporting.breadcrumb(
                "Keyboard took transcript ownership",
                category: "keyboard_delivery",
                metadata: deliveryMetadata([
                    "previous_owner": previousOwner ?? "none",
                    "reason": reason.rawValue,
                ])
            )
        }
        refresh()
    }

    func requestStart() {
        start(LaunchAttempt(id: UUID(), documentIdentifier: documentIdentifier?(), createdAt: .now))
    }

    func start(_ attempt: LaunchAttempt) {
        claimTranscripts(.startRequested)
        switch route {
        case .keyboard:
            startLocal?(attempt)
        case .app:
            guard let defaults = sharedDefaults else { return }
            DictationBridge.writeCommand(.start, attempt: attempt.id, documentIdentifier: attempt.documentIdentifier, defaults: defaults, now: Date())
            DarwinNotifications.post(DictationBridge.Event.startRequested)
        case .launch:
            break
        }
    }

    func requestStop() {
        claimTranscripts(.stopRequested)
        if isLocal {
            stopLocal?()
            return
        }
        guard let defaults = sharedDefaults else { return }
        DictationBridge.writeCommand(.stop, attempt: UUID(), documentIdentifier: nil, defaults: defaults, now: Date())
        DarwinNotifications.post(DictationBridge.Event.stopRequested)
    }

    func requestCancel() {
        if isLocal {
            if let attempt = local.attemptID, let defaults = sharedDefaults {
                DictationBridge.withdrawResult(for: attempt, defaults: defaults)
                if heldResult?.attempt == attempt { heldResult = nil }
            }
            cancelLocal?()
            return
        }
        guard let defaults = sharedDefaults else { return }
        DictationBridge.writeCommand(.cancel, attempt: UUID(), documentIdentifier: nil, defaults: defaults, now: Date())
        DarwinNotifications.post(DictationBridge.Event.cancelRequested)
    }

    func prepareLaunch() -> URL? {
        guard hasFullAccess, let attempts = LaunchAttempts.shared else { return nil }
        let attempt = LaunchAttempt(id: UUID(), documentIdentifier: documentIdentifier?(), createdAt: .now, launchReason: launchReason)
        do {
            try attempts.request(attempt)
            DictationBridge.markAutomaticStartHapticPending(attempt: attempt.id)
            return DictationBridge.startURL(attempt: attempt.id)
        } catch {
            CrashReporting.capture(message: "Keyboard launch attempt could not be saved", context: "keyboard", error: error)
            return nil
        }
    }

    func insertHeldResult() {
        guard isActive, hasFullAccess, let heldResult, let defaults = sharedDefaults else { return }
        insertTranscript(from: defaults) { $0.attempt == heldResult.attempt }
    }

    func resumeRoute(for attempt: LaunchAttempt) -> DictationRoute {
        if attempt.launchReason == .microphone { microphoneUnavailable = true }
        refresh()
        return route
    }

    func microphoneFailed(attempt: LaunchAttempt) {
        microphoneUnavailable = true
        if route == .app { start(attempt) }
    }

    func refresh() {
        // Queued notifications and automatic-start tasks can outlive the visible controller.
        guard isActive else { return }
        guard hasFullAccess, let defaults = sharedDefaults else {
            appIsAlive = false
            appInForeground = false
            sessionActive = false
            appPhase = .idle
            recordingStartDate = nil
            recordingDeadline = nil
            recentTranscripts = []
            heldResult = nil
            publishPhase(.idle)
            return
        }

        appIsAlive = DictationBridge.appIsLive(defaults: defaults)
        appInForeground = DictationBridge.appIsForeground(defaults: defaults)
        sessionActive = defaults.bool(forKey: DictationBridge.DefaultsKey.sessionActive) && appIsAlive
        appPhase = appIsAlive
            ? DictationPhase(rawValue: defaults.string(forKey: DictationBridge.DefaultsKey.phase) ?? "") ?? .idle
            : .idle
        errorMessage = defaults.string(forKey: DictationBridge.DefaultsKey.errorMessage) ?? ""
        access = KeyboardAccessState(defaults: defaults)
        recentTranscripts = Array(
            (defaults.stringArray(forKey: DictationBridge.DefaultsKey.recentTranscripts) ?? [])
                .prefix(DictationBridge.recentTranscriptLimit)
        )

        if isLocal {
            recordingStartDate = local.recordingStartDate
            recordingDeadline = local.recordingDeadline
            audioLevel = local.level
            publishPhase(local.phase)
        } else {
            let recordingStart = defaults.double(forKey: DictationBridge.DefaultsKey.recordingStartTimestamp)
            recordingStartDate = appPhase == .recording && recordingStart > 0
                ? Date(timeIntervalSince1970: recordingStart)
                : nil
            let deadline = defaults.double(forKey: DictationBridge.DefaultsKey.recordingDeadlineTimestamp)
            recordingDeadline = recordingStartDate != nil && deadline > 0
                ? Date(timeIntervalSince1970: deadline)
                : nil
            let pendingHaptic = DictationBridge.automaticStartHapticAttempt(defaults: defaults)
            let displayed: DictationPhase = appPhase == .recording && pendingHaptic != nil
                && defaults.string(forKey: DictationBridge.DefaultsKey.phaseAttempt) == pendingHaptic?.uuidString ? .idle : appPhase
            publishPhase(displayed)
            updateLevelPolling()
        }
        reportLaunchReason()
        deliverResultIfNeeded(from: defaults)
    }

    private var launchReason: DictationRoute.LaunchReason? {
        guard case .launch(let reason) = route else { return nil }
        return reason
    }

    private func reportLaunchReason() {
        let reason = isLocal || accessBlocksDictation ? nil : launchReason
        guard reason != reportedLaunchReason else { return }
        reportedLaunchReason = reason
        guard let reason else { return }
        CrashReporting.breadcrumb("Keyboard offers Start Session", category: "keyboard", metadata: ["reason": reason.rawValue])
    }

    private func deliverResultIfNeeded(from defaults: UserDefaults) {
        insertTranscript(from: defaults) { $0.documentIdentifier == documentIdentifier?() }
    }

    private func insertTranscript(from defaults: UserDefaults, matches: (DeliveryResult) -> Bool) {
        guard let result = DictationBridge.undeliveredResult(defaults: defaults) else {
            heldResult = nil
            return
        }
        let owner = defaults.string(forKey: DictationBridge.DefaultsKey.deliveryOwner)
        guard owner == clientID else {
            heldResult = nil
            reportDeliveryDecisionOnce("left_for_owner", attempt: result.attempt) {
                CrashReporting.breadcrumb(
                    "Transcript left for owning keyboard",
                    category: "keyboard_delivery",
                    metadata: deliveryMetadata(["owner": owner ?? "none", "attempt": result.attempt.uuidString])
                )
            }
            return
        }
        guard let onTranscript, matches(result) else {
            heldResult = result
            return
        }

        DictationBridge.writeReceipt(attempt: result.attempt, defaults: defaults)
        guard onTranscript(result.text) else {
            defaults.removeObject(forKey: DictationBridge.DefaultsKey.deliveryReceipt)
            heldResult = result
            reportDeliveryDecisionOnce("insertion_refused", attempt: result.attempt) {
                CrashReporting.capture(
                    message: "Owning keyboard could not insert transcript",
                    context: "keyboard_delivery",
                    metadata: deliveryMetadata(["attempt": result.attempt.uuidString])
                )
            }
            return
        }
        heldResult = nil
        CrashReporting.breadcrumb(
            "Transcript inserted",
            category: "keyboard_delivery",
            metadata: deliveryMetadata([
                "age_ms": String(Int(Date().timeIntervalSince(result.createdAt) * 1_000)),
                "character_count": String(result.text.count),
                "attempt": result.attempt.uuidString,
            ])
        )
    }

    private func reportDeliveryDecisionOnce(_ decision: String, attempt: UUID, report: () -> Void) {
        let key = "\(attempt.uuidString)|\(decision)"
        guard reportedDeliveryDecision != key else { return }
        reportedDeliveryDecision = key
        report()
    }

    private func reportLifecycle(_ message: StaticString) {
        CrashReporting.breadcrumb(message, category: "keyboard_delivery", metadata: deliveryMetadata())
    }

    private func deliveryMetadata(_ extra: [String: String] = [:]) -> [String: String] {
        [
            "active_bridges": String(Self.activeClientCount),
            "client": clientID,
        ].merging(extra) { _, new in new }
    }

    private func updateLevelPolling() {
        if phase == .recording {
            guard levelTask == nil else { return }
            levelTask = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    self.audioLevel = self.sharedDefaults?
                        .double(forKey: DictationBridge.DefaultsKey.audioLevel) ?? 0
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
        } else {
            levelTask?.cancel()
            levelTask = nil
            audioLevel = 0
        }
    }

    private func publishPhase(_ newPhase: DictationPhase) {
        guard phase != newPhase else { return }
        phase = newPhase
    }
}

#if DEBUG
nonisolated struct KeyboardPreviewSnapshot: Equatable, Sendable {
    var phase: DictationPhase = .idle
    var appIsAlive = true
    var sessionActive = true
    var audioLevel: Double = 0
    var errorMessage = ""
    var access: KeyboardAccessState = .available
    var hasFullAccess = true
    var needsInputModeSwitchKey = false
}
#endif
