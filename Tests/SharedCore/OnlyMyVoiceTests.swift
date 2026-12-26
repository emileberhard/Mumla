import Foundation
import os
import SpeechKit
import Testing
import SpeakerRecognition

private enum SpeakerFixtures {
    nonisolated static func url(_ name: String) -> URL {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return root.appending(path: "Evaluations/RealtimeTranscription/fixtures/\(name).wav")
    }

    static let speaker = Task {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = VoiceProfileStore(accountDirectory: directory)
        let window = try #require(try await store.beginHistory())
        let recording = VoiceHistoryRecording(url: url("en-teen-note"), startedAt: window.end - 60, finishedAt: window.end - 30)
        let history = try await VoiceHistory.learn(from: [recording], in: window, decode: { try await OriginalAudio.pcm16(from: $0) })
        return try #require(history.candidates.first)
    }
}

@Suite("Voice wire")
struct VoiceWireTests {
    @Test func repliesCarryPhrasesOrSayVoicesAreUnavailable() throws {
        #expect(try AccessStream.parse(#"{"type":"result","text":"Hej","id":"d1"}"#)
            == .reply(AccessStreamReply(text: "Hej", dictationID: "d1", phrases: nil)))
        #expect(try AccessStream.parse(#"{"type":"voices","text":"A\nB","phrases":[{"speaker":1,"text":"A","words":[[0,300]]}],"id":"d1"}"#)
            == .reply(AccessStreamReply(text: "A\nB", dictationID: "d1", phrases: [SpeakerPhrase(speaker: 1, text: "A", words: [Duration.zero ..< .milliseconds(300)])])))
        #expect(try AccessStream.parse(#"{"type":"voices_unavailable","id":"d1"}"#) == .unavailable)
        #expect(throws: AccessStreamFailure.invalidReply) { try AccessStream.parse(#"{"type":"voices","text":"A"}"#) }
    }
    @Test func wordPairsAreValidatedAndTranslatedAtTheWireBoundary() throws {
        let json = #"{"type":"voices","text":"Sample.","phrases":[{"speaker":2,"text":"Sample.","words":[[100,200],[-1,20],[0,0],[4],[9223372036854775807,2]]}]}"#
        let reply = try AccessStream.parse(json)
        #expect(reply == .reply(AccessStreamReply(text: "Sample.", dictationID: nil,
            phrases: [SpeakerPhrase(speaker: 2, text: "Sample.", words: [.milliseconds(100) ..< .milliseconds(300)])])))
    }

}

@Suite("Voice session")
struct VoiceSessionTests {
    private static let everyone = "Mine. Theirs."

