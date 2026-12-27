@preconcurrency import AVFoundation
import CoreAudio
import Foundation
import OSLog

protocol DictationMicrophone: AnyObject {
    var metadata: [String: String] { get }
    func start(timeoutMilliseconds: Int) async throws
    func stop() -> Task<Void, Never>
}

typealias MakeDictationMicrophone = @MainActor (CapturedAudio) throws -> any DictationMicrophone

nonisolated final class CapturedAudio: Sendable {
    let providerSampleRate: Int
    private let original: OriginalAudioWriter
    private let converter: OSAllocatedUnfairLock<StreamingAudioConverter>
    private let onPCM16Data: @Sendable (Data) -> Void

    init(providerSampleRate: Int, original: OriginalAudioWriter, onPCM16Data: @escaping @Sendable (Data) -> Void) throws {
        guard providerSampleRate > 0, let format = OriginalAudio.pcm16Format(sampleRate: providerSampleRate) else {
            throw MicrophoneCaptureStartupError.invalidSampleRate(providerSampleRate)
        }
        self.providerSampleRate = providerSampleRate
        self.original = original
        self.onPCM16Data = onPCM16Data
        converter = OSAllocatedUnfairLock(uncheckedState: StreamingAudioConverter(outputFormat: format))
    }

    func receive(_ buffer: AVAudioPCMBuffer, delivering willDeliver: (Data) -> Void = { _ in }) {
        original.write(buffer)
        guard let pcm = converter.withLockUnchecked({ $0.convert(buffer)?.pcm16MonoData }), !pcm.isEmpty else { return }
        willDeliver(pcm)
        onPCM16Data(pcm)
    }
}

private enum PreferredInputMicrophone {
    private static func defaultInputDeviceID() throws -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID()
        var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafeMutablePointer(to: &deviceID) {
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                0,
                nil,
                &dataSize,
                $0
            )
        }

        guard status == noErr else {
            throw PreferredInputMicrophoneError.unableToReadSystemDefaultInputDevice(status)
        }

        return deviceID
    }

    private static func transportType(for deviceID: AudioDeviceID) -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var value: UInt32 = 0
        var dataSize = UInt32(MemoryLayout<UInt32>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, $0)
        }

        return status == noErr ? value : 0
    }

    static func systemDefaultInputMetadata() -> [String: String] {
        guard let deviceID = try? defaultInputDeviceID() else {
            return [
                "system_default_input_device_id": "unknown",
                "system_default_input_device_transport": "unknown",
            ]
        }

        return [
            "system_default_input_device_id": String(deviceID),
            "system_default_input_device_transport": transportDescription(for: deviceID),
        ]
    }

    private static func transportDescription(for deviceID: AudioDeviceID) -> String {
        switch transportType(for: deviceID) {
        case kAudioDeviceTransportTypeBuiltIn:
            "built_in"
        case kAudioDeviceTransportTypeVirtual:
            "virtual"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            "bluetooth"
        case kAudioDeviceTransportTypeContinuityCaptureWired, kAudioDeviceTransportTypeContinuityCaptureWireless:
            "continuity_capture"
        case kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeHDMI:
            "display"
        case kAudioDeviceTransportTypeUSB:
            "usb"
        default:
            "0x" + String(transportType(for: deviceID), radix: 16)
        }
    }
}

enum PreferredInputMicrophoneError: LocalizedError {
    case builtInMicrophoneUnavailable
    case unableToReadSystemDefaultInputDevice(OSStatus)

    var errorDescription: String? {
        switch self {
        case .builtInMicrophoneUnavailable:
            return "No built-in microphone was available for dictation."
        case .unableToReadSystemDefaultInputDevice(let status):
            return "Failed to read the system default audio input device (\(status))."
        }
    }
}

enum MicrophoneCaptureStartup {
    static let maxAttemptCount = 2
    static let firstBufferTimeoutMilliseconds = 1_000

    static func start(_ makeMicrophone: @MainActor () throws -> any DictationMicrophone) async throws -> any DictationMicrophone {
        var attempt = 1
        while true {
            let microphone = try makeMicrophone()
            let metadata = microphone.metadata.merging([
                "capture_startup_attempt": String(attempt),
                "capture_startup_timeout_ms": String(firstBufferTimeoutMilliseconds),
            ]) { _, new in new }
            do {
                try await microphone.start(timeoutMilliseconds: firstBufferTimeoutMilliseconds)
                guard !Task.isCancelled else {
                    await microphone.stop().value
                    throw CancellationError()
                }
                AppDiagnostics.info("Realtime microphone capture started", category: "audio",
                                    metadata: metadata.merging(microphone.metadata) { _, new in new })
                return microphone
            } catch where !Task.isCancelled && attempt < maxAttemptCount {
                AppDiagnostics.warning("Realtime microphone capture startup failed; rebuilding capture session", category: "audio",
                                       metadata: metadata.merging(microphone.metadata) { _, new in new }
                                        .merging(DiagnosticError(error).metadata) { _, new in new })
                attempt += 1
            }
        }
    }
}

