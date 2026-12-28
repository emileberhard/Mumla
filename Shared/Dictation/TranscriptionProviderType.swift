nonisolated enum TranscriptionProviderType: String {
    case azureMAITranscribe2 = "azure-mai-transcribe-2"
    case azureMAITranscribe25 = "azure-mai-transcribe-2-5"

    static let dictation = Self.azureMAITranscribe25
    static let sharedProfileModel = Self.azureMAITranscribe2
    static let dictationDisplayName = "Microsoft MAI-Transcribe-2.5"

    static func displayName(libraryModelID model: String) -> String {
        switch model {
        case dictation.libraryModelID, dictationBatchResultModelID: dictationDisplayName
        case azureMAITranscribe2.libraryModelID: "Microsoft MAI-Transcribe-2 (Clean)"
        default: model
        }
    }

    var libraryModelID: String {
        switch self {
        case .azureMAITranscribe2:
            "azure/MAI-Transcribe-2/progressive"
        case .azureMAITranscribe25:
            "azure/MAI-Transcribe-2.5/progressive"
        }
    }

    static let dictationBatchResultModelID = "azure/MAI-Transcribe-2.5/batch"
}
