import CloudKit
import Foundation
import SpeechKit
import Testing

@Suite("Access transcription rules")
struct AccessTranscriptionTests {
    @Test func theSampleBudgetSendsOnlyThePrefixTheGrantAdmits() {
        var budget = AudioSampleBudget(samples: 3)

        #expect(budget.admit(Data([1, 1, 2, 2])) == Data([1, 1, 2, 2]))
        #expect(!budget.isSpent)
        #expect(budget.admit(Data([3, 3, 4, 4])) == Data([3, 3]))
        #expect(budget.isSpent)
        #expect(budget.admit(Data([5, 5])).isEmpty)
    }

    @Test func theStartMessageCarriesTheDictionarysLeadingTermsWithinItsBudget() throws {
        let small = ["Mumla", "Lund", "quote \" and backslash \\"]
        #expect(AccessStream.leadingTerms(of: small) == small)

        let large = (0..<6_000).map { "term \($0) " + String(repeating: "x", count: 40) }
        let sent = AccessStream.leadingTerms(of: large)
        #expect(!sent.isEmpty && sent.count < large.count)
        #expect(sent == Array(large.prefix(sent.count)))
        #expect(try JSONEncoder().encode(sent).count <= AccessStream.vocabularyBudgetBytes)
        #expect(try JSONEncoder().encode(Array(large.prefix(sent.count + 1))).count > AccessStream.vocabularyBudgetBytes)
    }

    @Test(arguments: [
        (AccessStreamFailure.refused(status: 401), true),
        (AccessStreamFailure.refused(status: 503), true),
        (AccessStreamFailure.refused(status: 503, dictationID: "d1"), true),
        (AccessStreamFailure.refused(status: 502), false),
        (AccessStreamFailure.refused(status: 413), false),
        (AccessStreamFailure.invalidReply, false),
        (URLError(.timedOut), false),
        (RealtimeDictationError.streamFailed(AccessStreamFailure.refused(status: 503)), true),
        (RealtimeDictationError.commitFailed(AccessStreamFailure.refused(status: 503)), true),
        (RealtimeDictationError.streamFailed(AccessStreamFailure.refused(status: 502)), false),
        (RealtimeDictationError.streamFailed(URLError(.networkConnectionLost)), false),
    ] as [(any Error & Sendable, Bool)])
    func onlyAServiceRefusalProvesTheAudioWasNeverDispatched(error: any Error & Sendable, isUndispatched: Bool) {
        #expect(AccessStreamFailure.isUndispatched(error) == isUndispatched)
    }

    @Test(arguments: [
        (.allowanceExhausted, true), (.iCloudUnavailable(.noAccount), true), (.iCloudUnavailable(.restricted), true),
        (.iCloudUnavailable(.couldNotDetermine), false), (.iCloudUnavailable(.temporarilyUnavailable), false),
        (.allowanceBusy, false), (.serviceUnavailable, false),
    ] as [(AccessFailure, Bool)])
    func onlyAnAnswerThatWaitingCannotChangeStopsADictation(failure: AccessFailure, refuses: Bool) {
        #expect(failure.refusesDictation == refuses)
    }

    @Test func aRefusalReportsTheServiceDictationIDItCarries() {
        let reported = DiagnosticError(AccessStreamFailure.refused(status: 502, dictationID: "d1")).metadata
        #expect(reported["error_code"] == "502")
        #expect(reported["service_dictation_id"] == "d1")
        #expect(DiagnosticError(AccessStreamFailure.refused(status: 502)).metadata["service_dictation_id"] == nil)
    }

    @Test func aResendReservesTheRecordingAndRefusesALongerOneWithoutAsking() async throws {
        let folder = URL.temporaryDirectory.appending(path: "SyntheticResend-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let grants = SyntheticGrants([.failure(AccessFailure.allowanceExhausted)])
        let request = DictationRequest(languages: [], vocabulary: [], style: .clean)
        func recording(seconds: Int, tail: Int = 0) throws -> URL {
            let url = folder.appending(path: "\(seconds).wav")
            try RealtimePCM16WAVFile.data(pcmData: Data(count: (seconds * AccessGrant.sampleRate + tail) * 2), sampleRate: AccessGrant.sampleRate).write(to: url)
            return url
        }

        let refused = await GrantedDictation.transcribe(original: try recording(seconds: AccessGrant.maximumAudioSeconds, tail: 320), request: request, grants: grants, voice: nil)
        #expect(refused.failure as? AccessFailure == .allowanceExhausted)
        #expect(refused.disposition == .neverDispatched)
        let tooLong = await GrantedDictation.transcribe(original: try recording(seconds: AccessGrant.maximumAudioSeconds + 1), request: request, grants: grants, voice: nil)
        #expect(tooLong.failure as? AccessTranscriptionError == .recordingTooLong)
        #expect(grants.requested == [AccessGrant.maximumAudioSeconds])
    }
}
