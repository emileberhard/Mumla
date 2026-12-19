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

    var text: String? { transcript?.text }

    fileprivate static func failed(_ disposition: DictationDisposition, _ error: any Error, model: String, fallbackReason: String? = nil,
                                   timing: DictationTiming? = nil) -> Self {
        Self(disposition: disposition, transcript: nil, model: model, failure: error, fallbackReason: fallbackReason, timing: timing)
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
        let realtimeModel = TranscriptionProviderType.dictation.libraryModelID
        if let text = completion.text {
            let transcript = AccessTranscript(text: text, voices: await session?.voices, unfilteredText: await session?.unfilteredText)
            return DictationOutcome(disposition: .complete, transcript: transcript, model: realtimeModel, failure: nil, fallbackReason: nil, timing: timing)
        }
        guard let error = completion.error else {
            return DictationOutcome(disposition: .complete, transcript: nil, model: realtimeModel, failure: nil,
                                    fallbackReason: completion.fallbackReason, timing: timing)
        }
        switch TranscriptionRecovery(after: error) {
        case .canceled:
            return .failed(.canceled, error, model: realtimeModel, fallbackReason: completion.fallbackReason, timing: timing)
        case .refused:
            return .failed(.neverDispatched, error, model: realtimeModel, fallbackReason: completion.fallbackReason, timing: timing)
        case .keepForRetry:
            return .failed(.uncertainDispatch, error, model: realtimeModel, fallbackReason: completion.fallbackReason, timing: timing)
        case .resendArchived:
            let batch: DictationOutcome
            do {
                batch = await Self.transcribe(original: try await original(), request: request, grants: grants, voice: voice)
            } catch {
                return .failed(.neverDispatched, error, model: realtimeModel, fallbackReason: completion.fallbackReason, timing: timing)
            }
            return DictationOutcome(disposition: batch.disposition, transcript: batch.transcript, model: batch.model, failure: batch.failure,
                                    fallbackReason: completion.fallbackReason, timing: timing)
        }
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
            return .failed(.neverDispatched, error, model: model)
        }
        let seconds = (samples + AccessGrant.sampleRate - 1) / AccessGrant.sampleRate
        guard seconds <= AccessGrant.maximumAudioSeconds else { return .failed(.neverDispatched, AccessTranscriptionError.recordingTooLong, model: model) }
        let filtering = voice?.profile.isTrusted == true && samples <= VoiceCheck.maximumSamples ? voice : nil
        var attempt = 1
        while true {
            do {
                let grant = try await grants.grant(maximumAudioSeconds: seconds)
                guard grant.audioLimitSamples >= samples else { throw AccessTranscriptionError.notEnoughAllowance }
                let upload = try await Self.upload(url, grant: grant, request: request, speakers: filtering == nil ? nil : .diarize,
                                                   keepingPCM: filtering != nil, deadline: .seconds(seconds) + serviceMargin)
                let transcript = if let filtering, let pcm = upload.pcm {
                    await Self.filter(upload.reply, pcm: pcm, voice: filtering)
                } else {
                    AccessTranscript(text: upload.reply.text, voices: nil, unfilteredText: nil)
                }
                let pasteable = RealtimeDictationText.pasteable(transcript.text)
                return DictationOutcome(disposition: .complete,
                                        transcript: pasteable.map { AccessTranscript(text: $0, voices: transcript.voices, unfilteredText: transcript.unfilteredText) },
                                        model: model, failure: nil, fallbackReason: nil, timing: nil)
            } catch let failure as BatchUploadFailure {
                guard attempt < maximumBatchAttempts, TranscriptionRecovery.isUndispatched(failure.cause) else {
                    let disposition: DictationDisposition = failure.cause is CancellationError ? .canceled
                        : TranscriptionRecovery.isUndispatched(failure.cause) ? .neverDispatched : .uncertainDispatch
                    return .failed(disposition, failure.cause, model: model)
                }
                attempt += 1
            } catch {
                return .failed(error is CancellationError ? .canceled : .neverDispatched, error, model: model)
            }
        }
    }

    private struct BatchUpload: Sendable {
        let reply: AccessStreamReply
        let pcm: Data?
    }

    private struct BatchUploadFailure: Error {
        let cause: any Error
    }

    @concurrent private static func upload(_ url: URL, grant: AccessGrant, request: DictationRequest, speakers: AccessSpeakers?,
                                           keepingPCM: Bool, deadline: Duration) async throws -> BatchUpload {
        let stream = try await AccessStream.open(grant, languages: request.languages, vocabulary: request.vocabulary, speakers: speakers, style: request.style)
        defer { stream.cancel() }
        do {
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
        } catch {
            throw BatchUploadFailure(cause: error)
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