enum MicrophoneCaptureStartupError: LocalizedError {
    case invalidSampleRate(Int)
    case captureSessionDidNotStart
    case noInputBuffers(timeoutMilliseconds: Int, attempt: Int)
    case unableToAddCaptureInput(String)
    case unableToAddCaptureOutput

    var errorDescription: String? {
        switch self {
        case .invalidSampleRate(let sampleRate):
            "Invalid microphone capture sample rate \(sampleRate)."
        case .captureSessionDidNotStart:
            "The built-in microphone capture session did not start."
        case .noInputBuffers(let timeoutMilliseconds, let attempt):
            if attempt > 0 {
                "The selected microphone produced no audio buffers within \(timeoutMilliseconds) ms after capture startup (attempt \(attempt))."
            } else {
                "The selected microphone produced no audio buffers within \(timeoutMilliseconds) ms after capture startup."
            }
        case .unableToAddCaptureInput(let name):
            "Unable to add \(name) as the capture session input."
        case .unableToAddCaptureOutput:
            "Unable to add audio data output to the capture session."
        }
    }
}

private nonisolated final class MicrophoneCaptureActivityMonitor: Sendable {
    private struct State {
        var bufferCount = 0
        var sampleCount = 0
        var byteCount = 0
    }

    private static let firstBufferPollInterval: Duration = .milliseconds(10)

    private let lock = OSAllocatedUnfairLock(initialState: State())

    func record(sampleCount: Int, byteCount: Int) {
        guard sampleCount > 0, byteCount > 0 else { return }

        lock.withLock { state in
            state.bufferCount += 1
            state.sampleCount += sampleCount
            state.byteCount += byteCount
        }
    }

    func waitForFirstBuffer(timeout: Duration) async throws -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !hasReceivedBuffer {
            guard ContinuousClock.now < deadline else { return false }
            try await Task.sleep(for: Self.firstBufferPollInterval)
        }
        return true
    }

    var metadata: [String: String] {
        let state = lock.withLock { $0 }
        return [
            "capture_buffer_count": String(state.bufferCount),
            "capture_sample_count": String(state.sampleCount),
            "capture_byte_count": String(state.byteCount),
        ]
    }

    private var hasReceivedBuffer: Bool {
        lock.withLock { $0.bufferCount > 0 }
    }
}

