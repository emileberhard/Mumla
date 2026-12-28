import Cocoa
import IOKit.hid
import os

@MainActor
final class KeyboardMonitor {
    var onGlobePressed: (() -> Void)?
    var onGlobeReleased: (() -> Void)?
    var onEscapePressed: (() -> Void)?

    private enum Gesture {
        case idle
        case holding
        case pinnedWhileHeld
        case toggled
    }

    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Mumla", category: "KeyboardMonitor")
    private var eventTap: (port: CFMachPort, source: CFRunLoopSource)?
    private var isMonitoringRecordingKeys = false
    private let isFnHeld: () -> Bool
    private var fnIsDown = false
    private var lastGlobePress: Date = .distantPast
    private var gesture: Gesture = .idle

    var shortcutMode: KeyboardShortcutMode = .holdToTalk {
        didSet { resetToggleMode() }
    }

    var inToggleMode: Bool { gesture == .pinnedWhileHeld || gesture == .toggled }
    var isRunning: Bool { eventTap != nil }

    init(isFnHeld: @escaping () -> Bool = { CGEventSource.flagsState(.hidSystemState).contains(.maskSecondaryFn) }) {
        self.isFnHeld = isFnHeld
    }

    func resetToggleMode() {
        gesture = .idle
    }

    func update(for state: FlowState) {
        let isEnabled = state == .recording || state == .processing
        guard isMonitoringRecordingKeys != isEnabled else { return }
        isMonitoringRecordingKeys = isEnabled

        guard let tap = eventTap else { return }
        CGEvent.tapEnable(tap: tap.port, enable: false)
        CFRunLoopRemoveSource(CFRunLoopGetMain(), tap.source, .commonModes)
        eventTap = nil
        if !start() {
            logger.error("Failed to update keyboard monitor event mask")
            isMonitoringRecordingKeys = false
            _ = start()
        }
    }

    var eventMask: CGEventMask {
        var mask: CGEventMask = 1 << CGEventType.flagsChanged.rawValue
        if isMonitoringRecordingKeys {
            mask |= 1 << CGEventType.keyDown.rawValue
            mask |= 1 << CGEventType.keyUp.rawValue
        }
        return mask
    }

    func start() -> Bool {
        let callback: CGEventTapCallBack = { @Sendable _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let monitor = Unmanaged<KeyboardMonitor>.fromOpaque(refcon).takeUnretainedValue()
            let keyCode = type == .keyDown || type == .keyUp ? event.getIntegerValueField(.keyboardEventKeycode) : 0
            let fnPressed = type == .flagsChanged && event.flags.contains(.maskSecondaryFn)
            let blocked = MainActor.assumeIsolated {
                monitor.consumeEvent(type: type, keyCode: keyCode, fnPressed: fnPressed)
            }
            return blocked ? nil : Unmanaged.passUnretained(event)
        }

        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ), let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
            let cgAllowed = CGPreflightListenEventAccess()
            let hidAccess = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
            logger.error("Failed to create event tap. InputMonitoring cg=\(cgAllowed, privacy: .public) hid=\(self.describe(hidAccess), privacy: .public)")
            return false
        }

        eventTap = (port, source)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        logger.info("Keyboard monitor started. recordingKeys=\(self.isMonitoringRecordingKeys, privacy: .public)")
        return true
    }

    private func describe(_ access: IOHIDAccessType) -> String {
        switch access {
        case kIOHIDAccessTypeGranted:
            return "granted"
        case kIOHIDAccessTypeDenied:
            return "denied"
        case kIOHIDAccessTypeUnknown:
            return "unknown"
        default:
            return "unknown(\(access))"
        }
    }

    // MARK: - CGEvent Handling

    func consumeEvent(type: CGEventType, keyCode: Int64, fnPressed: Bool) -> Bool {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // Re-enable tap if disabled
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let eventTap { CGEvent.tapEnable(tap: eventTap.port, enable: true) }
                fnChanged(to: isFnHeld())
            }
            return false
        case .keyDown, .keyUp:
            // Detect escape key (don't block, just notify)
            if type == .keyDown && keyCode == 53 {
                DispatchQueue.main.async { [weak self] in
                    self?.onEscapePressed?()
                }
            }

            // Space-to-pin: while in hold-recording, press space to switch to toggle mode immediately.
            if type == .keyDown && keyCode == 49 && (gesture == .holding || gesture == .pinnedWhileHeld) {
                DispatchQueue.main.async { [weak self] in
                    guard self?.gesture == .holding else { return }
                    self?.gesture = .pinnedWhileHeld
                }
                return true
            }

            // Block globe key keyDown/keyUp events
            return keyCode == 63 || keyCode == 179
        case .flagsChanged:
            // Block Fn key events (both press and release)
            return fnChanged(to: fnPressed) || fnPressed
        default:
            return false
        }
    }

    @discardableResult
    private func fnChanged(to isDown: Bool) -> Bool {
        guard fnIsDown != isDown else { return false }
        fnIsDown = isDown
        DispatchQueue.main.async { [weak self] in
            self?.handleFlagChange(isFnPressed: isDown)
        }
        return true
    }

    private func handleFlagChange(isFnPressed: Bool) {
        switch shortcutMode {
        case .toggleOnly:
            guard isFnPressed else { return }
            if inToggleMode {
                gesture = .idle
                onGlobeReleased?()
            } else {
                gesture = .toggled
                onGlobePressed?()
            }
        case .holdToTalk where isFnPressed:
            let now = Date()
            let doubleTap = now.timeIntervalSince(lastGlobePress) < 0.3
            lastGlobePress = now
            if inToggleMode {
                onGlobeReleased?()
                gesture = .idle
            } else {
                // Start recording immediately (no delay)
                gesture = doubleTap ? .toggled : .holding
                onGlobePressed?()
            }
        case .holdToTalk:
            switch gesture {
            case .pinnedWhileHeld, .toggled:
                gesture = .toggled
            case .holding where Date().timeIntervalSince(lastGlobePress) < 0.5:
                // Too short - cancel like Escape (only for hold mode, not toggle)
                gesture = .idle
                onEscapePressed?()
            case .idle, .holding:
                gesture = .idle
                onGlobeReleased?()
            }
        }
    }
}
