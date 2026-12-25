import AVFAudio
import DictationLibrary
import Foundation
import os

nonisolated final class OriginalAudioWriter: Sendable {
    static let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!

    private struct State {
        let converter = StreamingAudioConverter(outputFormat: OriginalAudioWriter.format)
        var isFinished = false
    }

    private let capture: DictationCaptureWriter
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    init(_ capture: DictationCaptureWriter) throws {
        self.capture = capture
        try capture.configure(format: Self.format)
    }

    static func encode(contentsOf source: URL) async throws -> URL {
        let file = try AVAudioFile(forReading: source)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw OriginalAudioError.conversionFailed
        }
        try file.read(into: buffer)
        let id = UUID()
        let writer = try OriginalAudioWriter(DictationCaptureWriter.detached(
            id: id, plan: .local(languages: [], dictionary: [], style: .clean), source: UnifiedDictationLibrary.source, expectedAccount: nil,
            folder: FileManager.default.temporaryDirectory.appending(path: id.uuidString, directoryHint: .isDirectory),
            capacityBytes: DictationInbox.capacityBytes
        ))
        writer.write(buffer)
        return try await writer.finish()
    }

    func write(_ buffer: AVAudioPCMBuffer) {
        state.withLockUnchecked { state in
            guard !state.isFinished, let converted = state.converter.convert(buffer) else { return }
            capture.append(converted)
        }
    }

    func finish() async throws -> URL {
        state.withLockUnchecked { state in
            guard !state.isFinished else { return }
            state.isFinished = true
            if let tail = state.converter.flush() { capture.append(tail) }
        }
        do {
            _ = try await capture.finish()
        } catch let incomplete as IncompleteLibraryCapture {
            guard FileManager.default.fileExists(atPath: capture.originalURL.path) else { throw incomplete }
        }
        return capture.originalURL
    }
}

nonisolated extension DictationPlan {
    static func local(languages: [String], dictionary: [String], style: TranscriptStyle) throws -> DictationPlan {
        DictationPlan(unverifiedProfile: DictationProfile(languages: languages, dictionary: dictionary), context: .prose,
                      capabilities: try UnifiedDictationLibrary.capabilities(style: style))
    }
}
