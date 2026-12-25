import Foundation

/// Cross-process contract between the main app and the keyboard extension.
/// State flows through App Group UserDefaults; wake-ups flow through Darwin notifications.
nonisolated enum DictationBridge {
    // NB: lowercase — must match the portal-registered App Group ID exactly
    // (provisioning profiles only carry the lowercase form).
    static let appGroupID = "group.emileberhard.wisprclone"

    /// Darwin notification names (global namespace, so they carry the bundle prefix).
    enum Event {
        static let startRequested = "emileberhard.WisprClone.dictation.startRequested"
        static let stopRequested = "emileberhard.WisprClone.dictation.stopRequested"
        static let cancelRequested = "emileberhard.WisprClone.dictation.cancelRequested"
        static let stateChanged = "emileberhard.WisprClone.dictation.stateChanged"
        static let captureReady = "emileberhard.WisprClone.dictation.captureReady"
    }

    enum Command: String {
        case start
        case stop
        case cancel

        fileprivate var recordKey: String { "dictation.command.\(rawValue)" }
        fileprivate var consumedKey: String { "dictation.command.\(rawValue).consumed" }
    }

    static func consumeCommand(_ command: Command, defaults: UserDefaults, now: Date) -> LaunchAttempt? {
        guard let record = defaults.dictionary(forKey: command.recordKey),
              let id = record["id"] as? String,
              let attempt = UUID(uuidString: id),
              let timestamp = record["timestamp"] as? TimeInterval,
              defaults.string(forKey: command.consumedKey) != id else { return nil }
        let age = now.timeIntervalSince1970 - timestamp
        guard age >= 0, age < 5 else { return nil }
        defaults.set(id, forKey: command.consumedKey)
        defaults.synchronize()
        return LaunchAttempt(id: attempt, documentIdentifier: (record["document"] as? String).flatMap(UUID.init(uuidString:)),
                             createdAt: Date(timeIntervalSince1970: timestamp))
    }

    static func writeCommand(_ command: Command, attempt: UUID, documentIdentifier: UUID?, defaults: UserDefaults, now: Date) {
        var record: [String: Any] = ["id": attempt.uuidString, "timestamp": now.timeIntervalSince1970]
        record["document"] = documentIdentifier?.uuidString
        defaults.set(record, forKey: command.recordKey)
        defaults.synchronize()
    }

    enum DefaultsKey {
        static let phase = "dictation.phase"
        static let recordingStartTimestamp = "dictation.recordingStartTimestamp"
        static let recordingDeadlineTimestamp = "dictation.recordingDeadlineTimestamp"
        static let audioLevel = "dictation.audioLevel"
        static let liveness = "app.liveness"
        static let phaseAttempt = "dictation.attempt"
        static let sessionActive = "session.active"
        static let sessionEndTimestamp = "session.endTimestamp"
        static let deliveryResult = "delivery.result"
        static let deliveryReceipt = "delivery.receipt"
        static let withdrawnDelivery = "delivery.withdrawn"
        static let deliveryOwner = "delivery.owner"
        static let recentTranscripts = "dictation.recentTranscripts"
        static let errorMessage = "dictation.errorMessage"
        static let accessState = "access.state"
        static let accessResetTimestamp = "access.resetTimestamp"
        static let automaticStartHapticAttempt = "keyboard.automaticStartHaptic.attempt"
        static let keyboardLastActiveTimestamp = "keyboard.lastActive.timestamp"
        /// Host that owns `keyboardHostProcessIdentifier`. Kept in the App Group
        /// rather than on the keyboard controller because iOS replaces that
        /// controller while the extension process lives on.
        static let keyboardHostBundleIdentifier = "keyboard.host.bundleIdentifier"
        static let keyboardHostProcessIdentifier = "keyboard.host.processIdentifier"
        #if DEBUG
        /// Debug-only host-detection probe records, newest first.
        static let hostProbeLog = "keyboard.hostProbe.log"
        #endif
    }

    /// Deep link the keyboard opens when it cannot record itself: the app
    /// claims the named attempt, records it and returns to the host app.
    static let startSessionURL = URL(string: "mumla://dictation/start")!

    static func startURL(attempt: UUID) -> URL {
        startSessionURL.appending(queryItems: [URLQueryItem(name: "attempt", value: attempt.uuidString)])
    }

    static func attempt(from url: URL) -> UUID? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
            .first { $0.name == "attempt" }?.value.flatMap(UUID.init(uuidString:))
    }

    /// Deep link the keyboard opens to show transcription history in the app.
    static let historyURL = URL(string: "mumla://history")!

    /// The app renews its liveness lease every second while its dictation
    /// session runs. The lease is measured in system uptime within one boot
    /// session, so wall-clock changes cannot make a dead app look alive.
    static let livenessInterval: TimeInterval = 1
    static let livenessStaleAfter: TimeInterval = 3

    /// Both automatic insertion and Insert last dictation expire at this age.
    static let resultFreshnessWindow: TimeInterval = 30

    static let keyboardInsertionReportDelay: TimeInterval = 5

    /// Small enough for the native keyboard menu while retaining useful context.
    static let recentTranscriptLimit = 5

    private static let isIsolatedHost = Bundle.main.object(forInfoDictionaryKey: "MumlaCloudKitEnvironment") as? String == "Development"

    static var sharedDefaults: UserDefaults? {
        guard !isIsolatedHost else { return nil }
        return UserDefaults(suiteName: appGroupID)
    }

    static func setRecentTranscripts(_ transcripts: [String]) {
        guard let defaults = sharedDefaults else { return }
        defaults.set(Array(transcripts.prefix(recentTranscriptLimit)), forKey: DefaultsKey.recentTranscripts)
        defaults.synchronize()
    }

    static func publishLiveness(foreground: Bool, defaults: UserDefaults? = sharedDefaults,
                                uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let defaults, let boot = BootSession.current else { return }
        defaults.set([boot, String(uptime), foreground ? "foreground" : "background"], forKey: DefaultsKey.liveness)
    }

    static func clearLiveness() {
        guard let defaults = sharedDefaults else { return }
        defaults.removeObject(forKey: DefaultsKey.liveness)
        defaults.synchronize()
        DarwinNotifications.post(Event.stateChanged)
    }

    static func appIsLive(defaults: UserDefaults, uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        liveLease(defaults: defaults, uptime: uptime) != nil
    }

    static func appIsForeground(defaults: UserDefaults, uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        liveLease(defaults: defaults, uptime: uptime)?[2] == "foreground"
    }

    private static func liveLease(defaults: UserDefaults, uptime: TimeInterval) -> [String]? {
        guard let lease = defaults.stringArray(forKey: DefaultsKey.liveness), lease.count == 3, let boot = BootSession.current,
              lease[0] == boot, let beat = TimeInterval(lease[1]), uptime - beat >= 0, uptime - beat < livenessStaleAfter else { return nil }
        return lease
    }

    static func publishResult(_ result: DeliveryResult, defaults: UserDefaults? = sharedDefaults) {
        guard let defaults, let data = try? JSONEncoder().encode(result) else { return }
        defaults.set(data, forKey: DefaultsKey.deliveryResult)
        defaults.synchronize()
        DarwinNotifications.post(Event.stateChanged)
    }

    static func undeliveredResult(defaults: UserDefaults, now: Date = Date()) -> DeliveryResult? {
        guard let data = defaults.data(forKey: DefaultsKey.deliveryResult),
              let result = try? JSONDecoder().decode(DeliveryResult.self, from: data),
              result.isFresh(now: now),
              defaults.string(forKey: DefaultsKey.withdrawnDelivery) != result.attempt.uuidString,
              defaults.string(forKey: DefaultsKey.deliveryReceipt) != result.attempt.uuidString else { return nil }
        return result
    }

    static func withdrawResult(for attempt: UUID, defaults: UserDefaults) {
        guard undeliveredResult(defaults: defaults)?.attempt == attempt else { return }
        defaults.set(attempt.uuidString, forKey: DefaultsKey.withdrawnDelivery)
        defaults.synchronize()
    }

    static func hasReceipt(for attempt: UUID, defaults: UserDefaults) -> Bool {
        defaults.string(forKey: DefaultsKey.deliveryReceipt) == attempt.uuidString
    }

    static func writeReceipt(attempt: UUID, defaults: UserDefaults) {
        defaults.set(attempt.uuidString, forKey: DefaultsKey.deliveryReceipt)
        defaults.synchronize()
    }

    static func isStartSessionURL(_ url: URL) -> Bool {
        url.scheme == startSessionURL.scheme
            && url.host == startSessionURL.host
            && url.path == startSessionURL.path
    }

    static func isHistoryURL(_ url: URL) -> Bool {
        url.scheme == historyURL.scheme
            && url.host == historyURL.host
            && url.path == historyURL.path
    }

    /// Stamped by the keyboard on every appearance. iOS has no public
    /// "is my keyboard enabled" API, and only a Full Access keyboard can
    /// write to the App Group — so a stamp means enabled with Full Access.
    static func recordKeyboardActive(now: Date = Date()) {
        guard let defaults = sharedDefaults else { return }
        defaults.set(now.timeIntervalSince1970, forKey: DefaultsKey.keyboardLastActiveTimestamp)
        defaults.synchronize()
    }

    static var keyboardLastActive: Date? {
        guard let defaults = sharedDefaults else { return nil }
        let timestamp = defaults.double(forKey: DefaultsKey.keyboardLastActiveTimestamp)
        return timestamp > 0 ? Date(timeIntervalSince1970: timestamp) : nil
    }

    static var keyboardHasBeenActive: Bool {
        keyboardLastActive != nil
    }

    /// Records which app owns the keyboard right now. Host identity resolves
    /// only intermittently — the arbiter names SpringBoard, or nothing, while
    /// the App Switcher or Home Screen has been on screen — so a good reading
    /// is kept against the host process ID and reused until that process
    /// changes. A failed reading under a *different* process ID clears the
    /// record instead of leaving the previous host's name in place, so the app
    /// never returns to an app the keyboard has already left.
    static func rememberKeyboardHost(bundleIdentifier: String?, processIdentifier: Int32) {
        guard let defaults = sharedDefaults else { return }

        let updatedRecord = KeyboardHostRecordPolicy.updatedRecord(
            current: keyboardHostRecord(in: defaults),
            detectedBundleIdentifier: bundleIdentifier,
            processIdentifier: processIdentifier
        )
        if let updatedRecord {
            defaults.set(
                updatedRecord.bundleIdentifier,
                forKey: DefaultsKey.keyboardHostBundleIdentifier
            )
            defaults.set(
                Int(updatedRecord.processIdentifier),
                forKey: DefaultsKey.keyboardHostProcessIdentifier
            )
        } else {
            defaults.removeObject(forKey: DefaultsKey.keyboardHostBundleIdentifier)
            defaults.removeObject(forKey: DefaultsKey.keyboardHostProcessIdentifier)
        }
        defaults.synchronize()
    }

    /// App-side read for the launch handoff. The app cannot see the keyboard's
    /// host process, so it trusts the keyboard's own answer: the record is
    /// either the host that was on screen at launch, or absent.
    static var rememberedKeyboardHost: String? {
        guard let defaults = sharedDefaults else { return nil }
        return keyboardHostRecord(in: defaults)?.bundleIdentifier
    }

    private static func keyboardHostRecord(in defaults: UserDefaults) -> KeyboardHostRecord? {
        guard let bundleIdentifier = defaults.string(
            forKey: DefaultsKey.keyboardHostBundleIdentifier
        ), !bundleIdentifier.isEmpty,
        let processIdentifier = Int32(
            exactly: defaults.integer(forKey: DefaultsKey.keyboardHostProcessIdentifier)
        ), processIdentifier > 0
        else {
            return nil
        }

        return KeyboardHostRecord(
            bundleIdentifier: bundleIdentifier,
            processIdentifier: processIdentifier
        )
    }

    /// Read before the handoff is acted on, so a skipped switchback says why.
    static func keyboardHostDiagnostics(now: Date = Date()) -> [String: String] {
        guard let defaults = sharedDefaults else { return ["defaults": "unavailable"] }

        let lastActive = defaults.double(forKey: DefaultsKey.keyboardLastActiveTimestamp)
        return [
            "remembered_host": defaults.string(forKey: DefaultsKey.keyboardHostBundleIdentifier) ?? "unset",
            "remembered_host_pid": String(defaults.integer(forKey: DefaultsKey.keyboardHostProcessIdentifier)),
            "keyboard_last_active_age": lastActive > 0
                ? String(format: "%.3f", now.timeIntervalSince1970 - lastActive)
                : "unset",
        ]
    }

    static func markAutomaticStartHapticPending(attempt: UUID) {
        guard let defaults = sharedDefaults else { return }
        defaults.set(attempt.uuidString, forKey: DefaultsKey.automaticStartHapticAttempt)
        defaults.synchronize()
    }

    static func automaticStartHapticAttempt(defaults: UserDefaults? = sharedDefaults) -> UUID? {
        defaults?.string(forKey: DefaultsKey.automaticStartHapticAttempt).flatMap(UUID.init(uuidString:))
    }

    static func clearAutomaticStartHapticPending() {
        guard let defaults = sharedDefaults else { return }
        defaults.removeObject(forKey: DefaultsKey.automaticStartHapticAttempt)
        defaults.synchronize()
    }
}

