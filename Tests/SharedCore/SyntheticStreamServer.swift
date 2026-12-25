import Foundation
import Network
import os
import Testing

nonisolated final class SyntheticStreamServer: Sendable {
    struct Message: Sendable {
        let type: String
        var namesSpeakers = false
        var style: String?
        var audioBytes = 0
    }

    enum Action: Sendable {
        case send(String)
        case drop
    }

    let origin: URL
    private let listener: NWListener

    init(accepts: @escaping @Sendable (_ connection: Int) -> Bool = { _ in true },
         answer: @escaping @Sendable (_ connection: Int, _ message: Message) -> [Action]) async throws {
        let parameters = NWParameters.tcp
        parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "synthetic-stream-server")
        let connections = OSAllocatedUnfairLock(initialState: 0)
        listener.newConnectionHandler = { connection in
            let index = connections.withLock { count in
                defer { count += 1 }
                return count
            }
            guard accepts(index) else { return connection.cancel() }
            connection.start(queue: queue)
            Self.receive(on: connection, index: index, answer: answer)
        }
        let port = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, any Error>) in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        self.listener = listener
        origin = try #require(URL(string: "http://localhost:\(port)"))
    }

    func stop() { listener.cancel() }

    private static func receive(on connection: NWConnection, index: Int, answer: @escaping @Sendable (Int, Message) -> [Action]) {
        connection.receiveMessage { content, context, _, error in
            guard error == nil else { return connection.cancel() }
            if let content, let message = message(in: content, context: context) { perform(answer(index, message), on: connection) }
            receive(on: connection, index: index, answer: answer)
        }
    }

    private static func perform(_ actions: [Action], on connection: NWConnection) {
        for action in actions {
            switch action {
            case .send(let text):
                let context = NWConnection.ContentContext(identifier: "text", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
                connection.send(content: Data(text.utf8), contentContext: context, isComplete: true, completion: .idempotent)
            case .drop: connection.cancel()
            }
        }
    }

    private static func message(in content: Data, context: NWConnection.ContentContext?) -> Message? {
        guard let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata else { return nil }
        if metadata.opcode == .binary { return Message(type: "audio", audioBytes: content.count) }
        guard metadata.opcode == .text, let json = try? JSONSerialization.jsonObject(with: content) as? [String: Any],
              let type = json["type"] as? String else { return nil }
        return Message(type: type, namesSpeakers: json["speakers"] != nil, style: json["style"] as? String)
    }
}
