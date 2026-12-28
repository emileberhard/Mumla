import CloudKit
import Foundation
import SpeechKit

nonisolated enum AccessWire {
    static let platformHeader = "Mumla-Platform"
    static let retryDelays: [Duration] = [.milliseconds(500), .seconds(1), .seconds(2)]
#if os(macOS)
    static let platform = "macos"
#else
    static let platform = "ios"
#endif

    static func origin(in bundle: Bundle) -> URL? {
        guard let value = bundle.object(forInfoDictionaryKey: "MumlaAccessOrigin") as? String,
              let origin = URL(string: value), origin.scheme == "https" else { return nil }
        return origin
    }

    static func makeTransport() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 15
        return URLSession(configuration: configuration)
    }
}

nonisolated enum AccessFailure: Error, Equatable, Sendable {
    case iCloudUnavailable(CKAccountStatus)
    case allowanceExhausted
    case allowanceBusy
    case serviceUnavailable

    init?(in error: any Error) {
        switch error {
        case let failure as AccessFailure: self = failure
        case RealtimeDictationError.connectionFailed(let failure as AccessFailure): self = failure
        default: return nil
        }
    }

    var refusesDictation: Bool {
        switch self {
        case .allowanceExhausted, .iCloudUnavailable(.noAccount), .iCloudUnavailable(.restricted): true
        case .iCloudUnavailable, .allowanceBusy, .serviceUnavailable: false
        }
    }
}

nonisolated struct AccessGrant: Sendable {
    static let sampleRate = 16_000
    static let maximumAudioSeconds = 1800
    static let unclaimedLifetime: Duration = .seconds(25)

    let token: String
    let audioLimitSamples: Int
    let origin: URL
    let issuedAt = ContinuousClock.now

    var isClaimable: Bool { issuedAt.duration(to: .now) < Self.unclaimedLifetime }

    var audioLimit: TimeInterval { Double(audioLimitSamples) / Double(Self.sampleRate) }
}

nonisolated struct StoredAccessSession: Codable, Equatable, Sendable {
    let token: String
    let expiresAt: Date
    let account: String
    let subject: UUID
}

nonisolated protocol AccessSessionStore: Sendable {
    func load() throws -> StoredAccessSession?
    func save(_ session: StoredAccessSession) throws
    func delete() throws
}

nonisolated struct KeychainAccessSessionStore: AccessSessionStore {
    static let account = "MUMLA_ACCESS_SESSION"

    func load() throws -> StoredAccessSession? {
        guard let value = try KeychainStore.access.read(account: Self.account) else { return nil }
        return try JSONDecoder().decode(StoredAccessSession.self, from: Data(value.utf8))
    }

    func save(_ session: StoredAccessSession) throws {
        let data = try JSONEncoder().encode(session)
        try KeychainStore.access.upsert(account: Self.account, value: String(decoding: data, as: UTF8.self))
    }

    func delete() throws {
        try KeychainStore.access.delete(account: Self.account)
    }
}

nonisolated final class RejectRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = RejectRedirects()

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
