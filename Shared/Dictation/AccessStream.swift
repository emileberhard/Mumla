import DictationLibrary
import Foundation
import SpeechKit
import SpeakerRecognition

nonisolated enum AccessTranscriptionError: Error, Equatable {
    case recordingTooLong
    case notEnoughAllowance
    case unsupportedAudio
}

nonisolated enum TranscriptionRecovery: Equatable {
    case resendArchived
    case refused(AccessFailure)
    case keepForRetry
    case canceled

    init(after error: any Error) {
        switch error {
        case is CancellationError:
            self = .canceled
        case is RealtimeDictationNotStarted:
            self = .resendArchived
        case let failure as AccessFailure:
            self = .refused(failure)
        case RealtimeDictationError.connectionFailed(let underlying):
            self = (underlying as? AccessFailure).map(Self.refused) ?? (underlying is CancellationError ? .canceled : .resendArchived)
        case RealtimeDictationError.streamFailed(let underlying):
            self = Self.isUndispatched(underlying) ? .resendArchived : .keepForRetry
        default:
            self = Self.isUndispatched(error) ? .resendArchived : .keepForRetry
        }
    }

    static func isUndispatched(_ error: any Error) -> Bool {
        guard case AccessStreamFailure.refused(let status, _) = error else { return false }
        return status == 401 || status == 503
    }
}

nonisolated enum AccessStreamFailure: Error, Equatable, StructuredDiagnosticError {
    case refused(status: Int, dictationID: String? = nil)
    case invalidReply

    static func isUndispatched(_ error: any Error) -> Bool {
        switch error {
        case RealtimeDictationError.streamFailed(let underlying), RealtimeDictationError.commitFailed(let underlying): isUndispatched(underlying)
        case AccessStreamFailure.refused(let status, _): status == 401 || status == 503
        default: false
        }
    }

    static func isCancellation(_ error: any Error) -> Bool {
        switch error {
        case is CancellationError, RealtimeDictationError.connectionFailed(is CancellationError): true
        default: false
        }
    }

    var diagnosticCode: Int? {
        guard case .refused(let status, _) = self else { return nil }
        return status
    }

    var diagnosticReference: String? {
        guard case .refused(_, let dictationID) = self else { return nil }
        return dictationID
    }

    var diagnosticKind: String {
        switch self {
        case .refused: "refused"
        case .invalidReply: "invalid_reply"
        }
    }
}

nonisolated struct AccessStreamReply: Equatable, Sendable {
    let text: String
    let dictationID: String?
    let phrases: [SpeakerPhrase]?
}

nonisolated enum AccessSpeakers: String, Encodable, Sendable {
    case onRequest
    case diarize
}

nonisolated enum TranscriptStyle: String, Codable, Sendable {
    case clean
    case verbatim

    init(plan: DictationPlan?, fallback: Self) {
        self = plan.flatMap { $0.providerOptions["transcribeStyle"] }.flatMap(Self.init(rawValue:)) ?? fallback
    }
}

