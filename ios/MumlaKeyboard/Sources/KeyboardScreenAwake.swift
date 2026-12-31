import AVFoundation
import QuartzCore

@MainActor
final class KeyboardScreenAwake {
    private var layer: AVSampleBufferDisplayLayer?
    private var playback: Task<Void, Never>?

    isolated deinit { release() }

    func hold(in host: CALayer) {
        if let layer {
            if layer.superlayer !== host { host.addSublayer(layer) }
            return
        }

        let layer = AVSampleBufferDisplayLayer()
        layer.frame = CGRect(x: 0, y: 0, width: 2, height: 2)
        layer.opacity = 0.02
        layer.preventsDisplaySleepDuringVideoPlayback = true
        host.addSublayer(layer)
        self.layer = layer
        playback = Task {
            do {
                try await Self.displayFrames(on: layer.sampleBufferRenderer)
            } catch is CancellationError {
            } catch {
                CrashReporting.capture(message: "Keyboard could not keep the display awake", context: "keyboard_capture", error: error)
            }
        }
    }

    func release() {
        playback?.cancel()
        playback = nil
        layer?.preventsDisplaySleepDuringVideoPlayback = false
        layer?.removeFromSuperlayer()
        layer = nil
    }

    private static func displayFrames(on renderer: AVSampleBufferVideoRenderer) async throws {
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary] as CFDictionary
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, attributes, &buffer)
        guard status == kCVReturnSuccess, let buffer else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        let format = try CMVideoFormatDescription(imageBuffer: buffer)
        let duration = CMTime(value: 1, timescale: 2)
        while !Task.isCancelled {
            if renderer.isReadyForMoreMediaData {
                let timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: CMClock.hostTimeClock.time, decodeTimeStamp: .invalid)
                renderer.enqueue(try CMSampleBuffer(imageBuffer: buffer, formatDescription: format, sampleTiming: timing))
            }
            try await Task.sleep(for: .seconds(duration.seconds))
        }
    }
}
