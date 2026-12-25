import Foundation
import SpeakerRecognition
import SpeechKit

nonisolated struct DictationRequest: Codable, Equatable, Sendable {
    let languages: [String]
    let vocabulary: [String]
    let style: TranscriptStyle
}

nonisolated protocol DictationGrants: Sendable {
    func grant(maximumAudioSeconds: Int) async throws -> AccessGrant
}

nonisolated enum DictationDisposition: String, Codable, Sendable {
    case complete
    case canceled
    case neverDispatched
    case uncertainDispatch
}

nonisolated struct DictationOutcome: Sendable {
    let disposition: DictationDisposition
    let transcript: AccessTranscript?
    let model: String
    let failure: (any Error)?
    let fallbackReason: String?
    let timing: DictationTiming?
    let uncertainDispatches: Int

    var text: String? { transcript?.text }

    fileprivate static func complete(_ transcript: AccessTranscript?, model: String, fallbackReason: String? = nil,
                                     timing: DictationTiming? = nil) -> Self {
        Self(disposition: .complete, transcript: transcript, model: model, failure: nil, fallbackReason: fallbackReason, timing: timing,
             uncertainDispatches: 0)
    }

    fileprivate static func canceled(model: String) -> Self {
        Self(disposition: .canceled, transcript: nil, model: model, failure: CancellationError(), fallbackReason: nil, timing: nil,
             uncertainDispatches: 0)
    }

    fileprivate static func failed(_ error: any Error, model: String, uncertainDispatches: Int = 0, fallbackReason: String? = nil,
                                   timing: DictationTiming? = nil) -> Self {
        Self(disposition: uncertainDispatches > 0 ? .uncertainDispatch : .neverDispatched, transcript: nil, model: model, failure: error,
             fallbackReason: fallbackReason, timing: timing, uncertainDispatches: uncertainDispatches)
    }
}

