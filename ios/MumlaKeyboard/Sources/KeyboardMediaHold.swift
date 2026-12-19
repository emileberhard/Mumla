import AVFAudio

@MainActor
final class KeyboardMediaHold {
    private(set) var isHeld = false

    func hold() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, options: [])
        try session.setActive(true)
        isHeld = true
    }

    func release() {
        guard isHeld else { return }
        isHeld = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    var unwantedInputLabels: Set<String> {
        let session = AVAudioSession.sharedInstance()
        let external: Set<AVAudioSession.Port> = [.bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .headphones, .headsetMic, .usbAudio, .carAudio, .airPlay]
        let outputs = session.currentRoute.outputs.filter { external.contains($0.portType) }.map(\.portName)
        let inputs = (session.availableInputs ?? []).filter { $0.portType != .builtInMic }.map(\.portName)
        return Set(outputs + inputs)
    }

    var builtInInputLabel: String? {
        AVAudioSession.sharedInstance().availableInputs?.first { $0.portType == .builtInMic }?.portName
    }
}
