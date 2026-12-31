#if DEBUG && MUMLA_KEYBOARD_CAPTURE_TEST
import UIKit
import WebKit
import os

@MainActor
final class KeyboardViewController: UIInputViewController {
    private let microphone = PageMicrophone()
    private let hold = KeyboardMediaHold()
    private let awake = KeyboardScreenAwake()
    private var test: Task<Void, Never>?
    private var frames = 0

    static func useSyntheticInput(_ preferences: WKPreferences) {
        let selector = NSSelectorFromString("_setMockCaptureDevicesEnabled:")
        precondition(preferences.responds(to: selector))
        let enable = unsafeBitCast(preferences.method(for: selector), to: (@convention(c) (NSObject, Selector, Bool) -> Void).self)
        enable(preferences, selector, true)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        microphone.warm(in: view)
        guard test == nil else { return }
        test = Task {
            let log = Logger(subsystem: "MumlaKeyboard", category: "capture_test")
            do {
                try await checkCapture()
                log.notice("Keyboard capture test passed")
            } catch is CancellationError {
                log.error("Keyboard capture test interrupted")
            } catch Failure.stalled {
                log.error("Keyboard capture test failed: audio stalled")
            } catch {
                log.error("Keyboard capture test failed to open the synthetic input")
            }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        test?.cancel()
        test = nil
    }

    private func checkCapture() async throws {
        defer { hold.release() }
        _ = try hold.hold()
        frames = 0
        microphone.onAudio = { [weak self] _, _, pcm in self?.frames += pcm.count / MemoryLayout<Int16>.size }
        let input = try await microphone.open(in: view, builtIn: "Mock audio device 1")
        awake.hold(in: view.layer)
        defer { awake.release() }
        try? await Task.sleep(for: .seconds(1))
        let initial = frames
        try? await Task.sleep(for: .seconds(2))
        let later = frames - initial
        await microphone.close()
        try Task.checkCancellation()
        guard Double(later) >= input.sampleRate * 1.5 else { throw Failure.stalled }
    }

    private enum Failure: Error { case stalled }
}
#endif
