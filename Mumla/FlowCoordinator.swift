import SpeakerRecognition
import DictationLibrary
import AVFoundation
import AppKit
import GrantKit
import os
import SwiftUI
import Observation
import ServiceManagement
import SpeechKit

enum SettingsTab: Hashable {
    case transcripts
    case dictionary
    case general
}

@MainActor
@Observable
final class FlowCoordinator {
    static let shared = FlowCoordinator(
        access: MumlaAccess(),
        dataStore: MumlaDataStore(onPersistenceError: reportPersistenceError),
        makeMicrophone: { try BuiltInMicrophoneCapture($0) },
        pasteTarget: { NSWorkspace.shared.frontmostApplication?.processIdentifier },
        deliver: TextPaster.paste
    )
    let access: MumlaAccess
    let settings: DictationSettings

    // MARK: - State
    var state: FlowState = .idle {
        didSet {
            guard state != oldValue else { return }
            keyboardMonitor.update(for: state)
            AppDiagnostics.info(
                "Flow state changed",
                category: "state",
                metadata: [
                    "from": String(describing: oldValue),
                    "to": String(describing: state),
                ]
            )
        }
    }
    var transcript = ""
    var settingsTab: SettingsTab = .general
    var recoveryError: String?
    @ObservationIgnored private(set) lazy var unfinished = UnfinishedDictations(
        dataStore: dataStore, access: access,
        settings: { [unowned self] in settings.request },
        voice: { [weak self] in await self?.settings.onlyMyVoice(for: $0) }
    )
    var retries: TranscriptionRetries { unfinished.retries }

    var autoSend: Bool {
        didSet {
            UserDefaults.standard.set(autoSend, forKey: "autoSend")
        }
    }

    var keyboardShortcutMode: KeyboardShortcutMode {
        didSet {
            UserDefaults.standard.set(keyboardShortcutMode.rawValue, forKey: "keyboardShortcutMode")
            keyboardMonitor.shortcutMode = keyboardShortcutMode
            AppDiagnostics.info(
                "Keyboard shortcut mode changed",
                category: "input",
                metadata: ["mode": keyboardShortcutMode.rawValue]
            )
        }
    }

    private(set) var inputMonitoringPermissionGranted = false
    private(set) var accessibilityPermissionGranted = false

    enum ShortcutStatus {
        case waitingForPermissions
        case running
        case needsRestart
        case unavailable
    }

    private(set) var shortcutStatus: ShortcutStatus = .waitingForPermissions
    @ObservationIgnored private var permissionWatch: Task<Void, Never>?
    private let inputMonitoringGrantedAtLaunch = SystemPermission.inputMonitoring.isGranted

