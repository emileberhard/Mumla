import Foundation
import Testing

@Suite("Private library agent commands")
@MainActor
struct LibraryAgentInboxTests {
    @Test func urlAloneCannotExecuteAndCompletedRequestCannotReplay() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        let wake = try url(for: id)
        var executions = 0
        let inbox = LibraryAgentInbox(directory: directory) { _ in
            executions += 1
            return Data("{\"historyCount\":3}".utf8)
        }
        #expect(inbox.handle(wake))
        try write("status", id: id, in: directory)
        #expect(inbox.handle(wake))
        #expect(try await response(to: id, in: directory)["ok"] as? Bool == true)
        #expect(executions == 1)

        #expect(inbox.handle(wake))
        let exclusive = UUID()
        try write("legacy-reconcile", id: exclusive, in: directory)
        #expect(try inbox.handle(url(for: exclusive)))
        #expect(try await response(to: exclusive, in: directory)["ok"] as? Bool == true)
        #expect(executions == 2)
    }

    @Test func aStuckDownloadNeitherBlocksOtherCommandsNorWaitsForever() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (cloud, answer) = AsyncStream<Void>.makeStream()
        let inbox = LibraryAgentInbox(directory: directory, timeLimit: .milliseconds(500)) { request in
            if request.operation == "audio" { await Task.detached { for await _ in cloud {} }.value }
            return Data("{}".utf8)
        }
        let audio = UUID()
        try write("audio", id: audio, in: directory)
        #expect(try inbox.handle(url(for: audio)))
        let list = UUID()
        try write("dictionary-list", id: list, in: directory)
        #expect(try inbox.handle(url(for: list)))

        #expect(try await response(to: list, in: directory)["ok"] as? Bool == true)
        #expect(!FileManager.default.fileExists(atPath: responseURL(audio, in: directory).path))
        let failure = try #require(try await response(to: audio, in: directory)["error"] as? [String: Any])
        #expect(failure["code"] as? String == "timedOut")
        answer.finish()
    }

    @Test func nothingElseRunsDuringAReconciliation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (copying, copied) = AsyncStream<Void>.makeStream()
        let inbox = LibraryAgentInbox(directory: directory) { request in
            if request.operation == "legacy-reconcile" { for await _ in copying {} }
            return Data("{}".utf8)
        }
        let reconcile = UUID()
        try write("legacy-reconcile", id: reconcile, in: directory)
        #expect(try inbox.handle(url(for: reconcile)))
        let list = UUID()
        try write("dictionary-list", id: list, in: directory)
        #expect(try inbox.handle(url(for: list)))
        let refusal = try #require(try await response(to: list, in: directory)["error"] as? [String: Any])
        #expect(refusal["code"] as? String == "busy")
        copied.finish()
        #expect(try await response(to: reconcile, in: directory)["ok"] as? Bool == true)
    }

    @Test func fullInboxReportsCapacityAndKeepsReceipts() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let inbox = LibraryAgentInbox(directory: directory) { _ in Data("{}".utf8) }
        let ids = (0..<32).map { _ in UUID() }
        for id in ids {
            try write("status", id: id, in: directory)
            #expect(try inbox.handle(url(for: id)))
            #expect(try await response(to: id, in: directory)["ok"] as? Bool == true)
        }
        let extra = UUID()
        try write("status", id: extra, in: directory)
        #expect(try inbox.handle(url(for: extra)))
        let refusal = try #require(try await response(to: extra, in: directory)["error"] as? [String: Any])
        #expect(refusal["code"] as? String == "capacity")
        #expect(try await response(to: ids[0], in: directory)["ok"] as? Bool == true)
    }

    private func url(for id: UUID) throws -> URL { try #require(URL(string: "mumla://agent/" + id.uuidString)) }

    private func responseURL(_ id: UUID, in directory: URL) -> URL {
        directory.appendingPathComponent(id.uuidString).appendingPathComponent("response.json")
    }

    private func write(_ operation: String, id: UUID, in directory: URL) throws {
        let folder = directory.appendingPathComponent(id.uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        try encoder.encode(LibraryAgentRequest(formatVersion: 1, createdAt: .now, operation: operation,
            accountHash: operation == "legacy-reconcile" ? String(repeating: "a", count: 64) : nil, text: nil, limit: nil, offset: nil,
            id: operation == "audio" ? UUID() : nil, terms: nil)).write(to: folder.appendingPathComponent("request.json"))
    }

    private func response(to id: UUID, in directory: URL) async throws -> [String: Any] {
        let url = responseURL(id, in: directory)
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !FileManager.default.fileExists(atPath: url.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        return try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    @Test func expiredAndUnboundedRequestsAreRejected() {
        let old = LibraryAgentRequest(formatVersion: 1, createdAt: .distantPast, operation: "legacy-reconcile", accountHash: String(repeating: "a", count: 64), text: nil, limit: nil, offset: nil, id: nil, terms: nil)
        #expect(throws: LibraryAgentError.invalidRequest) { try old.validate(now: .now) }
        let large = LibraryAgentRequest(formatVersion: 1, createdAt: .now, operation: "list", accountHash: nil, text: nil, limit: 201, offset: nil, id: nil, terms: nil)
        #expect(throws: LibraryAgentError.invalidRequest) { try large.validate(now: .now) }
    }

    @Test(arguments: [nil, [], ["Mumla", "  \n "]] as [[String]?])
    func dictionaryChangesNeedUsableTerms(terms: [String]?) {
        let request = LibraryAgentRequest(formatVersion: 1, createdAt: .now, operation: "dictionary-add", accountHash: nil, text: nil, limit: nil, offset: nil, id: nil, terms: terms)
        #expect(throws: LibraryAgentError.invalidRequest) { try request.validate(now: .now) }
    }
}
