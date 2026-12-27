#if DEBUG
import AVFAudio
import CloudKit
@testable import DictationLibrary
import Foundation
import os
import SwiftData

@MainActor
enum LossTest {
    private struct Options {
        let data: URL
        let origin: URL
        let audio: URL?
        let library: Bool
        let pace: Double
        let killAt: String?

        init?(_ arguments: [String]) {
            func value(_ name: String) -> String? {
                arguments.firstIndex(of: name).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
            }
            guard let command = value("--loss-test"), let data = value("--data"), let origin = value("--origin").flatMap(URL.init(string:)),
                  origin.host() == "127.0.0.1" else { return nil }
            let audio = value("--audio").map { URL(fileURLWithPath: $0) }
            guard command == "record" && audio != nil || command == "recover" && audio == nil else { return nil }
            self.data = URL(fileURLWithPath: data, isDirectory: true)
            self.origin = origin
            self.audio = audio
            library = arguments.contains("--library")
            pace = value("--pace").flatMap(Double.init) ?? 1
            killAt = value("--kill-at")
        }
    }

    private struct Line: Encodable {
        let state: String
        var text: String?
        var history: [String]?
        var recordings: Int?
        var linkedRecordings: Int?
    }

    static func runAndExit() -> Never {
        guard CloudKitEnvironment.isIsolated, let options = Options(ProcessInfo.processInfo.arguments) else {
            FileHandle.standardError.write(Data("--loss-test runs only in the isolated copy that scripts/loss-test prepares.\n".utf8))
            exit(2)
        }
        Task {
            await run(options)
            exit(0)
        }
        dispatchMain()
    }

