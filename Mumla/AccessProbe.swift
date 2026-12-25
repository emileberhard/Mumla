import SpeakerRecognition
#if DEBUG
import CloudKit
import Foundation
import os
import SpeechKit
import Synchronization

@MainActor
enum AccessProbe {
    private struct Receipt: Encodable {
        var origin = ""
        var stage = ""
        var cloudKitError: Int?
        var health: Health?
        var freshProof: Rejection?
        var enrolledNatively = false
        var replayedProof: Rejection?
        var forgedProof: Rejection?
        var transcribeAgain: Transcription?
        var grantedRealtime: Transcription?
        var grantedBatch: Transcription?
        var voicesOnRequest: Voices?
        var voicesDiarized: Voices?
        var voicesAtSpeakerTurn: Voices?
        var pacedCompletion: Transcription?
        var concurrentGrants: Concurrency?
        var boundedCompletion: Transcription?
        var pacedCancellation: Cancellation?
        var proofLifetime: ProofLifetime?
        var failure: String?
        var passed = false

        var allPassed: Bool {
            if let proofLifetime { return health?.ready == true && proofLifetime.expired?.rejectedAsIdentity == true }
            return health?.ready == true && enrolledNatively && freshProof?.status == 201
                && replayedProof != nil && forgedProof?.rejectedAsIdentity == true
                && transcribeAgain?.passed == true && grantedRealtime?.passed == true && grantedBatch?.passed == true
                && voicesOnRequest?.passed == true && voicesOnRequest?.request == "watcher"
                && voicesDiarized?.passed == true && voicesAtSpeakerTurn?.passed == true && voicesAtSpeakerTurn?.request == "transcript"
                && pacedCompletion?.passed == true && pacedCompletion?.reachedBound == false
                && concurrentGrants?.passed == true
                && boundedCompletion?.passed == true && boundedCompletion?.reachedBound == true && pacedCancellation?.passed == true
        }
    }

    private struct Health: Codable { let version: String; let commit: String; let ready: Bool }
    private struct Rejection: Encodable { let status: Int; let code: String?; var rejectedAsIdentity: Bool { status == 401 && code == "invalid_identity" } }
    private struct Transcription: Encodable { let audioSeconds: Double; let streamedSeconds: Double; let finishToFinalMilliseconds: Int; let characters: Int; let anchors: Int; var reachedBound = false; var passed: Bool { anchors >= 2 } }
    private struct ProofLifetime: Encodable { var acceptedAtMinutes: [Int] = []; var expiredAtMinutes: Int?; var expired: Rejection? }
    private struct Concurrency: Encodable {
        let expectedSeconds: Int; let secondSeconds: Int; let thirdRefusedAsBusy: Bool; let inFlight: InFlight
        var passed: Bool {
            secondSeconds == expectedSeconds && thirdRefusedAsBusy
                && inFlight.inFlightSeconds == Double(expectedSeconds + secondSeconds)
        }
    }
    private struct Cancellation: Encodable { let streamedSeconds: Double; let chargedSeconds: Double; let afterSettlement: InFlight; var passed: Bool { chargedSeconds > 0 && afterSettlement.inFlightSeconds == 0 } }
    private struct InFlight: Codable { let inFlightSeconds: Double }
    private struct Voices: Encodable {
        let path: String?; let labels: Int; let dropped: Int; let keptUser: Bool; let droppedOther: Bool; let keptEveryone: Bool; let failures: [String]
        let request: String?; let brokeLine: Bool
        var passed: Bool { path == "filtered" && labels >= 2 && dropped >= 1 && keptUser && droppedOther && keptEveryone && failures.isEmpty }

        init(text: String, outcome: VoiceFilterOutcome?, unfilteredText: String?, failures: [String], other: String, request: VoiceLabelRequest?) {
            let delivered = text.lowercased(), everyone = unfilteredText?.lowercased() ?? ""
            self.request = request?.rawValue
            brokeLine = (unfilteredText ?? text).contains(where: \.isNewline)
            path = outcome?.path.rawValue
            labels = outcome?.labelCount ?? 0
            dropped = outcome?.droppedCount ?? 0
            keptUser = ["coffee", "bakery"].allSatisfy(delivered.contains)
            droppedOther = !delivered.contains(other)
            keptEveryone = everyone.contains(other) && everyone.contains("coffee")
            self.failures = failures
        }
    }
    private struct InFlightEnvelope: Decodable { let allowance: InFlight }
    private nonisolated struct ProbeGrants: DictationGrants {
        let access: MumlaAccess

        func grant(maximumAudioSeconds: Int) async throws -> AccessGrant {
            try await access.grant(maximumAudioSeconds: maximumAudioSeconds)
        }
    }