    @Test(.serialized, .timeLimit(.minutes(1)), arguments: [
        (#"{"type":"voices_unavailable","id":"synthetic"}"#, "voices_unavailable"),
        (#"{"type":"voices","text":"Mine. Theirs.","id":"synthetic"}"#, "invalid_reply"),
        (nil, "deadline_exceeded"),
    ])
    func aVoicesPassThatFailsDeliversEveryoneAndReportsWhy(reply: String?, kind: String) async throws {
        let service = try await ScriptedAccessService(voicesReply: reply, replyAfter: .voices)
        defer { service.stop() }
        let failures = OSAllocatedUnfairLock<[String]>(initialState: [])
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = try await Self.session(origin: service.origin, directory: directory, failures: failures, trusted: true)
        let events = try await Self.dictate(["en-teen-note", "en-landlord-email"], into: session)
        var delivered: [String] = []
        for try await event in events {
            if case .committedTranscript(let text) = event { delivered.append(text) }
            if case .finalizationCompleted = event { break }
        }
        #expect(delivered == [Self.everyone])
        #expect(await session.voices?.path == .failed)
        #expect(failures.withLock { $0 } == ["filter:\(kind)"])
        await session.disconnect()
    }

    @Test(.timeLimit(.minutes(1)))
    func disconnectingDuringTheVoicesPassDeliversNothingAndReportsNothing() async throws {
        let service = try await ScriptedAccessService(voicesReply: nil, replyAfter: .voices)
        defer { service.stop() }
        let failures = OSAllocatedUnfairLock<[String]>(initialState: [])
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = try await Self.session(origin: service.origin, directory: directory, failures: failures, trusted: true)
        let events = try await Self.dictate(["en-teen-note", "en-landlord-email"], into: session)
        while await session.timing.resultReceivedAt == nil { try await Task.sleep(for: .milliseconds(10)) }
        await session.disconnect()
        var delivered: [String] = []
        for try await event in events {
            if case .committedTranscript(let text) = event { delivered.append(text) }
        }
        #expect(service.received.withLock { $0.map(\.type) } == ["start", "finish", "voices"])
        #expect(delivered.isEmpty)
        #expect(failures.withLock { $0 }.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [TranscriptStyle.clean, .verbatim])
    func aLearningProfileSendsTheRequestedStyleWithoutAskingForSpeakers(style: TranscriptStyle) async throws {
        let service = try await ScriptedAccessService(voicesReply: nil, replyAfter: .finish)
        defer { service.stop() }
        let failures = OSAllocatedUnfairLock<[String]>(initialState: [])
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = try await Self.session(origin: service.origin, directory: directory, failures: failures, trusted: false, style: style)
        let events = try await Self.dictate(["en-teen-note", "en-landlord-email"], into: session)
        var delivered: [String] = []
        for try await event in events {
            if case .committedTranscript(let text) = event { delivered.append(text) }
            if case .finalizationCompleted = event { break }
        }
        #expect(delivered == [Self.everyone])
        #expect(await session.voices == nil)
        #expect(failures.withLock { $0 }.isEmpty)
        let messages = service.received.withLock { $0 }
        #expect(messages.map(\.type) == ["start", "finish"])
        #expect(messages.first?.style == style.rawValue)
        #expect(messages.allSatisfy { !$0.namesSpeakers })
        await session.disconnect()
    }

    @Test(.timeLimit(.minutes(1)))
    func aTrustedProfileHearingOneVoiceDeliversThePlainResultWithoutAVoicesRequest() async throws {
        let service = try await ScriptedAccessService(voicesReply: nil, replyAfter: .finish)
        defer { service.stop() }
        let failures = OSAllocatedUnfairLock<[String]>(initialState: [])
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = try await Self.session(origin: service.origin, directory: directory, failures: failures, trusted: true)
        let events = try await Self.dictate(["en-teen-note"], into: session)
        var delivered: [String] = []
        for try await event in events {
            if case .committedTranscript(let text) = event { delivered.append(text) }
            if case .finalizationCompleted = event { break }
        }
        #expect(delivered == [Self.everyone])
        #expect(failures.withLock { $0 }.isEmpty)
        #expect(service.received.withLock { $0 }.allSatisfy { $0.type != "voices" })
        await session.disconnect()
    }

    private static func session(origin: URL, directory: URL, failures: OSAllocatedUnfairLock<[String]>, trusted: Bool,
                                style: TranscriptStyle = .clean) async throws -> GrantedRealtimeTranscriptionSession {
        let store = VoiceProfileStore(accountDirectory: directory)
        let profile: VoiceProfile
        if trusted {
            let window = try #require(try await store.beginHistory())
            let samples = Array(repeating: try await SpeakerFixtures.speaker.value, count: 5)
            profile = try #require(try await store.learnHistory(samples, in: window))
        } else {
            profile = try await store.profile()
        }
        try #require(profile.isTrusted == trusted)
        let voice = OnlyMyVoice(profile: profile, store: store, startedAt: .now) { stage, error in
            failures.withLock { $0.append("\(stage.rawValue):\(error.kind ?? error.typeName)") }
        }
        let grant = AccessGrant(token: "synthetic", audioLimitSamples: 120 * AccessGrant.sampleRate, origin: origin)
        return GrantedRealtimeTranscriptionSession(grant: Task { grant }, languageHints: [], customVocabulary: [], style: style, voice: Task { voice },
                                                   onAudioLimitReached: {})
    }

    private static func dictate(_ fixtures: [String], into session: GrantedRealtimeTranscriptionSession)
        async throws -> AsyncThrowingStream<RealtimeTranscriptionEvent, any Error>
    {
        let events = try await session.connectTranscription()
        var pcm = Data()
        for name in fixtures {
            pcm.append(try await OriginalAudio.pcm16(from: SpeakerFixtures.url(name)))
            pcm.append(Data(count: 32_000))
        }
        for offset in stride(from: 0, to: pcm.count, by: 3_200) {
            try await session.sendAudioChunk(pcm.subdata(in: offset..<min(offset + 3_200, pcm.count)))
        }
        try await session.requestCommit()
        return events
    }
}

nonisolated private final class ScriptedAccessService: Sendable {
    enum PlainReplyTrigger: Sendable, Equatable {
        case finish
        case voices
    }

    let received = OSAllocatedUnfairLock<[SyntheticStreamServer.Message]>(initialState: [])
    private let server: SyntheticStreamServer
    var origin: URL { server.origin }

    init(voicesReply: String?, replyAfter: PlainReplyTrigger) async throws {
        server = try await SyntheticStreamServer(answer: { [received] _, message in
            guard message.type != "audio" else { return [] }
            received.withLock { $0.append(message) }
            var replies: [SyntheticStreamServer.Action] = []
            if (message.type == "finish" && replyAfter == .finish) || (message.type == "voices" && replyAfter == .voices) {
                replies.append(.send(#"{"type":"result","text":"Mine. Theirs.","id":"synthetic"}"#))
            }
            if message.type == "voices", let voicesReply { replies.append(.send(voicesReply)) }
            return replies
        })
    }

    func stop() { server.stop() }
}

@Suite("Voice budget")
struct VoiceBudgetTests {
    @Test(arguments: [(0, 4_000), (30, 4_150), (600, 6_000), (1_800, 6_000)])
    func theAddedWaitUsesTheCalibratedMinimumAndCap(seconds: Int, milliseconds: Int) {
        #expect(AccessVoiceCheck.waitBudget(forSamples: seconds * AccessGrant.sampleRate) == .milliseconds(milliseconds))
    }
}
