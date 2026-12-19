import CloudKit
import DictationLibrary
import Foundation
import SpeechKit
import SpeakerRecognition

extension TranscriptStyle {
    @MainActor static func stored(in preferences: CloudPreferenceStore) -> Self {
        Self(rawValue: preferences.string(forKey: SharedPreferenceKey.transcriptStyle)) ?? .clean
    }
}

@MainActor
struct AccessTranscriber {
    static let maximumAttempts = 3
    nonisolated private static let chunkBytes = AccessGrant.sampleRate * MemoryLayout<Int16>.size
    private static let serviceMargin: Duration = .seconds(90)

    let access: MumlaAccess
    let voice: @MainActor () async -> OnlyMyVoice?

    func transcribe(wav: Data, languageHints: [String], customVocabulary: [String], style: TranscriptStyle) async throws -> AccessTranscript {
        guard let samples = PCM16WAVHeader.sampleCount(of: wav, sampleRate: AccessGrant.sampleRate), samples > 0 else {
            throw AccessTranscriptionError.unsupportedAudio
        }
        let seconds = (samples + AccessGrant.sampleRate - 1) / AccessGrant.sampleRate
        guard seconds <= AccessGrant.maximumAudioSeconds else { throw AccessTranscriptionError.recordingTooLong }
        let pcm = wav.dropFirst(PCM16WAVHeader.byteCount)
        let voice = samples <= VoiceCheck.maximumSamples ? await self.voice() : nil
        let isTrusted = voice?.profile.isTrusted == true
        defer { access.refreshInBackground() }
        var attempt = 1
        while true {
            let grant = try await access.grant(maximumAudioSeconds: seconds)
            guard grant.audioLimitSamples >= samples else { throw AccessTranscriptionError.notEnoughAllowance }
            do {
                let reply = try await Self.upload(pcm, grant: grant, languages: languageHints, vocabulary: customVocabulary,
                                                  speakers: isTrusted ? .diarize : nil, style: style,
                                                  deadline: .seconds(seconds) + Self.serviceMargin)
                guard let voice, isTrusted else { return AccessTranscript(text: reply.text, voices: nil, unfilteredText: nil) }
                return await Self.filter(reply, pcm: pcm, voice: voice)
            } catch where attempt < Self.maximumAttempts && TranscriptionRecovery.isUndispatched(error) {
                attempt += 1
            }
        }
    }

    @concurrent nonisolated private static func filter(_ reply: AccessStreamReply, pcm: Data, voice: OnlyMyVoice) async -> AccessTranscript {
        let result = await VoiceCheck.filter(pcm16: pcm, phrases: reply.phrases, everyone: reply.text, linesAreSpeakerTurns: true, profile: voice.profile,
                                             store: voice.store, startedAt: voice.startedAt) { stage, failure in
            voice.onFailure(stage, DiagnosticError(failure))
        }
        return AccessTranscript(text: result.text, voices: result.outcome,
                                unfilteredText: result.outcome.path == .filtered ? result.everyone : nil)
    }

    nonisolated private static func upload(
        _ pcm: Data, grant: AccessGrant, languages: [String], vocabulary: [String], speakers: AccessSpeakers?, style: TranscriptStyle,
        deadline: Duration
    ) async throws -> AccessStreamReply {
        try await withThrowingTaskGroup(of: AccessStreamReply.self) { group in
            group.addTask {
                let stream = try await AccessStream.open(grant, languages: languages, vocabulary: vocabulary, speakers: speakers, style: style)
                defer { stream.cancel() }
                for offset in stride(from: pcm.startIndex, to: pcm.endIndex, by: chunkBytes) {
                    try await stream.send(Data(pcm[offset..<min(offset + chunkBytes, pcm.endIndex)]))
                }
                try await stream.finish()
                return try await stream.result
            }
            group.addTask {
                try await Task.sleep(for: deadline)
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }
}

nonisolated enum PCM16WAVHeader {
    static let byteCount = 44

    static func sampleCount(of data: Data, sampleRate: Int) -> Int? {
        guard data.count >= 44 else { return nil }
        let bytes = [UInt8](data.prefix(44))
        func uint32(_ offset: Int) -> Int { Int(bytes[offset]) | Int(bytes[offset + 1]) << 8 | Int(bytes[offset + 2]) << 16 | Int(bytes[offset + 3]) << 24 }
        func uint16(_ offset: Int) -> Int { Int(bytes[offset]) | Int(bytes[offset + 1]) << 8 }
        guard bytes[0..<4] == Array("RIFF".utf8)[...], bytes[8..<12] == Array("WAVE".utf8)[...],
              bytes[12..<16] == Array("fmt ".utf8)[...], uint32(16) == 16, uint16(20) == 1, uint16(22) == 1,
              uint32(24) == sampleRate, uint16(34) == 16, bytes[36..<40] == Array("data".utf8)[...] else { return nil }
        let dataBytes = uint32(40)
        guard dataBytes.isMultiple(of: 2), dataBytes == data.count - 44 else { return nil }
        return dataBytes / 2
    }
}

enum TranscriptionFailureMessage {
    static func text(for error: any Error, allowance: MumlaAccess.State) -> String {
        switch error {
        case let failure as AccessFailure:
            return text(for: failure, allowance: allowance)
        case RealtimeDictationError.connectionFailed(let failure as AccessFailure):
            return text(for: failure, allowance: allowance)
        case let error as DictationLibraryError:
            return error.localizedDescription
        case let error as AudioArchiveError:
            return error.localizedDescription
        case AccessTranscriptionError.recordingTooLong:
            let limit = Duration.seconds(AccessGrant.maximumAudioSeconds).formatted(.units(allowed: [.minutes], width: .wide))
            return String(localized: "Recordings longer than \(limit) can't be transcribed.")
        case AccessTranscriptionError.notEnoughAllowance:
            return String(localized: "Not enough minutes left for this recording.")
        case let error as URLError where [.notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed].contains(error.code):
            return String(localized: "No internet connection.")
        default:
            return String(localized: "Couldn't transcribe. The recording is saved; try again later.")
        }
    }

    private static func text(for failure: AccessFailure, allowance: MumlaAccess.State) -> String {
        switch failure {
        case .allowanceExhausted:
            if case .available(let allowance) = allowance {
                return String(localized: "No minutes left. They reset \(allowance.resetsAt.formatted(.dateTime.month(.wide).day())).")
            }
            return String(localized: "No minutes left this month.")
        case .allowanceBusy:
            return String(localized: "Mumla is already dictating on two of your devices. Try again when one finishes.")
        case .iCloudUnavailable(.noAccount):
            return String(localized: "Sign in to iCloud to dictate.")
        case .iCloudUnavailable:
            return String(localized: "iCloud isn't available right now.")
        case .serviceUnavailable:
            return String(localized: "Can't reach Mumla. Try again in a moment.")
        }
    }
}