nonisolated final class AccessStream: Sendable {
    static let vocabularyBudgetBytes = 128 * 1024
    private static let transport = AccessWire.makeTransport()

    private let socket: URLSessionWebSocketTask
    private let reply: Task<AccessStreamReply, any Error>

    private init(socket: URLSessionWebSocketTask) {
        self.socket = socket
        reply = Task { try await Self.awaitReply(on: socket) }
    }

    static func open(_ grant: AccessGrant, languages: [String], vocabulary: [String], speakers: AccessSpeakers?,
                     style: TranscriptStyle) async throws -> AccessStream {
        var components = URLComponents(url: grant.origin.appending(path: "/v1/dictations/stream"), resolvingAgainstBaseURL: false)
        components?.scheme = grant.origin.scheme == "http" ? "ws" : "wss"
        guard let url = components?.url else { throw AccessFailure.serviceUnavailable }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(grant.token)", forHTTPHeaderField: "Authorization")
        request.setValue(AccessWire.platform, forHTTPHeaderField: AccessWire.platformHeader)
        let socket = transport.webSocketTask(with: request)
        socket.delegate = RejectRedirects.shared
        socket.resume()
        let stream = AccessStream(socket: socket)
        do {
            let start = try JSONEncoder().encode(Start(languages: languages, vocabulary: leadingTerms(of: vocabulary), speakers: speakers, style: style))
            try await stream.deliver(.string(String(decoding: start, as: UTF8.self)))
        } catch {
            stream.cancel()
            throw error
        }
        return stream
    }

    static func leadingTerms(of vocabulary: [String]) -> [String] {
        let encoder = JSONEncoder()
        var remaining = vocabularyBudgetBytes - 1
        return Array(vocabulary.prefix { term in
            remaining -= ((try? encoder.encode(term).count) ?? remaining) + 1
            return remaining >= 0
        })
    }

    func send(_ audio: Data) async throws {
        try await deliver(.data(audio))
    }

    func finish() async throws {
        try await deliver(.string(#"{"type":"finish"}"#))
    }

    func requestVoices() async throws {
        try await deliver(.string(#"{"type":"voices"}"#))
    }

    var voices: AccessStreamReply? {
        get async throws {
            _ = try await result
            return try await withTaskCancellationHandler {
                switch try await Self.receiveReply(on: socket) {
                case .unavailable: nil
                case .reply(let reply) where reply.phrases != nil: reply
                case .reply: throw AccessStreamFailure.invalidReply
                }
            } onCancel: { cancel() }
        }
    }

    var result: AccessStreamReply {
        get async throws {
            try await withTaskCancellationHandler { try await reply.value } onCancel: { cancel() }
        }
    }

    func cancel() {
        reply.cancel()
        socket.cancel(with: .normalClosure, reason: nil)
    }

    private func deliver(_ message: URLSessionWebSocketTask.Message) async throws {
        do {
            try await withTaskCancellationHandler { try await socket.send(message) } onCancel: { cancel() }
        } catch {
            try Task.checkCancellation()
            if case .failure(let reported) = await reply.result { throw reported }
            throw Self.failure(error, on: socket)
        }
    }

    private static func awaitReply(on socket: URLSessionWebSocketTask) async throws -> AccessStreamReply {
        guard case .reply(let reply) = try await receiveReply(on: socket) else { throw AccessStreamFailure.invalidReply }
        return reply
    }

    enum Received: Equatable {
        case reply(AccessStreamReply)
        case unavailable
    }

    private static func receiveReply(on socket: URLSessionWebSocketTask) async throws -> Received {
        let message: URLSessionWebSocketTask.Message
        do { message = try await socket.receive() } catch { throw failure(error, on: socket) }
        guard case .string(let text) = message else { throw AccessStreamFailure.invalidReply }
        return try parse(text)
    }

    static func parse(_ text: String) throws -> Received {
        guard let reply = try? JSONDecoder().decode(Reply.self, from: Data(text.utf8)) else { throw AccessStreamFailure.invalidReply }
        switch (reply.type, reply.text, reply.status) {
        case ("result", let text?, _): return .reply(AccessStreamReply(text: text, dictationID: reply.id, phrases: nil))
        case ("voices", let text?, _) where reply.phrases != nil:
            return .reply(AccessStreamReply(text: text, dictationID: reply.id, phrases: reply.phrases?.map(\.value)))
        case ("voices_unavailable", _, _): return .unavailable
        case ("error", _, let status?): throw AccessStreamFailure.refused(status: status, dictationID: reply.id)
        default: throw AccessStreamFailure.invalidReply
        }
    }

    private static func failure(_ error: any Error, on socket: URLSessionWebSocketTask) -> any Error {
        guard let response = socket.response as? HTTPURLResponse, response.statusCode != 101 else { return error }
        return AccessStreamFailure.refused(status: response.statusCode)
    }

    private struct Start: Encodable {
        let type = "start"
        let languages: [String]
        let vocabulary: [String]
        let speakers: AccessSpeakers?
        let style: TranscriptStyle
    }

    private struct Reply: Decodable {
        let type: String
        let text: String?
        let status: Int?
        let id: String?
        let phrases: [Phrase]?

        struct Phrase: Decodable {
            let speaker: Int
            let text: String
            let words: [[Int]]

            var value: SpeakerPhrase {
                SpeakerPhrase(speaker: speaker, text: text, words: words.compactMap { word in
                    guard word.count == 2, word[0] >= 0, word[1] > 0,
                          word[0] <= Int.max - word[1] else { return nil }
                    return Duration.milliseconds(word[0]) ..< Duration.milliseconds(word[0] + word[1])
                })
            }
        }
    }
}

actor GrantedRealtimeTranscriptionSession: RealtimeTranscriptionSession {
    nonisolated let sampleRate = AccessGrant.sampleRate
    nonisolated var finalizationTimeout: Duration { .seconds(15) }

    private let grant: Task<AccessGrant, any Error>
    private let languageHints: [String]
    private let customVocabulary: [String]
    private let style: TranscriptStyle
    private let onAudioLimitReached: @Sendable () -> Void
    private let voice: OnlyMyVoice?
    private let voiceCheck: VoiceCheck?
    private var voiceSamples = 0
    private var stream: AccessStream?
    private var continuation: AsyncThrowingStream<RealtimeTranscriptionEvent, any Error>.Continuation?
    private var outcome: Task<Void, Never>?
    private var budget = AudioSampleBudget(samples: 0)
    private var reportedLimit = false
    private var isDisconnected = false
    private var isDelivered = false
    private(set) var timing = DictationTiming(captureStartedAt: .now)
    private(set) var voices: VoiceFilterOutcome?
    private(set) var unfilteredText: String?

    init(grant: Task<AccessGrant, any Error>, languageHints: [String], customVocabulary: [String], style: TranscriptStyle,
         voice: OnlyMyVoice?, onAudioLimitReached: @escaping @Sendable () -> Void) {
        self.grant = grant
        self.languageHints = languageHints
        self.customVocabulary = customVocabulary
        self.style = style
        self.voice = voice
        self.onAudioLimitReached = onAudioLimitReached
        do {
            voiceCheck = try voice.map { voice in
                try VoiceCheck(profile: voice.profile, store: voice.store, startedAt: voice.startedAt) { stage, failure in
                    voice.onFailure(stage, DiagnosticError(failure))
                }
            }
        } catch {
            voiceCheck = nil
            voices = .failed
            voice?.onFailure(.filter, DiagnosticError(error))
        }
    }

    func connectTranscription() async throws -> AsyncThrowingStream<RealtimeTranscriptionEvent, any Error> {
        let grant = try await grant.value
        guard !isDisconnected else { throw CancellationError() }
        let stream = try await AccessStream.open(grant, languages: languageHints, vocabulary: customVocabulary, speakers: voice?.speakers,
                                                style: style)
        guard !isDisconnected, !Task.isCancelled else {
            stream.cancel()
            throw CancellationError()
        }
        self.stream = stream
        timing.streamOpenedAt = .now
        budget = AudioSampleBudget(samples: grant.audioLimitSamples)
        let events = AsyncThrowingStream<RealtimeTranscriptionEvent, any Error>.makeStream(bufferingPolicy: .bufferingOldest(2))
        continuation = events.continuation
        outcome = Task { [weak self] in
            do {
                let reply = try await stream.result
                await self?.complete(reply)
            } catch {
                await self?.fail(error)
            }
        }
        return events.stream
    }

    func sendAudioChunk(_ audioData: Data) async throws {
        guard let stream, !isDisconnected else { throw CancellationError() }
        let chunk = budget.admit(audioData)
        if !chunk.isEmpty {
            voiceCheck?.append(chunk)
            voiceSamples += chunk.count / 2
            try await stream.send(chunk)
        }
        if budget.isSpent { reportLimit() }
    }

    func requestCommit() async throws {
        guard let stream, !isDisconnected else { throw CancellationError() }
        try await stream.finish()
        timing.finishSentAt = .now
        await voiceCheck?.finish { _ in
            try await stream.requestVoices()
            guard let phrases = try await stream.voices?.phrases else { throw VoiceFilterError.voicesUnavailable }
            return phrases
        }
    }

    func disconnect() async {
        isDisconnected = true
        grant.cancel()
        outcome?.cancel()
        outcome = nil
        await voiceCheck?.cancel()
        continuation?.finish()
        continuation = nil
        stream?.cancel()
        stream = nil
    }

    private func complete(_ reply: AccessStreamReply) async {
        guard !isDisconnected, !isDelivered else { return }
        timing.resultReceivedAt = .now
        timing.serviceDictationID = reply.dictationID
        var text = reply.text
        if let voiceCheck {
            do {
                let result = try await voiceCheck.resolve(everyone: reply.text, linesAreSpeakerTurns: true,
                                                         waitingUpTo: AccessVoiceCheck.waitBudget(forSamples: voiceSamples))
                text = result.text
                voices = voice?.speakers == nil ? nil : result.outcome
                unfilteredText = result.outcome.path == .filtered ? result.everyone : nil
                timing.labelledReplyTime = result.labelledReplyTime
                timing.labelRequest = result.labelRequest
            } catch is CancellationError {
                guard !isDisconnected else { return }
            } catch {
                voices = .failed
                voice?.onFailure(.filter, DiagnosticError(error))
            }
        } else if voices == nil {
            voices = voice?.speakers == nil ? nil : .undecided
        }
        guard !isDisconnected else { return }
        isDelivered = true
        continuation?.yield(.committedTranscript(text))
        continuation?.yield(.finalizationCompleted)
    }

    private func fail(_ error: any Error) async {
        guard !isDisconnected else { return }
        await voiceCheck?.cancel()
        if case AccessStreamFailure.refused(_, let dictationID?) = error {
            timing.resultReceivedAt = .now
            timing.serviceDictationID = dictationID
        }
        continuation?.finish(throwing: error)
    }

    private func reportLimit() {
        guard !reportedLimit else { return }
        reportedLimit = true
        onAudioLimitReached()
    }
}

nonisolated enum AccessVoiceCheck {
    static func waitBudget(forSamples samples: Int) -> Duration {
        min(.seconds(6), .seconds(4) + .milliseconds(samples * 5 / AccessGrant.sampleRate))
    }
}

nonisolated struct AudioSampleBudget: Equatable {
    private(set) var remainingBytes: Int

    init(samples: Int) {
        remainingBytes = max(0, samples) * MemoryLayout<Int16>.size
    }

    var isSpent: Bool { remainingBytes == 0 }

    mutating func admit(_ audio: Data) -> Data {
        let chunk = Data(audio.prefix(remainingBytes))
        remainingBytes -= chunk.count
        return chunk
    }
}

nonisolated struct AccessTranscript: Sendable {
    let text: String
    let voices: VoiceFilterOutcome?
    let unfilteredText: String?
}
