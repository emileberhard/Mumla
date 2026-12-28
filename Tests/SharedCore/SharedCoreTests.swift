import DictationLibrary
import Foundation
import Testing
import SpeechKit

@Suite("Transcription provider contracts")
struct TranscriptionProviderContractTests {
    @Test func everyProfileDictatesWithMAITranscribe2WithoutCleanup() throws {
        var profile = DictationProfile(languages: ["sv"], dictionary: ["Mumla"])
        profile.preferredModel = "elevenlabs/scribe_v2/batch"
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
        #expect(TranscriptionProviderType.displayName(libraryModelID: "elevenlabs/scribe_v2/batch") == "elevenlabs/scribe_v2/batch")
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