    private static let languages = ["en", "sv"]
    private static let vocabulary = (1...10_001).map { "T\($0)" }
    private static let pacedSeconds = ProcessInfo.processInfo.environment["MUMLA_ACCESS_PROBE_PACED_SECONDS"].flatMap(Int.init) ?? 150
    private static let speakerTurnAttempts = 3
    private static let boundedGrantSeconds = 10
    private static let canceledAfterSeconds = 20

    static func runAndExit() -> Never {
        Task {
            var receipt = Receipt()
            do {
                try await run(&receipt)
            } catch {
                receipt.failure = describe(error)
            }
            receipt.passed = receipt.failure == nil && receipt.allPassed
            let path = ProcessInfo.processInfo.environment["MUMLA_ACCESS_PROBE_RECEIPT"] ?? "/tmp/mumla-access-probe.json"
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try? encoder.encode(receipt).write(to: URL(fileURLWithPath: path), options: .atomic)
            exit(receipt.passed ? 0 : 1)
        }
        dispatchMain()
    }

    private static func run(_ receipt: inout Receipt) async throws {
        guard let configuration = AccessConfiguration.main(),
              let fixture = ProcessInfo.processInfo.environment["MUMLA_ACCESS_PROBE_FIXTURE"].map(URL.init(fileURLWithPath:))
        else { throw AccessFailure.serviceUnavailable }
        receipt.origin = configuration.origin.absoluteString
        let transport = AccessWire.makeTransport()
        let (healthData, _) = try await transport.data(from: configuration.origin.appending(path: "healthz"))
        receipt.health = try JSONDecoder().decode(Health.self, from: healthData)
        if let minutes = ProcessInfo.processInfo.environment["MUMLA_ACCESS_PROBE_PROOF_LIFETIME_MINUTES"].flatMap(Int.init) {
            receipt.stage = "proof-lifetime"
            receipt.proofLifetime = try await proofLifetime(configuration, transport: transport, maximumMinutes: minutes)
            return
        }

        let store = ProbeSessionStore()
        guard let client = AccessClient.live(store: store) else { throw AccessFailure.serviceUnavailable }
        do {
            try await exercise(client, store: store, configuration: configuration, fixture: fixture, transport: transport, receipt: &receipt)
        } catch {
            await client.endSession()
            throw error
        }
        await client.endSession()
    }