    var launchAtLogin: Bool {
        get {
            SMAppService.mainApp.status == .enabled
        }
        set {
            do {
                if newValue {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                AppDiagnostics.error("Launch at login could not be changed", category: "app",
                                     metadata: ["enabled": newValue.description], error: error)
                NSAlert(error: error).runModal()
            }
        }
    }

    let dataStore: MumlaDataStore
    private let makeMicrophone: MakeDictationMicrophone
    private let pasteTarget: @MainActor () -> pid_t?
    private let deliver: @MainActor (_ text: String, _ autoSend: Bool, _ target: pid_t) -> Void
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    private let keyboardMonitor = KeyboardMonitor()

    var isLockedRecording: Bool { keyboardMonitor.inToggleMode }

    private(set) var recordingStartTime: Date?
    private(set) var recordingLimit = TimeInterval(AccessGrant.maximumAudioSeconds)

    var recordingDeadline: Date? {
        recordingStartTime?.addingTimeInterval(recordingLimit)
    }

    private struct Capture {
        let dictation: LiveDictation
        let microphone: any DictationMicrophone
    }

    private var capture: Capture?
    private var captureStart: Task<Void, Never>?
    private var captureID: UUID? {
        didSet { recordingStopTask?.cancel() }
    }
    private var finishing: LiveDictation?
    @ObservationIgnored private var recordingStopTask: Task<Void, Never>?
    @ObservationIgnored private var messageDismissTask: Task<Void, Never>?

    init(access: MumlaAccess, dataStore: MumlaDataStore, makeMicrophone: @escaping MakeDictationMicrophone,
         pasteTarget: @escaping @MainActor () -> pid_t?, deliver: @escaping @MainActor (_ text: String, _ autoSend: Bool, _ target: pid_t) -> Void) {
        self.access = access
        self.dataStore = dataStore
        self.makeMicrophone = makeMicrophone
        self.pasteTarget = pasteTarget
        self.deliver = deliver
        let defaults = UserDefaults.standard

        self.settings = DictationSettings(access: access, dataStore: dataStore)
        self.autoSend = defaults.bool(forKey: "autoSend")
        let keyboardShortcutModeRaw = defaults.string(forKey: "keyboardShortcutMode") ?? KeyboardShortcutMode.holdToTalk.rawValue
        self.keyboardShortcutMode = KeyboardShortcutMode(rawValue: keyboardShortcutModeRaw) ?? .holdToTalk

        KeychainStore.deleteRetiredAPIKeys()

        observers = [
            NotificationCenter.default.addObserver(forName: .mumlaAccountInvalidated, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.endDictation { $0.abandon($1) } }
            },
            NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.retries.retryNow() }
            },
            NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.retries.retryNow() }
            },
        ]
        unfinished.start()

        Task { await importLegacyAudio() }
        AppDiagnostics.info(
            "FlowCoordinator initialized",
            category: "app",
            metadata: [
                "auto_send": autoSend.description,
                "keyboard_shortcut_mode": keyboardShortcutMode.rawValue,
                "language_hints": settings.languages.joined(separator: ","),
            ]
        )
    }

    func startInterface() {
        setupKeyboardMonitor()
        Task {
            FloatingWindowController.shared.showWindow()
            OnboardingController.shared.showIfNeeded(coordinator: self)
        }
    }

    static func reportPersistenceError(_ error: any Error) {
        AppDiagnostics.error("App data persistence failed", category: "persistence", error: error)
    }

    func forgetMyVoice() async {
        do {
            guard try await !settings.forgetMyVoice() else { return }
            showAlert(String(localized: "Your voice is forgotten here. Keep Mumla until you're online, so it can delete your voice from iCloud too."))
        } catch {
            AppDiagnostics.error("Voice profile could not be deleted", category: "voice_filter", error: error)
            showAlert(String(localized: "Couldn't forget your voice. Try again."))
        }
    }

    private func showAlert(_ message: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.runModal()
    }

    // MARK: - Setup
    
    private func setupKeyboardMonitor() {
        keyboardMonitor.shortcutMode = keyboardShortcutMode
        keyboardMonitor.onGlobePressed = { [weak self] in
            self?.startRecording()
        }
        keyboardMonitor.onGlobeReleased = { [weak self] in
            self?.stopRecording()
        }
        keyboardMonitor.onEscapePressed = { [weak self] in
            self?.cancel()
        }
        // No prompt at launch: the onboarding window owns permission
        // requests, so a fresh install is not greeted by raw system dialogs.
        observePermissions()
    }

    /// Creates the global hotkey event tap only once the permissions it needs
    /// are already granted. The tap is an active (event-consuming) tap so it
    /// can swallow the Fn/globe key, and active taps require Accessibility;
    /// creating one while untrusted makes macOS post its own "Accessibility
    /// Access" prompt — the raw dialog the onboarding window replaces. Gating
    /// on both grants guarantees `tapCreate` never triggers a system prompt.
    private func refreshShortcutPermissions() {
        inputMonitoringPermissionGranted = SystemPermission.inputMonitoring.isGranted
        accessibilityPermissionGranted = SystemPermission.accessibility.isGranted
        guard !keyboardMonitor.isRunning else { return }
        guard inputMonitoringPermissionGranted, accessibilityPermissionGranted else {
            shortcutStatus = .waitingForPermissions
            return
        }
        if keyboardMonitor.start() {
            shortcutStatus = .running
        } else {
            shortcutStatus = inputMonitoringGrantedAtLaunch ? .unavailable : .needsRestart
        }
    }

    /// Keeps permission state live and starts the hotkey event tap as soon
    /// as the required grants land, so a grant made while the app runs takes
    /// effect without a relaunch.
    func observePermissions() {
        permissionWatch?.cancel()
        refreshShortcutPermissions()
        guard !inputMonitoringPermissionGranted || !accessibilityPermissionGranted else { return }
        let missing: SystemPermission = inputMonitoringPermissionGranted ? .accessibility : .inputMonitoring
        permissionWatch = Task { [weak self] in
            for await granted in PermissionMonitor.updates(for: missing) where granted {
                guard !Task.isCancelled else { return }
                self?.observePermissions()
                return
            }
        }
    }

    func guideInputMonitoringAccess() async {
        await PermissionGuide.request(.inputMonitoring)
        inputMonitoringPermissionGranted = SystemPermission.inputMonitoring.isGranted
    }

    func guideAccessibilityAccess() async {
        await PermissionGuide.request(.accessibility)
        accessibilityPermissionGranted = SystemPermission.accessibility.isGranted
    }

    // MARK: - Recovery

    func importLegacyAudio() async {
        do { try await LegacyRecordingImport(dataStore: dataStore).run() }
        catch {
            recoveryError = String(localized: "Couldn't add recordings from an earlier version of Mumla.")
            AppDiagnostics.error("Legacy audio import failed", category: "recovery", error: error)
        }
    }

    func transcribeAgain(_ id: UUID) {
        recoveryError = nil
        Task {
            do {
                try await unfinished.transcribeAgain(id)
            } catch {
                recoveryError = TranscriptionFailureMessage.text(for: error, allowance: access.state)
                AppDiagnostics.error("Transcribe again failed", category: "recovery", metadata: ["recording_id": id.uuidString], error: error)
            }
        }
    }

    // MARK: - Recording
    
    func startRecording() {
        // Match iOS: no new session while one is recording or still stopping.
        // Escape (or a quick Fn tap) cancels an in-flight stop instead.
        switch state {
        case .idle, .success, .notice, .error:
            break
        case .recording, .processing:
            return
        }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        AppDiagnostics.info(
            "Start recording requested",
            category: "recording",
            metadata: ["auto_send": autoSend.description]
        )

        FloatingWindowController.shared.showWindow()
        startRealtimeRecording()
    }

    func stopRecording() {
        guard state == .recording else { return }
        captureID = nil
        AudioAnalyzer.resetLevel()
        guard let capture else {
            AppDiagnostics.info("Recording stopped before the microphone started", category: "recording")
            endDictation { $0.cancel($1) }
            return
        }
        capture.dictation.drainInput(capture.microphone.stop())
        self.capture = nil
        finish(capture.dictation)
    }

    private func stopRecording(captureID: UUID) {
        guard self.captureID == captureID else { return }
        keyboardMonitor.resetToggleMode()
        stopRecording()
    }

    private func stopRefused(_ captureID: UUID, _ refusal: AccessFailure) {
        guard self.captureID == captureID else { return }
        guard capture == nil else { return stopRecording(captureID: captureID) }
        endDictation { $0.cancel($1) }
        showError(TranscriptionFailureMessage.text(for: refusal, allowance: access.state))
    }

    func cancel() {
        AppDiagnostics.info("Cancel realtime recording requested", category: "recording")
        endDictation { $0.cancel($1) }
    }

    private func endDictation(_ end: (UnfinishedDictations, LiveDictation) -> Void) {
        captureID = nil
        captureStart?.cancel()
        captureStart = nil
        if let capture {
            capture.dictation.drainInput(capture.microphone.stop())
            AudioAnalyzer.resetLevel()
            end(unfinished, capture.dictation)
            access.refreshInBackground()
        }
        capture = nil
        if let finishing { end(unfinished, finishing) }
        finishing = nil
        recordingStartTime = nil
        state = .idle
        keyboardMonitor.resetToggleMode()
    }

    // MARK: - Transcription
    
    private func showError(_ message: String) {
        AppDiagnostics.error("Showing error state", category: "state")
        show(.error(message: message), for: .seconds(4))
    }

    private func show(_ message: FlowState, for duration: Duration) {
        recordingStartTime = nil
        AudioAnalyzer.resetLevel()
        keyboardMonitor.resetToggleMode()
        state = message
        messageDismissTask?.cancel()
        messageDismissTask = Task {
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, state == message else { return }
            state = .idle
        }
    }

    func startRealtimeRecording() {
        if let failure = access.state.blockingFailure {
            access.refreshInBackground()
            showError(TranscriptionFailureMessage.text(for: failure, allowance: access.state))
            return
        }
        let captureID = UUID()
        self.captureID = captureID
        let grant = GrantedDictation.requestGrant(from: access)
        recordingStartTime = Date()
        recordingLimit = TimeInterval(AccessGrant.maximumAudioSeconds)
        scheduleRecordingStop(captureID: captureID)
        state = .recording
        AppDiagnostics.info("Starting realtime recording", category: "realtime", metadata: ["recording_id": captureID.uuidString])

        Task { [weak self] in
            switch await grant.result {
            case .success(let reserved) where self?.captureID == captureID:
                self?.recordingLimit = reserved.audioLimit
                self?.scheduleRecordingStop(captureID: captureID)
            case .failure(let error):
                guard let refusal = AccessFailure(in: error), refusal.refusesDictation else { return }
                self?.stopRefused(captureID, refusal)
            case .success:
                break
            }
        }
        captureStart = Task(name: "RealtimeDictation") { [weak self] in await self?.startCapture(captureID, grant: grant) }
    }

    private func startCapture(_ id: UUID, grant: Task<AccessGrant, any Error>) async {
        var started: LiveDictation?
        do {
            let dictation = try await unfinished.begin(id: id) { [access] request, voice in
                GrantedDictation.live(request: request, grants: access, grant: grant, voice: voice) { [weak self] in
                    Task { @MainActor in self?.stopRecording(captureID: id) }
                }
            }
            started = dictation
            try Task.checkCancellation()
            let microphone = try await MicrophoneCaptureStartup.start {
                try makeMicrophone(CapturedAudio(providerSampleRate: dictation.dictation.sampleRate, original: dictation.original) { pcm in
                    AudioAnalyzer.pushExternalRMS(PCM16AudioLevel.rms(from: pcm))
                    dictation.dictation.append(pcm)
                })
            }
            capture = Capture(dictation: dictation, microphone: microphone)
        } catch {
            grant.cancel()
            if let started { unfinished.cancel(started) }
            guard !Task.isCancelled, captureID == id else { return }
            captureID = nil
            AppDiagnostics.error("Failed to start realtime dictation", category: "realtime", metadata: ["recording_id": id.uuidString], error: error)
            showError(String(localized: "Couldn't start the microphone. Try again."))
        }
    }

    private func scheduleRecordingStop(captureID: UUID) {
        recordingStopTask?.cancel()
        guard let deadline = recordingDeadline else { return }
        recordingStopTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            self?.stopRecording(captureID: captureID)
        }
    }

    private func finish(_ dictation: LiveDictation) {
        let stoppedAt = ContinuousClock.now
        let target = pasteTarget()
        let duration = Duration.seconds(recordingStartTime.map { Date().timeIntervalSince($0) } ?? 0)
        AppDiagnostics.info("Stopping realtime recording", category: "realtime",
                            metadata: ["recording_id": dictation.id.uuidString, "duration_ms": String(duration.wholeMilliseconds)])
        recordingStartTime = nil
        let finalize = unfinished.stop(dictation, duration: duration)
        finishing = dictation
        state = .processing
        let patience = Task { [weak self] in
            do { try await Task.sleep(for: GrantedDictation.latestDelivery) } catch { return }
            guard let self, finishing === dictation else { return }
            finishing = nil
            showSaved()
        }
        Task(name: "RealtimeStop") { [weak self] in
            let outcome = await finalize()
            patience.cancel()
            guard let self, let outcome else { return }
            access.refreshInBackground()
            let isAwaited = finishing === dictation
            if isAwaited { finishing = nil }
            conclude(dictation, outcome: outcome, isAwaited: isAwaited, target: target, stoppedAt: stoppedAt)
        }
    }

    private func conclude(_ dictation: LiveDictation, outcome: DictationOutcome, isAwaited: Bool, target: pid_t?, stoppedAt: ContinuousClock.Instant) {
        let handedOffAt = ContinuousClock.now
        let measurements = DictationTiming.measurements(of: outcome.timing, stoppedAt: stoppedAt, handedOffAt: handedOffAt)
        let reachesTarget = isAwaited && target != nil && pasteTarget() == target
        let metadata = [
            "recording_id": dictation.id.uuidString,
            "disposition": outcome.disposition.rawValue,
            "uncertain_dispatches": String(outcome.uncertainDispatches),
            "fallback_reason": outcome.fallbackReason ?? "none",
            "service_dictation_id": outcome.timing?.serviceDictationID ?? "none",
            "pasted": String(reachesTarget && dictation.entry.result != nil),
        ].merging(outcome.transcript?.voices?.metadata ?? [:]) { _, new in new }
        AppDiagnostics.info("Realtime recording finished", category: "realtime", metadata: metadata, measurements: measurements)

        guard let result = dictation.entry.result else {
            guard let failure = outcome.failure, dictation.entry.disposition != .complete else {
                if isAwaited { returnToIdle() }
                return
            }
            AppDiagnostics.error("Dictation has no text yet", category: "realtime", metadata: metadata, error: failure)
            guard isAwaited else { return }
            if outcome.disposition == .incomplete {
                showError(TranscriptionFailureMessage.incomplete)
            } else if let refusal = AccessFailure(in: failure), refusal.refusesDictation {
                showError(TranscriptionFailureMessage.text(for: refusal, allowance: access.state))
            } else {
                showSaved()
            }
            return
        }
        if DictationTiming.isSlow(stoppedAt: stoppedAt, handedOffAt: handedOffAt) {
            AppDiagnostics.warning("Dictation text was slow to arrive", category: "realtime", metadata: metadata, measurements: measurements)
        }
        guard isAwaited else { return }
        guard reachesTarget, let target else {
            show(.notice(message: String(localized: "The text is in Transcripts.")), for: .seconds(4))
            return
        }
        state = .success
        transcript = result.text
        deliver(result.text, autoSend, target)
        Task {
            try? await Task.sleep(for: .seconds(0.8))
            if state == .success { returnToIdle() }
        }
    }

    private func showSaved() {
        show(.notice(message: TranscriptionFailureMessage.saved), for: .seconds(4))
    }

    private func returnToIdle() {
        state = .idle
        keyboardMonitor.resetToggleMode()
    }

    func openDiagnosticsLogsFolder() {
        AppDiagnostics.openLogsFolder()
    }

    func copyDiagnostics() {
        AppDiagnostics.copyRecentDiagnostics()
    }

}