final class BuiltInMicrophoneCapture: NSObject, DictationMicrophone, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let captureSession = AVCaptureSession()
    private let captureOutput = AVCaptureAudioDataOutput()
    private let audio: CapturedAudio
    private let captureQueue = DispatchQueue(label: "emileberhard.WisprClone.built-in-microphone-capture")
    private let sessionQueue = DispatchQueue(label: "emileberhard.WisprClone.built-in-microphone-session")
    private let captureActivity = MicrophoneCaptureActivityMonitor()
    private let deliversPCM = OSAllocatedUnfairLock(initialState: true)
    private let device: AVCaptureDevice

    init(_ audio: CapturedAudio) throws {
        self.audio = audio
        self.device = try Self.builtInMicrophone()
        super.init()
        try configureCaptureSession()
    }

    var metadata: [String: String] {
        [
            "selected_capture_device_model": device.modelID,
            "selected_capture_device_transport": Self.transportDescription(for: device.transportType),
            "selected_capture_device_type": device.deviceType.rawValue,
            "selected_capture_device_connected": device.isConnected.description,
            "selected_capture_device_suspended": device.isSuspended.description,
            "selected_capture_device_in_use": device.isInUseByAnotherApplication.description,
            "capture_sample_rate": String(Int(OriginalAudioWriter.format.sampleRate)),
            "capture_channel_count": String(OriginalAudioWriter.format.channelCount),
            "capture_format": "pcm_f32le",
            "provider_sample_rate": String(audio.providerSampleRate),
            "capture_source": "av_capture_session",
            "available_capture_devices": Self.captureDevicesSummary(),
        ].merging(PreferredInputMicrophone.systemDefaultInputMetadata()) { _, new in new }
            .merging(captureActivity.metadata) { _, new in new }
    }

    func start(timeoutMilliseconds: Int) async throws {
        let isRunning = await withCheckedContinuation { continuation in
            sessionQueue.async { [captureSession] in
                captureSession.startRunning()
                continuation.resume(returning: captureSession.isRunning)
            }
        }

        guard isRunning else {
            throw MicrophoneCaptureStartupError.captureSessionDidNotStart
        }

        do {
            guard try await captureActivity.waitForFirstBuffer(timeout: .milliseconds(timeoutMilliseconds)) else {
                throw MicrophoneCaptureStartupError.noInputBuffers(timeoutMilliseconds: timeoutMilliseconds, attempt: 0)
            }
        } catch {
            await stop().value
            throw error
        }
    }

    func stop() -> Task<Void, Never> {
        captureOutput.setSampleBufferDelegate(nil, queue: nil)
        sessionQueue.async { [captureSession] in
            if captureSession.isRunning {
                captureSession.stopRunning()
            }
        }
        return Task {
            await withCheckedContinuation { continuation in
                captureQueue.async { [deliversPCM] in
                    deliversPCM.withLock { $0 = false }
                    continuation.resume()
                }
            }
        }
    }

    nonisolated func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard deliversPCM.withLock({ $0 }), let buffer = Self.pcmBuffer(from: sampleBuffer) else {
            return
        }
        audio.receive(buffer) { pcmData in
            captureActivity.record(sampleCount: Int(buffer.frameLength), byteCount: pcmData.count)
        }
    }

    private func configureCaptureSession() throws {
        captureSession.beginConfiguration()
        defer { captureSession.commitConfiguration() }

        let input = try AVCaptureDeviceInput(device: device)
        guard captureSession.canAddInput(input) else {
            throw MicrophoneCaptureStartupError.unableToAddCaptureInput(device.localizedName)
        }
        captureSession.addInput(input)

        captureOutput.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: OriginalAudioWriter.format.sampleRate,
            AVNumberOfChannelsKey: OriginalAudioWriter.format.channelCount,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: true,
        ]
        captureOutput.setSampleBufferDelegate(self, queue: captureQueue)

        guard captureSession.canAddOutput(captureOutput) else {
            throw MicrophoneCaptureStartupError.unableToAddCaptureOutput
        }
        captureSession.addOutput(captureOutput)
    }

    private static func builtInMicrophone() throws -> AVCaptureDevice {
        let discoverySession = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone],
            mediaType: .audio,
            position: .unspecified
        )

        guard let device = discoverySession.devices.first(where: isBuiltInAudioDevice(_:)) else {
            throw PreferredInputMicrophoneError.builtInMicrophoneUnavailable
        }

        return device
    }

    private nonisolated static func pcmBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer) else { return nil }
        let frameCount = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(
                  pcmFormat: AVAudioFormat(cmAudioFormatDescription: description),
                  frameCapacity: frameCount
              )
        else { return nil }
        buffer.frameLength = frameCount
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer, at: 0, frameCount: Int32(frameCount), into: buffer.mutableAudioBufferList
        )
        return status == noErr ? buffer : nil
    }

    private static func isBuiltInAudioDevice(_ device: AVCaptureDevice) -> Bool {
        device.hasMediaType(.audio)
            && UInt32(bitPattern: device.transportType) == kAudioDeviceTransportTypeBuiltIn
    }

    private static func captureDevicesSummary() -> String {
        let discoverySession = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone],
            mediaType: .audio,
            position: .unspecified
        )

        return discoverySession.devices
            .map {
                "\(transportDescription(for: $0.transportType)){connected=\($0.isConnected),suspended=\($0.isSuspended),in_use=\($0.isInUseByAnotherApplication)}"
            }
            .joined(separator: ";")
    }

    private static func transportDescription(for transportType: Int32) -> String {
        switch UInt32(bitPattern: transportType) {
        case kAudioDeviceTransportTypeBuiltIn:
            "built_in"
        case kAudioDeviceTransportTypeVirtual:
            "virtual"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            "bluetooth"
        case kAudioDeviceTransportTypeContinuityCaptureWired, kAudioDeviceTransportTypeContinuityCaptureWireless:
            "continuity_capture"
        case kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeHDMI:
            "display"
        case kAudioDeviceTransportTypeUSB:
            "usb"
        default:
            "0x" + String(UInt32(bitPattern: transportType), radix: 16)
        }
    }
}
