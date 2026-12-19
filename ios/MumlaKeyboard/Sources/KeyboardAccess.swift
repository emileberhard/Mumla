import Foundation

nonisolated enum KeyboardAccessError: Error, Equatable {
    case noSession
    case sessionRejected
}

nonisolated struct KeyboardGrants: DictationGrants {
    let origin: URL
    let session: StoredAccessSession

    static func current() -> KeyboardGrants? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "MumlaAccessOrigin") as? String,
              let origin = URL(string: value), origin.scheme == "https",
              let session = try? KeychainAccessSessionStore().load(), session.expiresAt > .now else { return nil }
        return KeyboardGrants(origin: origin, session: session)
    }

    func grant(maximumAudioSeconds: Int) async throws -> AccessGrant {
        var request = URLRequest(url: origin.appending(path: "/v1/dictations"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(AccessWire.platform, forHTTPHeaderField: AccessWire.platformHeader)
        request.setValue("Bearer \(session.token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONEncoder().encode(["maximum_audio_seconds": maximumAudioSeconds])
        var delays = AccessWire.retryDelays[...]
        while true {
            let (data, response): (Data, URLResponse)
            do { (data, response) = try await Self.transport.data(for: request, delegate: RejectRedirects.shared) }
            catch { try Task.checkCancellation(); throw AccessFailure.serviceUnavailable }
            switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
            case 200..<300:
                guard let reply = try? Self.decoder.decode(Reply.self, from: data) else { throw AccessFailure.serviceUnavailable }
                return AccessGrant(token: reply.token, audioLimitSamples: reply.audioLimitSamples, origin: origin)
            case 401: throw KeyboardAccessError.sessionRejected
            case 402: throw AccessFailure.allowanceExhausted
            case 409: throw AccessFailure.allowanceBusy
            case 503:
                guard let delay = delays.popFirst() else { throw AccessFailure.serviceUnavailable }
                try await Task.sleep(for: delay * Double.random(in: 0.5...1.0))
            default: throw AccessFailure.serviceUnavailable
            }
        }
    }

    private static let transport = AccessWire.makeTransport()
    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }()

    private struct Reply: Decodable {
        let token: String
        let audioLimitSamples: Int
    }
}