    private static func run(_ options: Options) async {
        var reported: Set<String> = []
        func report(_ line: Line) {
            guard reported.insert(line.state).inserted || line.state == "text" || line.state == "recorded" else { return }
            guard let data = try? JSONEncoder().encode(line) else { return }
            FileHandle.standardOutput.write(data + Data([10]))
            if options.killAt == line.state { kill(getpid(), SIGKILL) }
        }

        let iCloud = SyntheticICloud(file: options.data.appending(path: "icloud"))
        let store = MumlaDataStore(
            directoryURL: options.data.appending(path: "store"), cloudSyncEnabled: options.library, libraryBackend: iCloud.libraryBackend
        ) { error in FileHandle.standardError.write(Data("persistence \(DiagnosticError(error).metadata)\n".utf8)) }
        let client = AccessClient(origin: options.origin, identity: iCloud, store: FileAccessSessionStore(file: options.data.appending(path: "session.json")))
        var microphone: FileMicrophone?
        let desk = Desk()
        let coordinator = FlowCoordinator(
            access: MumlaAccess(client: client), dataStore: store,
            makeMicrophone: { audio in
                guard let file = options.audio else { throw CocoaError(.fileNoSuchFile) }
                let made = try FileMicrophone(file: file, pace: options.pace, audio: audio)
                microphone = made
                return made
            },
            pasteTarget: { desk.frontmost },
            deliver: { text, _, _ in report(Line(state: "text", text: text)) }
        )

        let settledBy = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < settledBy, coordinator.access.state == .checking || (options.library && store.confirmedAccountID == nil) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        report(Line(state: "ready"))

        let (commands, input) = AsyncStream.makeStream(of: String.self)
        Thread.detachNewThread {
            while let line = readLine() { input.yield(line) }
            input.finish()
        }
        var dictating = false
        let watch = Task {
            var transcripts = 0
            while !Task.isCancelled {
                if let microphone, coordinator.state == .recording {
                    if microphone.progress > 0 { report(Line(state: "recording")) }
                    if microphone.progress >= 0.5 { report(Line(state: "half")) }
                    if microphone.progress >= 1 { coordinator.stopRecording() }
                }
                if dictating, coordinator.state != .recording {
                    report(Line(state: (microphone?.progress ?? 0) >= 1 ? "stopped" : "gaveUp"))
                    dictating = false
                }
                if let (history, recordings, _) = try? contents(of: store) {
                    if recordings > 0 { report(Line(state: "sealed")) }
                    if history.count > transcripts {
                        for _ in transcripts..<history.count { report(Line(state: "recorded")) }
                    }
                    transcripts = history.count
                }
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        for await command in commands {
            switch command {
            case "start":
                while coordinator.state == .recording || coordinator.state == .processing { try? await Task.sleep(for: .milliseconds(5)) }
                reported.subtract(["recording", "half", "stopped", "gaveUp"])
                microphone = nil
                coordinator.startRealtimeRecording()
                dictating = true
            case "cancel":
                coordinator.cancel()
                report(Line(state: "canceled"))
            case "switch":
                desk.frontmost += 1
                report(Line(state: "switched"))
            default: break
            }
        }
        watch.cancel()
        guard let (history, recordings, linked) = try? contents(of: store) else { return }
        report(Line(state: "history", history: history, recordings: recordings, linkedRecordings: linked))
    }

    private static func contents(of store: MumlaDataStore) throws -> (history: [String], recordings: Int, linked: Int) {
        let context = ModelContext(store.container)
        let history = try context.fetch(FetchDescriptor<HistoryEntry>(predicate: #Predicate { !$0.isHidden }))
        let recordings = try context.fetch(FetchDescriptor<AudioRecording>())
        let ids = Set(recordings.map(\.id))
        let answered = Set(history.compactMap(\.audioRecordingID)).intersection(ids)
        return (history.map(\.text), recordings.count, answered.count)
    }
}

private final class Desk {
    var frontmost: pid_t = 1
}

private final class FileMicrophone: DictationMicrophone {
    let metadata: [String: String] = [:]
    private let buffers: [AVAudioPCMBuffer]
    private let interval: Duration
    private let audio: CapturedAudio
    private var delivered = 0
    private var feed: Task<Void, Never>?

    var progress: Double { Double(delivered) / Double(buffers.count) }

    init(file: URL, pace: Double, audio: CapturedAudio) throws {
        let source = try AVAudioFile(forReading: file)
        let frames = AVAudioFrameCount(source.processingFormat.sampleRate / 50)
        var buffers: [AVAudioPCMBuffer] = []
        while source.framePosition < source.length {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: frames) else { throw OriginalAudioError.conversionFailed }
            try source.read(into: buffer, frameCount: frames)
            buffers.append(buffer)
        }
        self.buffers = buffers
        self.audio = audio
        interval = .seconds(Double(frames) / source.processingFormat.sampleRate / pace)
    }

    func start(timeoutMilliseconds: Int) async throws {
        let started = ContinuousClock.now
        feed = Task {
            while delivered < buffers.count, !Task.isCancelled {
                audio.receive(buffers[delivered])
                delivered += 1
                try? await Task.sleep(until: started + interval * delivered, clock: .continuous)
            }
        }
    }

    func stop() -> Task<Void, Never> {
        feed?.cancel()
        return feed ?? Task {}
    }
}

private nonisolated struct FileAccessSessionStore: AccessSessionStore {
    let file: URL

    func load() throws -> StoredAccessSession? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try JSONDecoder().decode(StoredAccessSession.self, from: Data(contentsOf: file))
    }

    func save(_ session: StoredAccessSession) throws { try JSONEncoder().encode(session).write(to: file, options: .atomic) }
    func delete() throws { try? FileManager.default.removeItem(at: file) }
}

private nonisolated struct SyntheticICloud: AccessIdentity, LibraryCloud {
    let file: URL

    private var status: CKAccountStatus {
        switch try? String(contentsOf: file, encoding: .utf8) {
        case "unknown": .couldNotDetermine
        case "signedOut": .noAccount
        default: .available
        }
    }

    private func reachable<Value>(_ value: Value) throws -> Value {
        guard status != .couldNotDetermine else { throw CKError(.networkUnavailable) }
        return value
    }

    @MainActor var libraryBackend: DictationLibraryBackend {
        DictationLibraryBackend(
            makeStore: { try DictationLibraryStore(directory: $0.appending(path: "UnifiedDictation"), source: UnifiedDictationLibrary.source,
                                                   capacityBytes: 512 * 1_024 * 1_024, cloud: self, schedule: .live) },
            makeArchive: { try DictationArchive(directory: $0.appending(path: "UnifiedDictationArchive"), capacityBytes: 512 * 1_024 * 1_024, cloud: self) }
        )
    }

    func accountStatus() async throws -> CKAccountStatus { status }
    func accountID() async throws -> String { try reachable(AccountPartition.name(ownerID: "synthetic-account")) }
    func webAuthToken() async throws -> String { try reachable("synthetic-proof") }

    func accountIdentifier() async throws -> String? { try reachable(status == .available ? "synthetic-account" : nil) }
    func profile() async throws -> DictationProfile? { try reachable(DictationProfile(languages: ["en"], dictionary: [])) }
    func saveProfile(_ profile: DictationProfile) async throws { try reachable(()) }
    func create(_ records: [CKRecord]) async throws { throw CKError(.networkUnavailable) }
    func missing(_ ids: [CKRecord.ID]) async throws -> Set<CKRecord.ID> { try reachable(Set(ids)) }
    func records(_ ids: [CKRecord.ID], desiredKeys: [String]) async throws -> [CKRecord.ID: CKRecord] { try reachable([:]) }
    func changes(since token: Data?, desiredKeys: [String]) async throws -> LibraryCloudPage {
        try reachable(LibraryCloudPage(records: [], deletedCount: 0, token: Data("0".utf8), moreComing: false))
    }
    func originalChunk(_ id: CKRecord.ID) async throws -> Data { throw CKError(.unknownItem) }
}
#endif
