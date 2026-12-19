import AVFAudio

@MainActor
final class KeyboardMediaHold {
    private(set) var isHeld = false

    func hold() throws -> String? {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [])
        let builtIn = session.availableInputs?.first { $0.portType == .builtInMic }?.portName
        try session.setCategory(.playback, mode: .default, options: [])
        try session.setActive(true)
        isHeld = true
        return builtIn
    }

    func release() {
        guard isHeld else { return }
        isHeld = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
