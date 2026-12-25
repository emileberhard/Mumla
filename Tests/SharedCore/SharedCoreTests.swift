import DictationLibrary
import Foundation
import Testing
import SpeechKit

@Suite("Transcription provider contracts")
struct TranscriptionProviderContractTests {
    @Test func everyProfileDictatesWithMAITranscribe2WithoutCleanup() throws {
        var profile = DictationProfile(languages: ["sv"], dictionary: ["Mumla"])
        profile.preferredModel = TranscriptionProviderType.elevenLabsScribeV2.libraryModelID
        profile.cleanupEnabled = true
        let plan = DictationPlan(unverifiedProfile: profile, context: .prose, capabilities: try UnifiedDictationLibrary.capabilities(style: .clean))
        #expect(plan.effectiveModel == "azure/MAI-Transcribe-2/progressive")
        #expect(!plan.cleanupEnabled)
    }

    @Test(arguments: [TranscriptStyle.clean, .verbatim])
    func aPlanRecordsTheRequestedTranscriptStyle(style: TranscriptStyle) throws {
        let plan = DictationPlan(unverifiedProfile: DictationProfile(languages: [], dictionary: []), context: .prose,
                                 capabilities: try UnifiedDictationLibrary.capabilities(style: style))
        #expect(plan.providerOptions == ["transcribeStyle": style.rawValue])
        #expect(TranscriptStyle(plan: plan, fallback: style == .clean ? .verbatim : .clean) == style)
        #expect(TranscriptStyle(plan: nil, fallback: style) == style)
    }

    @Test func historicalModelIDsStayReadable() {
        #expect(TranscriptionProviderType(libraryModelID: "elevenlabs/scribe_v2/batch") == .elevenLabsScribeV2)
        #expect(TranscriptionProviderType.displayName(libraryModelID: TranscriptionProviderType.sharedProfileModel.libraryModelID) == "Microsoft MAI-Transcribe-2 (Clean)")
    }
}

@Suite("Spoken languages owner")
struct SpokenLanguagesOwnerTests {
    private static func owner(
        _ state: DictationProfileState, consentKnown: Bool = false, iCloudSignedOut: Bool = false
    ) -> SpokenLanguagesOwner {
        UnifiedDictationLibrary.spokenLanguagesOwner(for: state, archivalConsentKnown: consentKnown, iCloudSignedOut: iCloudSignedOut)
    }

    private static func ready(_ languages: [String]) -> DictationProfileState {
        .ready(DictationProfileSnapshot(
            accountIdentifier: "synthetic-account", refreshedAt: .now,
            profile: DictationProfile(languages: languages, dictionary: [])
        ))
    }

    @Test func signedOutEditsTheLocalListOnlyBeforeConsent() {
        #expect(Self.owner(.unavailable, iCloudSignedOut: true) == .local)
        #expect(Self.owner(.unavailable, consentKnown: true, iCloudSignedOut: true) == .unavailable(.signedOut))
    }

    @Test func aReadySharedProfileOwnsLanguagesIncludingAutomatic() {
        #expect(Self.owner(Self.ready(["sv", "en"]), consentKnown: true) == .profile(["sv", "en"]))
        #expect(Self.owner(Self.ready([])) == .profile([]))
    }

    @Test func theLocalListKeepsOneLanguageWhileAProfileMayGoToAutomatic() {
        #expect(SpokenLanguagesOwner.local.edit([]) == .ignored)
        #expect(SpokenLanguagesOwner.local.edit(["sv"]) == .local(["sv"]))
        #expect(SpokenLanguagesOwner.profile(["sv"]).edit([]) == .profile([]))
        #expect(SpokenLanguagesOwner.unavailable(.checking).edit(["sv"]) == .ignored)
    }

    @Test(arguments: [
        (DictationProfileState.absent, SpokenLanguagesOwner.Unavailable.checking),
        (.unverified, .checking),
        (.unavailable, .unreachable),
    ])
    func consentBecomingKnownMovesDictationAndTheEditorTogether(state: DictationProfileState, reason: SpokenLanguagesOwner.Unavailable) {
        #expect(UnifiedDictationLibrary.dictationProfileSource(for: state, archivalConsentKnown: false) == .localSettings)
        #expect(Self.owner(state) == .local)
        #expect(UnifiedDictationLibrary.dictationProfileSource(for: state, archivalConsentKnown: true) == .unverifiedProfile)
        #expect(Self.owner(state, consentKnown: true) == .unavailable(reason))
    }
}

@Suite("PCM WAV framing")
struct PCM16WAVFileTests {
    @Test func wrapsPCM16DataInMinimalWAVContainer() throws {
        let pcm = Data([0x00, 0x00, 0xff, 0x7f])
        let wav = try RealtimePCM16WAVFile.data(pcmData: pcm, sampleRate: 16_000)

        try #require(wav.count == 44 + pcm.count)
        #expect(wav.dropFirst(44) == pcm)
        #expect(String(data: wav[0..<4], encoding: .ascii) == "RIFF")
        #expect(String(data: wav[8..<12], encoding: .ascii) == "WAVE")
        #expect(String(data: wav[36..<40], encoding: .ascii) == "data")
        #expect(littleEndianUInt32(in: wav, at: 24) == 16_000)
        #expect(littleEndianUInt32(in: wav, at: 40) == UInt32(pcm.count))
    }

    @Test func rejectsInvalidWAVInputs() {
        #expect(throws: RealtimePCM16WAVFileWriterError.invalidSampleRate) {
            _ = try RealtimePCM16WAVFile.data(pcmData: Data([0x00, 0x00]), sampleRate: 0)
        }
        #expect(throws: RealtimePCM16WAVFileWriterError.emptyAudio) {
            _ = try RealtimePCM16WAVFile.data(pcmData: Data(), sampleRate: 16_000)
        }
    }

    private func littleEndianUInt32(in data: Data, at offset: Int) -> UInt32 {
        data.withUnsafeBytes { bytes in
            UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
        }
    }
}