nonisolated final class GrantedDictation: Sendable {
    static let maximumBatchAttempts = 3
    private static let serviceMargin: Duration = .seconds(90)

    let id: UUID
    let grant: Task<AccessGrant, any Error>
    private let request: DictationRequest
    private let grants: any DictationGrants
    private let voice: OnlyMyVoice?
    private let session: GrantedRealtimeTranscriptionSession?
    private let realtime: RealtimeDictation

    static func requestGrant(from grants: any DictationGrants) -> Task<AccessGrant, any Error> {
        Task { try await grants.grant(maximumAudioSeconds: AccessGrant.maximumAudioSeconds) }
    }

    static func live(id: UUID, request: DictationRequest, grants: any DictationGrants, grant: Task<AccessGrant, any Error>, voice: OnlyMyVoice?,
                     onAudioLimitReached: @escaping @Sendable () -> Void) -> GrantedDictation {
        let session = GrantedRealtimeTranscriptionSession(grant: grant, languageHints: request.languages, customVocabulary: request.vocabulary,
                                                          style: request.style, voice: voice, onAudioLimitReached: onAudioLimitReached)
        return GrantedDictation(id: id, request: request, grants: grants, voice: voice, grant: grant, session: session,
                                realtime: RealtimeDictation(session: session))
    }

    init(id: UUID, request: DictationRequest, grants: any DictationGrants, voice: OnlyMyVoice?, grant: Task<AccessGrant, any Error>,
         session: GrantedRealtimeTranscriptionSession?, realtime: RealtimeDictation) {
        self.id = id
        self.request = request
        self.grants = grants
        self.voice = voice
        self.grant = grant
        self.session = session
        self.realtime = realtime
    }

    var sampleRate: Int { realtime.sampleRate }

    func append(_ pcm16: Data) {
        realtime.append(pcm16)
    }

    func finish(original: @escaping @Sendable () async throws -> URL) async -> DictationOutcome {
        let completion = await RealtimeDictationCompletion.finish(realtime)
        let timing = await session?.timing
        let model = TranscriptionProviderType.dictation.libraryModelID
        guard let failure = completion.error else {
            var transcript: AccessTranscript?
            if let text = completion.text {
                transcript = AccessTranscript(text: text, voices: await session?.voices, unfilteredText: await session?.unfilteredText)
            }
            return .complete(transcript, model: model, fallbackReason: completion.fallbackReason, timing: timing)
        }
        guard !AccessStreamFailure.isCancellation(failure) else { return .canceled(model: model) }
        let uncertain = timing?.streamOpenedAt != nil && !AccessStreamFailure.isUndispatched(failure) ? 1 : 0
        if AccessFailure(in: failure)?.refusesDictation == true {
            return .failed(failure, model: model, uncertainDispatches: uncertain, fallbackReason: completion.fallbackReason, timing: timing)
        }
        let url: URL
        do { url = try await original() } catch {
            return .failed(failure, model: model, uncertainDispatches: uncertain, fallbackReason: completion.fallbackReason, timing: timing)
        }
        let resent = await Self.transcribe(original: url, request: request, grants: grants, voice: voice)
        return DictationOutcome(disposition: resent.disposition == .neverDispatched && uncertain > 0 ? .uncertainDispatch : resent.disposition,
                                transcript: resent.transcript, model: resent.model, failure: resent.failure,
                                fallbackReason: completion.fallbackReason, timing: timing,
                                uncertainDispatches: resent.disposition == .complete ? 0 : uncertain + resent.uncertainDispatches)
    }

    func cancel() async {
        grant.cancel()
        await realtime.cancel()
    }

    @concurrent static func transcribe(original url: URL, request: DictationRequest, grants: any DictationGrants,
                                       voice: OnlyMyVoice?) async -> DictationOutcome {
        let model = TranscriptionProviderType.dictation.batchResultModelID
        let samples: Int
        do {
            samples = try OriginalAudioReader(url: url).sampleCount
            guard samples > 0 else { throw AccessTranscriptionError.unsupportedAudio }
        } catch {
            return .failed(error, model: model)
        }
        let seconds = (samples + AccessGrant.sampleRate - 1) / AccessGrant.sampleRate
        guard seconds <= AccessGrant.maximumAudioSeconds else { return .failed(AccessTranscriptionError.recordingTooLong, model: model) }
        let filtering = voice?.profile.isTrusted == true && samples <= VoiceCheck.maximumSamples ? voice : nil
        var attempt = 1
        while true {
            var uploading = false
            do {
                let grant = try await grants.grant(maximumAudioSeconds: seconds)
                guard grant.audioLimitSamples >= samples else { throw AccessTranscriptionError.notEnoughAllowance }
                let stream = try await AccessStream.open(grant, languages: request.languages, vocabulary: request.vocabulary,
                                                         speakers: filtering == nil ? nil : .diarize, style: request.style)
                uploading = true
                let upload = try await Self.upload(url, to: stream, keepingPCM: filtering != nil, deadline: .seconds(seconds) + serviceMargin)
                let transcript = if let filtering, let pcm = upload.pcm {
                    await Self.filter(upload.reply, pcm: pcm, voice: filtering)
                } else {
                    AccessTranscript(text: upload.reply.text, voices: nil, unfilteredText: nil)
                }
                let pasteable = RealtimeDictationText.pasteable(transcript.text)
                return .complete(pasteable.map { AccessTranscript(text: $0, voices: transcript.voices, unfilteredText: transcript.unfilteredText) },
                                 model: model)
            } catch is CancellationError {
                return .canceled(model: model)
            } catch {
                let undispatched = AccessStreamFailure.isUndispatched(error)
                if undispatched, attempt < maximumBatchAttempts {
                    attempt += 1
                    continue
                }
                return .failed(error, model: model, uncertainDispatches: uploading && !undispatched ? 1 : 0)
            }
        }
    }

    private struct BatchUpload: Sendable {
        let reply: AccessStreamReply
        let pcm: Data?
    }

    @concurrent private static func upload(_ url: URL, to stream: AccessStream, keepingPCM: Bool, deadline: Duration) async throws -> BatchUpload {
        defer { stream.cancel() }
        return try await withThrowingTaskGroup(of: BatchUpload.self) { group in
            group.addTask {
                let reader = try OriginalAudioReader(url: url)
                var kept = keepingPCM ? Data() : nil
                while let chunk = try reader.next() {
                    guard !chunk.isEmpty else { continue }
                    kept?.append(chunk)
                    try await stream.send(chunk)
                }
                try await stream.finish()
                return BatchUpload(reply: try await stream.result, pcm: kept)
            }
            group.addTask {
                try await Task.sleep(for: deadline)
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    @concurrent private static func filter(_ reply: AccessStreamReply, pcm: Data, voice: OnlyMyVoice) async -> AccessTranscript {
        let result = await VoiceCheck.filter(pcm16: pcm, phrases: reply.phrases, everyone: reply.text, linesAreSpeakerTurns: true, profile: voice.profile,
                                             store: voice.store, startedAt: voice.startedAt) { stage, failure in
            voice.onFailure(stage, DiagnosticError(failure))
        }
        return AccessTranscript(text: result.text, voices: result.outcome,
                                unfilteredText: result.outcome.path == .filtered ? result.everyone : nil)
    }
}
