import CloudKit
import DictationLibrary
import Foundation
import SpeechKit

extension TranscriptStyle {
    @MainActor static func stored(in preferences: CloudPreferenceStore) -> Self {
        Self(rawValue: preferences.string(forKey: SharedPreferenceKey.transcriptStyle)) ?? .clean
    }
}

enum TranscriptionFailureMessage {
    static var saved: String {
        String(localized: "Recording saved. The text will be in Transcripts when Mumla can be reached.")
    }

    static var incomplete: String {
        String(localized: "Part of this dictation may be missing. Transcribe it from Transcripts.")
    }

    static func listening(for error: any Error) -> String {
        switch error {
        case let error as AudioArchiveError: error.localizedDescription
        case let error as URLError where isOffline(error): String(localized: "No internet connection.")
        case let error as CKError where [.networkUnavailable, .networkFailure].contains(error.code): String(localized: "No internet connection.")
        default: String(localized: "Couldn't get the recording. Try again later.")
        }
    }

    private static func isOffline(_ error: URLError) -> Bool {
        [.notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed].contains(error.code)
    }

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
        case let error as URLError where isOffline(error):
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