    private static func exercise(
        _ client: AccessClient, store: ProbeSessionStore, configuration: AccessConfiguration,
        fixture: URL, transport: URLSession, receipt: inout Receipt
    ) async throws {
        receipt.stage = "cloudkit-proof"
        let identity = CloudKitAccessIdentity(configuration)
        let proof: String
        do { proof = try await identity.webAuthToken() } catch {
            receipt.cloudKitError = (error as? CKError)?.code.rawValue
            throw error
        }
        receipt.stage = "proof-exchange"
        let accepted = try await enroll(proof, origin: configuration.origin, transport: transport)
        receipt.freshProof = accepted.rejection
        receipt.replayedProof = try await enroll(proof, origin: configuration.origin, transport: transport).rejection
        let forged = String(proof.dropLast(8)) + String(proof.suffix(8).reversed())
        receipt.forgedProof = try await enroll(forged, origin: configuration.origin, transport: transport).rejection
        if let token = accepted.token { await revoke(token, origin: configuration.origin, transport: transport) }

        receipt.stage = "client-enrollment"
        let access = MumlaAccess(client: client)
        _ = try await client.allowance()
        receipt.enrolledNatively = store.hasSession
        receipt.stage = "transcribe-again"

        let original = try OriginalAudioWriter.encode(contentsOf: fixture)
        defer { try? FileManager.default.removeItem(at: original) }
        let wav = try await OriginalAudio.providerWAV(from: original, fileType: .caf)
        let started = ContinuousClock.now
        let text = try await AccessTranscriber(access: access, voice: { nil }).transcribe(wav: wav, languageHints: languages, customVocabulary: vocabulary, style: .verbatim).text
        receipt.transcribeAgain = Transcription(
            audioSeconds: Double(wav.count - PCM16WAVHeader.byteCount) / Double(2 * AccessGrant.sampleRate), streamedSeconds: 0,
            finishToFinalMilliseconds: milliseconds(started.duration(to: .now)), characters: text.count, anchors: anchors(in: text)
        )

        receipt.stage = "granted-dictation"
        let grants = ProbeGrants(access: access)
        let request = DictationRequest(languages: languages, vocabulary: vocabulary, style: .verbatim)
        let speech = Data(wav.dropFirst(PCM16WAVHeader.byteCount))
        receipt.grantedRealtime = try await grantedRealtime(speech, original: original, request: request, grants: grants)
        let batchStarted = ContinuousClock.now
        let batched = await GrantedDictation.transcribe(original: original, request: request, grants: grants, voice: nil)
        guard batched.disposition == .complete else { throw batched.failure ?? AccessFailure.serviceUnavailable }
        receipt.grantedBatch = Transcription(
            audioSeconds: Double(speech.count) / Double(2 * AccessGrant.sampleRate), streamedSeconds: 0,
            finishToFinalMilliseconds: milliseconds(batchStarted.duration(to: .now)), characters: batched.text?.count ?? 0, anchors: anchors(in: batched.text ?? "")
        )

        receipt.stage = "voices"
        let fixtures = fixture.deletingLastPathComponent()
        let profileDirectory = FileManager.default.temporaryDirectory.appending(path: "mumla-probe-voice-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: profileDirectory) }
        let failures = OSAllocatedUnfairLock<[String]>(initialState: [])
        let voice = try await syntheticVoice(speaking: fixtures.appending(path: "en-developer-message.wav"), directory: profileDirectory) { stage, error in
            failures.withLock { $0.append([stage.rawValue, error.domain, String(error.code), error.kind].compactMap(\.self).joined(separator: ":")) }
        }
        var twoVoices = try await providerPCM(of: fixtures.appending(path: "en-short-long-rushed.wav"))
        twoVoices.append(Data(repeating: 0, count: AccessGrant.sampleRate * 2))
        twoVoices.append(try await providerPCM(of: fixtures.appending(path: "en-teen-note.wav")))
        twoVoices.append(Data(repeating: 0, count: AccessGrant.sampleRate * 2))
        receipt.voicesOnRequest = try await streamVoices(twoVoices, access: access, voice: voice, failures: failures, other: "charger")
        let batch = try await AccessTranscriber(access: access, voice: { voice })
            .transcribe(wav: try RealtimePCM16WAVFile.data(pcmData: twoVoices, sampleRate: AccessGrant.sampleRate), languageHints: languages, customVocabulary: vocabulary, style: .clean)
        receipt.voicesDiarized = Voices(text: batch.text, outcome: batch.voices, unfilteredText: batch.unfilteredText,
                                        failures: failures.withLock { $0 }, other: "charger", request: nil)
        var shortRemark = try await providerPCM(of: fixtures.appending(path: "en-short-long-rushed.wav"))
        shortRemark.append(Data(repeating: 0, count: AccessGrant.sampleRate / 10 * 2))
        shortRemark.append(try await providerPCM(of: fixtures.appending(path: "en-teen-note.wav"))
            .dropFirst(AccessGrant.sampleRate * 3 / 10 * 2).prefix(AccessGrant.sampleRate * 9 / 10 * 2))
        shortRemark.append(Data(repeating: 0, count: AccessGrant.sampleRate * 2 * 2))
        for _ in 0..<speakerTurnAttempts {
            let voices = try await streamVoices(shortRemark, access: access, voice: voice, failures: failures, other: "okay")
            receipt.voicesAtSpeakerTurn = voices
            guard !voices.brokeLine else { break }
        }

        let paced = pacedPCM(speech: wav.dropFirst(PCM16WAVHeader.byteCount))
        receipt.stage = "paced-completion"
        let remaining = try await client.allowance().remaining
        let reader = InFlightReader(origin: configuration.origin, transport: transport, store: store)
        let concurrency = Task { try await concurrentGrants(client, remaining: remaining, reader: reader) }
        receipt.pacedCompletion = try await stream(paced, access: access, grantSeconds: AccessGrant.maximumAudioSeconds, cancel: false).completion
        receipt.concurrentGrants = try await concurrency.value
        receipt.stage = "bounded-completion"
        let bounded = paced.prefix((boundedGrantSeconds + 5) * AccessGrant.sampleRate * 2)
        receipt.boundedCompletion = try await stream(bounded, access: access, grantSeconds: boundedGrantSeconds, cancel: false).completion
        receipt.stage = "paced-cancellation"
        let before = try await client.allowance()
        let canceled = paced.prefix(canceledAfterSeconds * AccessGrant.sampleRate * 2)
        let cancellation = try await stream(canceled, access: access, grantSeconds: AccessGrant.maximumAudioSeconds, cancel: true)
        let settled = try await settledAllowance(client, after: before)
        receipt.pacedCancellation = Cancellation(
            streamedSeconds: cancellation.streamedSeconds,
            chargedSeconds: (settled.used - before.used) / .seconds(1),
            afterSettlement: try await reader.read()
        )
    }

    private static func providerPCM(of fixture: URL) async throws -> Data {
        let original = try OriginalAudioWriter.encode(contentsOf: fixture)
        defer { try? FileManager.default.removeItem(at: original) }
        return Data(try await OriginalAudio.providerWAV(from: original, fileType: .caf).dropFirst(PCM16WAVHeader.byteCount))
    }

    private struct UntrustedSyntheticVoice: Error {}

    private static func syntheticVoice(
        speaking fixture: URL, directory: URL, onFailure: @escaping @Sendable (VoiceFilterStage, DiagnosticError) -> Void
    ) async throws -> OnlyMyVoice {
        let pcm = try await providerPCM(of: fixture)
        let store = VoiceProfileStore(accountDirectory: directory)
        guard let window = try await store.beginHistory() else { throw UntrustedSyntheticVoice() }
        let recordings = (0..<5).map { index in
            let startedAt = window.end.addingTimeInterval(Double(index - 30) * 60)
            return VoiceHistoryRecording(url: fixture, startedAt: startedAt, finishedAt: startedAt.addingTimeInterval(30))
        }
        let history = try await VoiceHistory.learn(from: recordings, in: window, decode: { _ in pcm })
        guard let profile = try await store.learnHistory(history.candidates, in: window), profile.isTrusted else { throw UntrustedSyntheticVoice() }
        return OnlyMyVoice(profile: profile, store: store, startedAt: .now, onFailure: onFailure)
    }

    private static func streamVoices(_ pcm: Data, access: MumlaAccess, voice: OnlyMyVoice, failures: OSAllocatedUnfairLock<[String]>,
                                     other: String) async throws -> Voices {
        let grant = Task { try await access.grant(maximumAudioSeconds: AccessGrant.maximumAudioSeconds) }
        let session = RealtimeDictationProviderConfiguration(
            grant: grant, customVocabulary: vocabulary, languageHints: languages, transcriptStyle: .clean, voice: voice, onAudioLimitReached: {}
        ).makeSession()
        let dictation = RealtimeDictation(session: session)
        let bytesPerSecond = dictation.sampleRate * 2
        let started = ContinuousClock.now
        for offset in stride(from: 0, to: pcm.count, by: bytesPerSecond / 10) {
            let end = min(offset + bytesPerSecond / 10, pcm.count)
            try await Task.sleep(until: started.advanced(by: .seconds(Double(end) / Double(bytesPerSecond))), clock: .continuous)
            dictation.append(pcm.subdata(in: offset..<end))
        }
        let completion = await RealtimeDictationCompletion.finish(dictation)
        if let error = completion.error { throw error }
        return Voices(text: completion.text ?? "", outcome: await session.voices, unfilteredText: await session.unfilteredText,
                      failures: failures.withLock { $0 }, other: other, request: await session.timing.labelRequest)
    }

    private static func grantedRealtime(_ speech: Data, original: URL, request: DictationRequest, grants: ProbeGrants) async throws -> Transcription {
        let dictation = GrantedDictation.live(id: UUID(), request: request, grants: grants, grant: GrantedDictation.requestGrant(from: grants),
                                              voice: nil) {}
        let bytesPerSecond = dictation.sampleRate * 2
        let started = ContinuousClock.now
        for offset in stride(from: 0, to: speech.count, by: bytesPerSecond / 10) {
            let end = min(offset + bytesPerSecond / 10, speech.count)
            try await Task.sleep(until: started.advanced(by: .seconds(Double(end) / Double(bytesPerSecond))), clock: .continuous)
            dictation.append(speech.subdata(in: offset..<end))
        }
        let stopped = ContinuousClock.now
        let outcome = await dictation.finish { original }
        guard outcome.disposition == .complete else { throw outcome.failure ?? AccessFailure.serviceUnavailable }
        let text = outcome.text ?? ""
        let streamed = Double(speech.count) / Double(bytesPerSecond)
        return Transcription(audioSeconds: streamed, streamedSeconds: streamed, finishToFinalMilliseconds: milliseconds(stopped.duration(to: .now)),
                             characters: text.count, anchors: anchors(in: text))
    }

    private static func pacedPCM(speech: Data) -> Data {
        let cycle = 5 * AccessGrant.sampleRate * 2
        var pcm = Data(capacity: pacedSeconds * AccessGrant.sampleRate * 2)
        while pcm.count < pacedSeconds * AccessGrant.sampleRate * 2 {
            let phrase = speech.prefix(cycle)
            pcm.append(phrase)
            pcm.append(Data(repeating: 0, count: cycle - phrase.count))
        }
        return pcm
    }

    private static func stream(
        _ pcm: Data, access: MumlaAccess, grantSeconds: Int, cancel: Bool
    ) async throws -> (completion: Transcription?, streamedSeconds: Double) {
        let grant = Task { try await access.grant(maximumAudioSeconds: grantSeconds) }
        let limitReached = OSAllocatedUnfairLock(initialState: false)
        let dictation = RealtimeDictation(session: RealtimeDictationProviderConfiguration(
            grant: grant, customVocabulary: vocabulary, languageHints: languages, transcriptStyle: .clean, voice: nil,
            onAudioLimitReached: { limitReached.withLock { $0 = true } }
        ).makeSession())
        let bytesPerSecond = dictation.sampleRate * 2
        let chunk = bytesPerSecond / 10
        let started = ContinuousClock.now
        var appended = 0
        for offset in stride(from: 0, to: pcm.count, by: chunk) where !limitReached.withLock({ $0 }) {
            let end = min(offset + chunk, pcm.count)
            try await Task.sleep(until: started.advanced(by: .seconds(Double(end) / Double(bytesPerSecond))), clock: .continuous)
            dictation.append(pcm.subdata(in: offset..<end))
            appended = end
        }
        let streamed = Double(appended) / Double(bytesPerSecond)
        if cancel {
            await dictation.cancel()
            return (nil, streamed)
        }
        let stopped = ContinuousClock.now
        let completion = await RealtimeDictationCompletion.finish(dictation)
        if let error = completion.error { throw error }
        let text = completion.text ?? ""
        return (Transcription(audioSeconds: streamed, streamedSeconds: streamed, finishToFinalMilliseconds: milliseconds(stopped.duration(to: .now)),
                              characters: text.count, anchors: anchors(in: text), reachedBound: limitReached.withLock { $0 }), streamed)
    }

    private static func concurrentGrants(_ client: AccessClient, remaining: Duration, reader: InFlightReader) async throws -> Concurrency {
        try await Task.sleep(for: .seconds(5))
        let (second, _) = try await client.reserve(maximumAudioSeconds: AccessGrant.maximumAudioSeconds)
        var thirdRefusedAsBusy = false
        do { _ = try await client.reserve(maximumAudioSeconds: AccessGrant.maximumAudioSeconds) }
        catch AccessFailure.allowanceBusy { thirdRefusedAsBusy = true }
        return Concurrency(
            expectedSeconds: min(AccessGrant.maximumAudioSeconds, Int(remaining.components.seconds)),
            secondSeconds: second.audioLimitSamples / AccessGrant.sampleRate,
            thirdRefusedAsBusy: thirdRefusedAsBusy,
            inFlight: try await reader.read()
        )
    }

    private struct InFlightReader: Sendable {
        let origin: URL
        let transport: URLSession
        let store: ProbeSessionStore

        func read() async throws -> InFlight {
            guard let token = try store.load()?.token else { throw AccessFailure.serviceUnavailable }
            var request = URLRequest(url: origin.appending(path: "/v1/access"))
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, _) = try await transport.data(for: request)
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            return try decoder.decode(InFlightEnvelope.self, from: data).allowance
        }
    }

