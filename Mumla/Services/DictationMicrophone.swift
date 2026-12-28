@preconcurrency import AVFoundation
import CoreAudio
import Foundation
import os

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
        guard let format = OriginalAudio.pcm16Format(sampleRate: providerSampleRate) else {
            throw MicrophoneCaptureStartupError.unsupportedSampleRate
        }
        self.providerSampleRate = providerSampleRate
        self.original = original
        self.onPCM16Data = onPCM16Data
        converter = OSAllocatedUnfairLock(uncheckedState: StreamingAudioConverter(outputFormat: format))
    }

    @discardableResult
    func receive(_ buffer: AVAudioPCMBuffer) -> Bool {
        original.write(buffer)
        guard let pcm = converter.withLockUnchecked({ $0.convert(buffer)?.pcm16MonoData }), !pcm.isEmpty else { return false }
        onPCM16Data(pcm)
        return true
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

enum MicrophoneCaptureStartupError: Error {
    case unsupportedSampleRate
    case builtInMicrophoneUnavailable
    case captureSessionDidNotStart
    case noInputBuffers
    case unableToAddCaptureInput
    case unableToAddCaptureOutput
}

final class BuiltInMicrophoneCapture: NSObject, DictationMicrophone, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let captureSession = AVCaptureSession()
    private let captureOutput = AVCaptureAudioDataOutput()
    private let audio: CapturedAudio
    private let captureQueue = DispatchQueue(label: "emileberhard.WisprClone.built-in-microphone-capture")
    private let sessionQueue = DispatchQueue(label: "emileberhard.WisprClone.built-in-microphone-session")
    private let receivedAudio = OSAllocatedUnfairLock(initialState: false)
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
            "capture_received_audio": receivedAudio.withLock { $0 }.description,
        ]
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
            let deadline = ContinuousClock.now + .milliseconds(timeoutMilliseconds)
            while !receivedAudio.withLock({ $0 }) {
                guard ContinuousClock.now < deadline else {
                    throw MicrophoneCaptureStartupError.noInputBuffers
                }
                try await Task.sleep(for: .milliseconds(10))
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
        if audio.receive(buffer) { receivedAudio.withLock { $0 = true } }
    }

    private func configureCaptureSession() throws {
        captureSession.beginConfiguration()
        defer { captureSession.commitConfiguration() }

        let input = try AVCaptureDeviceInput(device: device)
        guard captureSession.canAddInput(input) else {
            throw MicrophoneCaptureStartupError.unableToAddCaptureInput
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
        guard let device = microphones().first(where: { UInt32(bitPattern: $0.transportType) == kAudioDeviceTransportTypeBuiltIn }) else {
            throw MicrophoneCaptureStartupError.builtInMicrophoneUnavailable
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

    private static func microphones() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio, position: .unspecified).devices
    }

    private static func captureDevicesSummary() -> String {
        microphones()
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
