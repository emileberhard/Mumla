import SwiftUI
import UIKit

final class KeyboardViewController: UIInputViewController {
    private let bridge = KeyboardBridgeClient()
    private let runtime = KeyboardRuntime.shared
    private var keyboardFeedback: KeyboardFeedback?
    private var postAppearRefreshTask: Task<Void, Never>?
    private var automaticStartTask: Task<Void, Never>?
    private var stateObserver: DarwinNotificationObserver?
    private var keyboardViewIsVisible = false
    private var mirroredPhase: KeyboardRuntime.Phase = .idle

    var documentIdentifier: UUID? { textDocumentProxy.documentIdentifier }

    func insert(_ text: String) -> Bool {
        guard keyboardViewIsVisible else { return false }
        textDocumentProxy.insertText(text)
        return true
    }

    // Removes the system dictation key from the strip below the keyboard.
    // UIKit reads this before viewDidLoad, so it must be set at init and
    // re-asserted on every appearance; a viewDidLoad-only set leaves the
    // key visible.
    override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
        hasDictationKey = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        hasDictationKey = true
    }

    isolated deinit {
        CrashReporting.breadcrumb(
            "Keyboard controller released",
            category: "keyboard_delivery",
            metadata: ["client": bridge.clientID]
        )
        bridge.deactivate()
        keyboardFeedback?.deactivate()
    }

    override func loadView() {
        view = KeyboardInputView(frame: .zero, inputViewStyle: .keyboard)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        CrashReporting.bootstrap(process: "keyboard")

        let keyboardFeedback = KeyboardFeedback(inputView: view)
        self.keyboardFeedback = keyboardFeedback

        bridge.onTranscript = { [weak self] text in self?.insert(text) ?? false }
        bridge.documentIdentifier = { [weak self] in self?.documentIdentifier }
        bridge.startLocal = { [weak self] attempt in self?.startLocalDictation(attempt) }
        bridge.stopLocal = { [weak self] in self?.runtime.stop() }
        bridge.cancelLocal = { [weak self] in self?.runtime.cancel() }

        let actions = KeyboardActions(
            insert: { [weak self] text in self?.textDocumentProxy.insertText(text) },
            deleteBackward: { [weak self] in self?.textDocumentProxy.deleteBackward() },
            nextKeyboard: { [weak self] in self?.advanceToNextInputMode() },
            dismissKeyboard: { [weak self] in self?.dismissKeyboard() },
            playKeyFeedback: { location in keyboardFeedback.keyPressed(at: location) },
            playControlFeedback: { location in keyboardFeedback.controlPressed(at: location) },
            setDictationTextureActive: { active in keyboardFeedback.setDictationTextureActive(active) },
            // Deactivation publishes a synthetic .idle; only real phase
            // transitions while the keyboard is on screen should click the
            // mechanism.
            playDictationStartFeedback: { [weak self] in
                guard let self, self.keyboardViewIsVisible else { return }
                keyboardFeedback.dictationStarted(recordingStart: self.bridge.recordingStartDate)
            },
            playDictationStopFeedback: { [weak self] in
                guard let self, self.keyboardViewIsVisible else { return }
                keyboardFeedback.dictationStopped()
            },
            // Fires repeatedly for one tap (touch-down plus finger jitter), so
            // it must stay idempotent: refresh the host record, never clear it.
            prepareForStartSessionLaunch: { [weak self] in
                guard let self else { return }
                self.inspectHostApplication()
                self.bridge.prepareLaunch()
            },
            insertHeldResult: { [weak self] in self?.bridge.insertHeldResult() }
        )

        let host = UIHostingController(rootView: KeyboardRootView(bridge: bridge, actions: actions))
        host.safeAreaRegions = []
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.isOpaque = false
        host.view.backgroundColor = .clear
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        host.didMove(toParent: self)

        let height = view.heightAnchor.constraint(equalToConstant: 258)
        height.priority = UILayoutPriority(999)
        height.isActive = true
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        hasDictationKey = true
        refreshBridgeContext()
        runtime.warm(in: view)
        mirrorRuntime()
        bridge.activate()
        keyboardFeedback?.activate()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        keyboardViewIsVisible = true
        runtime.onChange = { [weak self] in self?.mirrorRuntime() }
        runtime.visibleController = self
        mirrorRuntime()
        stateObserver = DarwinNotificationObserver(name: DictationBridge.Event.stateChanged) { [weak self] in
            self?.resumeLaunchedAttempt()
            self?.deliverAutomaticStartHapticIfReady()
        }
        inspectHostApplication()
        bridge.claimTranscripts(.appeared)
        refreshBridgeAndLayout()
        // onChange in the root view only sees transitions; reappearing
        // mid-dictation needs an explicit sync to restart the texture.
        keyboardFeedback?.setDictationTextureActive(bridge.phase == .recording)
        resumeLaunchedAttempt()
        deliverAutomaticStartHapticIfReady()

        postAppearRefreshTask?.cancel()
        postAppearRefreshTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(150))
            } catch {
                return
            }
            guard let self, self.view.window != nil else { return }
            self.inspectHostApplication()
            self.refreshBridgeAndLayout()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        keyboardViewIsVisible = false
        if runtime.visibleController === self { runtime.visibleController = nil }
        stateObserver = nil
        postAppearRefreshTask?.cancel()
        postAppearRefreshTask = nil
        bridge.deactivate()
        keyboardFeedback?.deactivate()
    }

    private func refreshBridgeAndLayout() {
        refreshBridgeContext()
        bridge.refresh()
        view.setNeedsLayout()
        view.layoutIfNeeded()
    }

    // The resolved bundle identifier is only intermittently correct — the
    // arbiter names SpringBoard, or nothing, while the App Switcher or Home
    // Screen has been on screen, even though the same app still hosts the
    // keyboard — whereas the host process ID stays stable for as long as that
    // host lives. So a good reading is remembered against that process ID and
    // an unusable one can no longer erase it. The record lives in the App Group
    // because iOS replaces this controller while the extension process lives on,
    // and because the app reads it to know where to switch back to.
    private func inspectHostApplication() {
        let processIdentifier = HostApplicationDetector.hostProcessIdentifier(for: self)
        let bundleIdentifier = HostApplicationDetector.detect(for: self)
        #if DEBUG
        HostApplicationDetector.recordProbe(
            for: self,
            resolvedBundleIdentifier: bundleIdentifier
        )
        #endif

        DictationBridge.rememberKeyboardHost(
            bundleIdentifier: bundleIdentifier,
            processIdentifier: processIdentifier
        )
    }

    private func startLocalDictation(_ attempt: UUID) {
        Task { @MainActor in
            do {
                try await runtime.start(in: view, attempt: attempt, documentIdentifier: documentIdentifier)
            } catch KeyboardRuntime.StartFailure.blocked(let reason) {
                bridge.blocker = reason
            } catch {
                bridge.microphoneFailed(attempt: attempt)
            }
            mirrorRuntime()
        }
    }

    private func resumeLaunchedAttempt() {
        guard keyboardViewIsVisible, runtime.phase == .idle, bridge.phase != .recording, bridge.phase != .processing,
              let attempts = LaunchAttempts.shared, let claimed = attempts.newestClaimed() else { return }
        refreshBridgeContext()
        bridge.refresh()
        if case .launch = bridge.route { return }
        guard let attempt = attempts.start(claimed.id) else { return }
        CrashReporting.breadcrumb("Launched dictation resumed", category: "keyboard", metadata: ["attempt": attempt.id.uuidString])
        bridge.resume(attempt.id)
    }

    private func mirrorRuntime() {
        let phase: DictationPhase = switch runtime.phase {
        case .idle: .idle
        case .opening, .recording: .recording
        case .finishing: .processing
        }
        if runtime.phase != mirroredPhase {
            mirroredPhase = runtime.phase
            if mirroredPhase == .recording { deliverAutomaticStartHapticIfReady() }
        }
        bridge.local = .init(phase: phase, recordingStartDate: runtime.recordingStartDate,
                             recordingDeadline: runtime.recordingStartDate?.addingTimeInterval(TimeInterval(AccessGrant.maximumAudioSeconds)),
                             level: runtime.level)
        if runtime.phase == .idle, bridge.blocker != .microphone { bridge.blocker = runtime.preflight() }
    }

    private func deliverAutomaticStartHapticIfReady() {
        guard automaticStartTask == nil, keyboardViewIsVisible,
              let attempt = DictationBridge.automaticStartHapticAttempt(),
              let defaults = DictationBridge.sharedDefaults else { return }
        let recordingHere = runtime.phase == .recording && runtime.attemptID == attempt
        let recordingInApp = defaults.string(forKey: DictationBridge.DefaultsKey.phaseAttempt) == attempt.uuidString
            && defaults.string(forKey: DictationBridge.DefaultsKey.phase) == DictationPhase.recording.rawValue
        guard recordingHere || recordingInApp else {
            if LaunchAttempts.shared?.isExpired(attempt) == true { DictationBridge.clearAutomaticStartHapticPending() }
            return
        }
        automaticStartTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { automaticStartTask = nil }
            do {
                _ = try await keyboardFeedback?.automaticDictationStarted()
                CrashReporting.breadcrumb("Automatic-start haptic submitted", category: "keyboard", metadata: ["attempt": attempt.uuidString])
            } catch {
                CrashReporting.capture(message: "Automatic-start haptic failed", context: "automatic_start_haptic", error: error)
            }
            DictationBridge.clearAutomaticStartHapticPending()
            bridge.refresh()
        }
    }

    private func refreshBridgeContext() {
        bridge.hasFullAccess = hasFullAccess
        bridge.needsInputModeSwitchKey = shouldShowInputModeSwitchKey
        DictationBridge.recordKeyboardActive()
    }

    private var shouldShowInputModeSwitchKey: Bool {
        // iOS 27 beta can crash inside UIKit when this property is read as the
        // extension reappears. Use UIKit's current answer on iOS 26 so Face ID
        // iPhones don't get a duplicate custom Globe above the system one.
        let version = ProcessInfo.processInfo.operatingSystemVersion
        guard version.majorVersion < 27 else {
            return false
        }

        return needsInputModeSwitchKey
    }

}