    private static func settledAllowance(_ client: AccessClient, after before: MumlaAccess.Allowance) async throws -> MumlaAccess.Allowance {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while true {
            let allowance = try await client.allowance()
            if allowance.used > before.used || ContinuousClock.now > deadline { return allowance }
            try await Task.sleep(for: .seconds(1))
        }
    }

    private static func proofLifetime(_ configuration: AccessConfiguration, transport: URLSession, maximumMinutes: Int) async throws -> ProofLifetime {
        let proof = try await CloudKitAccessIdentity(configuration).webAuthToken()
        let started = ContinuousClock.now
        var lifetime = ProofLifetime()
        while true {
            let minutes = Int(started.duration(to: .now) / .seconds(60))
            let enrollment = try await enroll(proof, origin: configuration.origin, transport: transport)
            if let token = enrollment.token {
                await revoke(token, origin: configuration.origin, transport: transport)
                lifetime.acceptedAtMinutes.append(minutes)
            } else {
                lifetime.expiredAtMinutes = minutes
                lifetime.expired = enrollment.rejection
                return lifetime
            }
            guard minutes + 10 <= maximumMinutes else { return lifetime }
            try await Task.sleep(for: .seconds(600))
        }
    }

    private struct Enrollment { let token: String?; let rejection: Rejection }