nonisolated struct DeliveryResult: Codable, Equatable, Sendable {
    let attempt: UUID
    let text: String
    let documentIdentifier: UUID?
    let createdAt: Date

    func isFresh(now: Date) -> Bool {
        let age = now.timeIntervalSince(createdAt)
        return age >= 0 && age < DictationBridge.resultFreshnessWindow
    }
}

nonisolated enum KeyboardAccessState: Equatable, Sendable {
    case checking
    case available
    case allowanceSpent(resetsAt: Date)
    case iCloudSignedOut
    case iCloudUnavailable
    case serviceUnavailable

    static func spentThisMonth(now: Date = Date()) -> Self {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return .allowanceSpent(resetsAt: calendar.dateInterval(of: .month, for: now)!.end)
    }

    func write(to defaults: UserDefaults) {
        let (name, resetsAt): (String, Date?) = switch self {
        case .checking: ("checking", nil)
        case .available: ("available", nil)
        case .allowanceSpent(let date): ("allowanceSpent", date)
        case .iCloudSignedOut: ("iCloudSignedOut", nil)
        case .iCloudUnavailable: ("iCloudUnavailable", nil)
        case .serviceUnavailable: ("serviceUnavailable", nil)
        }
        defaults.set(name, forKey: DictationBridge.DefaultsKey.accessState)
        defaults.set(resetsAt?.timeIntervalSince1970 ?? 0, forKey: DictationBridge.DefaultsKey.accessResetTimestamp)
    }

    init(defaults: UserDefaults) {
        let resetsAt = Date(timeIntervalSince1970: defaults.double(forKey: DictationBridge.DefaultsKey.accessResetTimestamp))
        self = switch defaults.string(forKey: DictationBridge.DefaultsKey.accessState) {
        case "available": .available
        case "allowanceSpent": .allowanceSpent(resetsAt: resetsAt)
        case "iCloudSignedOut": .iCloudSignedOut
        case "iCloudUnavailable": .iCloudUnavailable
        case "serviceUnavailable": .serviceUnavailable
        default: .checking
        }
    }

    func blocksDictation(now: Date = Date()) -> Bool {
        switch self {
        case .allowanceSpent(let resetsAt): now < resetsAt
        case .iCloudSignedOut, .iCloudUnavailable: true
        case .checking, .available, .serviceUnavailable: false
        }
    }
}

nonisolated enum DictationPhase: String, Sendable {
    case idle
    case recording
    case processing
    case success
    case error
}
