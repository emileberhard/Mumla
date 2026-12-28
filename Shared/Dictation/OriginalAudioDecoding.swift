import AVFAudio
import Foundation

nonisolated enum AudioArchiveFileType: String, Codable, Sendable {
    case wav
    case caf
}

nonisolated enum OriginalAudioError: LocalizedError {
    case conversionFailed

    var errorDescription: String? {
        switch self {
        case .conversionFailed: String(localized: "The original audio could not be converted.")
        }
    }
}

nonisolated enum OriginalAudio {
    static let batchProviderSampleRate = 16_000

    static func pcm16Format(sampleRate: Int) -> AVAudioFormat? {
        AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(sampleRate), channels: 1, interleaved: true)
    }

    @concurrent
    static func pcm16(from url: URL) async throws -> Data {
        let file = try AVAudioFile(forReading: url)
        guard let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              let format = pcm16Format(sampleRate: batchProviderSampleRate)
        else { throw OriginalAudioError.conversionFailed }
        try file.read(into: input)
        guard let pcm = StreamingAudioConverter(outputFormat: format).convert(input, endOfStream: true)?.pcm16MonoData
        else { throw OriginalAudioError.conversionFailed }
        return pcm
    }

    #if DEBUG
    static func writeWAV(pcm16: Data, to url: URL) throws {
        guard !pcm16.isEmpty, pcm16.count.isMultiple(of: MemoryLayout<Int16>.size),
              let format = pcm16Format(sampleRate: batchProviderSampleRate),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(pcm16.count / MemoryLayout<Int16>.size)),
              let channel = buffer.int16ChannelData
        else { throw OriginalAudioError.conversionFailed }
        buffer.frameLength = buffer.frameCapacity
        pcm16.withUnsafeBytes { UnsafeMutableRawBufferPointer(start: channel[0], count: $0.count).copyMemory(from: $0) }
        try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true).write(from: buffer)
    }
    #endif
}

nonisolated final class StreamingAudioConverter {
    let outputFormat: AVAudioFormat
    private var converter: AVAudioConverter?

    init(outputFormat: AVAudioFormat) {
        self.outputFormat = outputFormat
    }

    func supports(_ inputFormat: AVAudioFormat) -> Bool {
        inputFormat == outputFormat || converter(for: inputFormat) != nil
    }

    func convert(_ buffer: AVAudioPCMBuffer, endOfStream: Bool = false) -> AVAudioPCMBuffer? {
        guard buffer.frameLength > 0 else { return nil }
        if buffer.format == outputFormat { return buffer }
        guard let converter = converter(for: buffer.format) else { return nil }
        let ratio = outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1_024
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return nil }

        nonisolated(unsafe) let input = buffer
        nonisolated(unsafe) var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = endOfStream ? .endOfStream : .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return input
        }
        guard status != .error, output.frameLength > 0 else { return nil }
        return output
    }

    func flush() -> AVAudioPCMBuffer? {
        guard let converter, let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: 8_192) else { return nil }
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            inputStatus.pointee = .endOfStream
            return nil
        }
        guard status != .error, output.frameLength > 0 else { return nil }
        return output
    }

    private func converter(for inputFormat: AVAudioFormat) -> AVAudioConverter? {
        if converter?.inputFormat != inputFormat {
            converter = AVAudioConverter(from: inputFormat, to: outputFormat)
        }
        return converter
    }
}

nonisolated extension AVAudioPCMBuffer {
    var pcm16MonoData: Data? {
        guard format.commonFormat == .pcmFormatInt16, format.channelCount == 1, let channel = int16ChannelData else {
            return nil
        }
        return Data(bytes: channel[0], count: Int(frameLength) * MemoryLayout<Int16>.size)
    }
}

nonisolated final class OriginalAudioReader {
    static let chunkSamples = OriginalAudio.batchProviderSampleRate

    let sampleCount: Int
    private let file: AVAudioFile
    private let converter: StreamingAudioConverter
    private var finished = false

    init(url: URL) throws {
        file = try AVAudioFile(forReading: url)
        guard let format = OriginalAudio.pcm16Format(sampleRate: OriginalAudio.batchProviderSampleRate) else { throw OriginalAudioError.conversionFailed }
        converter = StreamingAudioConverter(outputFormat: format)
        guard converter.supports(file.processingFormat) else { throw OriginalAudioError.conversionFailed }
        sampleCount = Int((Double(file.length) * Double(OriginalAudio.batchProviderSampleRate) / file.processingFormat.sampleRate).rounded(.up))
    }

    func next() throws -> Data? {
        guard !finished else { return nil }
        let frames = AVAudioFrameCount((Double(Self.chunkSamples) * file.processingFormat.sampleRate / Double(OriginalAudio.batchProviderSampleRate)).rounded(.up))
        guard let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames) else { throw OriginalAudioError.conversionFailed }
        try file.read(into: input, frameCount: frames)
        if input.frameLength == 0 {
            finished = true
            return converter.flush()?.pcm16MonoData
        }
        let atEnd = file.framePosition >= file.length
        if atEnd { finished = true }
        guard let converted = converter.convert(input, endOfStream: atEnd) else { return Data() }
        return converted.pcm16MonoData ?? Data()
    }
}