    private static func enroll(_ proof: String, origin: URL, transport: URLSession) async throws -> Enrollment {
        var request = URLRequest(url: origin.appending(path: "/v1/sessions"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["web_auth_token": proof])
        let (data, response) = try await transport.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let code = (body?["error"] as? [String: Any])?["code"] as? String
        return Enrollment(token: status == 201 ? body?["token"] as? String : nil, rejection: Rejection(status: status, code: code))
    }

    private static func revoke(_ token: String, origin: URL, transport: URLSession) async {
        var request = URLRequest(url: origin.appending(path: "/v1/session"))
        request.httpMethod = "DELETE"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        _ = try? await transport.data(for: request)
    }

    private static func describe(_ error: any Error) -> String {
        var parts = [summary(error)]
        var current = error
        while let realtime = current as? RealtimeDictationError {
            switch realtime {
            case .connectionFailed(let underlying), .streamFailed(let underlying), .commitFailed(let underlying):
                parts.append(summary(underlying))
                current = underlying
            default:
                return parts.joined(separator: " <- ")
            }
        }
        return parts.joined(separator: " <- ")
    }

    private static func summary(_ error: any Error) -> String {
        let diagnostic = DiagnosticError(error)
        return [diagnostic.domain, String(diagnostic.code), diagnostic.kind].compactMap(\.self).joined(separator: ":")
    }

    private static func anchors(in text: String) -> Int {
        let normalized = text.lowercased()
        return ["merge", "main", "build"].filter { normalized.contains($0) }.count
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        Int(duration.components.seconds * 1_000 + duration.components.attoseconds / 1_000_000_000_000_000)
    }
}

private nonisolated final class ProbeSessionStore: AccessSessionStore {
    private let session = Mutex<StoredAccessSession?>(nil)

    var hasSession: Bool { session.withLock { $0 != nil } }
    func load() throws -> StoredAccessSession? { session.withLock { $0 } }
    func save(_ session: StoredAccessSession) throws { self.session.withLock { $0 = session } }
    func delete() throws { session.withLock { $0 = nil } }
}
#endif
