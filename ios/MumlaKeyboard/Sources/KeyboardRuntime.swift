import AVFAudio
import DictationLibrary
import Foundation
import SpeakerRecognition
import SpeechKit
import UIKit

@MainActor
protocol KeyboardInserter: AnyObject {
    var documentIdentifier: UUID? { get }
    func insert(_ text: String) -> Bool
}

@MainActor
final class KeyboardRuntime {
    static let shared = KeyboardRuntime()

    enum Phase: Equatable {
        case idle
        case opening
        case recording
        case finishing
    }

    enum StartFailure: Error, Equatable {
        case blocked(DictationRoute.LaunchReason)
        case microphone
    }

    private static let silenceLimit: Duration = .seconds(3)
    private static let hiddenGrace: Duration = .seconds(2)
    private static let beatInterval: Duration = .seconds(5)
    private static let streamFormat = OriginalAudio.pcm16Format(sampleRate: AccessGrant.sampleRate)!

    private(set) var phase: Phase = .idle { didSet { if phase != oldValue { onChange?() } } }
    private(set) var recordingStartDate: Date?
    private(set) var level: Double = 0
    var onChange: (() -> Void)?
    weak var inserter: (any KeyboardInserter)? {
        didSet { inserterChanged() }
    }

    private let launch = UUID()
    private let microphone = PageMicrophone()
    private let hold = KeyboardMediaHold()
    private var current: Attempt?
    private var hiddenStop: Task<Void, Never>?
    private var sessionRejected = false

    private final class Attempt {
        let id: UUID
        let documentIdentifier: UUID?
        let inbox: KeyboardInbox
        var record: KeyboardAttempt
        let writer: DictationCaptureWriter
        let dictation: GrantedDictation
        let converter = StreamingAudioConverter(outputFormat: KeyboardRuntime.streamFormat)
        var format: AVAudioFormat?
        var nextSequence = 0
        var lastAudio = ContinuousClock.now
        var tasks: [Task<Void, Never>] = []
        let started = ContinuousClock.now

        init(id: UUID, documentIdentifier: UUID?, inbox: KeyboardInbox, record: KeyboardAttempt, writer: DictationCaptureWriter, dictation: GrantedDictation) {
            self.id = id
            self.documentIdentifier = documentIdentifier
            self.inbox = inbox
            self.record = record
            self.writer = writer
            self.dictation = dictation
        }
    }

    private init() {
        microphone.onAudio = { [weak self] sequence, pcm in self?.receive(sequence: sequence, pcm: pcm) }
        microphone.onEnded = { [weak self] in self?.stop(reason: "track_ended") }
        recoverOrphans()
    }

    func warm(in host: UIView) {
        microphone.warm(in: host)
    }

    func preflight() -> DictationRoute.LaunchReason? {
        guard !sessionRejected, let grants = KeyboardGrants.current() else { return sessionRejected ? .sessionRejected : .noSession }
        guard let snapshot = KeyboardSnapshotStore.shared?.load() else { return .noSnapshot }
        guard snapshot.account == grants.session.account else { return .accountChanged }
        guard let inbox = KeyboardInbox.shared, (inbox.freeBytes() ?? 0) >= KeyboardInbox.capacityBytes else { return .storage }
        return nil
    }

    func start(in host: UIView, documentIdentifier: UUID?) async throws {
        guard phase == .idle else { return }
        guard let grants = KeyboardGrants.current() else { throw StartFailure.blocked(.noSession) }
        guard let snapshot = KeyboardSnapshotStore.shared?.load() else { throw StartFailure.blocked(.noSnapshot) }
        guard snapshot.account == grants.session.account else { throw StartFailure.blocked(.accountChanged) }
        guard let inbox = KeyboardInbox.shared else { throw StartFailure.blocked(.storage) }
        hiddenStop?.cancel()
        phase = .opening
        let id = UUID()
        do {
            try hold.hold()
            let rate = try await microphone.open(in: host, excluding: hold.unwantedInputLabels, builtIn: hold.builtInInputLabel)
            guard phase == .opening else {
                await microphone.close()
                hold.release()
                return
            }
            let writer = try DictationCaptureWriter.detached(id: id, plan: snapshot.plan, source: snapshot.source, expectedAccount: snapshot.expectedAccount,
                                                            folder: inbox.captureFolder(id), capacityBytes: KeyboardInbox.capacityBytes)
            guard let format = OriginalAudio.pcm16Format(sampleRate: Int(rate)) else { throw StartFailure.microphone }
            try writer.configure(format: format)
            let record = KeyboardAttempt(id: id, startedAt: .now, archive: snapshot.archive, state: .writing,
                                         lease: .init(bootSession: BootSession.current, launch: launch, beat: ProcessInfo.processInfo.systemUptime))
            try inbox.save(record)
            let voice = snapshot.voices == .onlyMine ? await Self.voice(attempt: id) : nil
            let dictation = GrantedDictation.live(id: id, request: snapshot.request, grants: grants, grant: GrantedDictation.requestGrant(from: grants), voice: voice) { [weak self] in
                Task { @MainActor in self?.stop(reason: "audio_limit") }
            }
            let attempt = Attempt(id: id, documentIdentifier: documentIdentifier, inbox: inbox, record: record, writer: writer, dictation: dictation)
            attempt.format = format
            current = attempt
            attempt.tasks.append(Task { [weak self] in await self?.beat(attempt) })
            attempt.tasks.append(Task { [weak self] in await self?.watchSilence(attempt) })
            attempt.tasks.append(Task { [weak self] in
                if case .failure(let error) = await dictation.grant.result, error is KeyboardAccessError || error is AccessFailure {
                    self?.sessionRejected = error as? KeyboardAccessError == .sessionRejected
                    self?.stop(reason: "grant_refused")
                }
            })
            recordingStartDate = .now
            phase = .recording
            CrashReporting.breadcrumb("Keyboard capture began", category: "keyboard_capture",
                                      metadata: ["attempt": id.uuidString, "sample_rate": String(Int(rate)), "voices": snapshot.voices.rawValue])
        } catch let failure as StartFailure {
            await abandonOpening()
            throw failure
        } catch {
            await abandonOpening()
            CrashReporting.capture(message: "Keyboard microphone failed to open", context: "keyboard_capture", error: error)
            throw StartFailure.microphone
        }
    }

    func stop(reason: StaticString = "user") {
        guard phase == .recording, let attempt = current else { return }
        phase = .finishing
        recordingStartDate = nil
        level = 0
        let duration = attempt.started.duration(to: .now)
        attempt.tasks.forEach { $0.cancel() }
        CrashReporting.breadcrumb("Keyboard capture stopping", category: "keyboard_capture",
                                  metadata: ["attempt": attempt.id.uuidString, "reason": String(describing: reason)])
        let finished = DispatchSemaphore(value: 0)
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Finish dictation") { expired in
            if !expired { finished.wait() }
        }
        Task {
            await finish(attempt, duration: duration)
            finished.signal()
        }
    }

    func cancel(reason: StaticString = "user", error: (any Error)? = nil) {
        guard phase == .recording || phase == .opening, let attempt = current else {
            phase = .idle
            return
        }
        attempt.tasks.forEach { $0.cancel() }
        current = nil
        recordingStartDate = nil
        level = 0
        phase = .finishing
        Task {
            await microphone.close()
            hold.release()
            await attempt.dictation.cancel()
            await seal(attempt)
            attempt.record.disposition = .canceled
            attempt.record.state = .ready
            try? attempt.inbox.save(attempt.record)
            DarwinNotifications.post(DictationBridge.Event.captureReady)
            if let error {
                CrashReporting.capture(message: "Keyboard dictation ended early", context: "keyboard_capture", error: error,
                                       metadata: ["attempt": attempt.id.uuidString, "reason": String(describing: reason)])
            }
            phase = .idle
        }
    }

    private func finish(_ attempt: Attempt, duration: Duration) async {
        _ = await microphone.flush()
        await microphone.close()
        hold.release()
        if let tail = attempt.converter.flush()?.pcm16MonoData { attempt.dictation.append(tail) }
        let original = Task { await seal(attempt) }
        let outcome = await attempt.dictation.finish { [inbox = attempt.inbox, id = attempt.id] in
            await original.value
            let url = inbox.captureFolder(id).appending(path: "original.caf")
            guard FileManager.default.fileExists(atPath: url.path) else { throw DictationLibraryError.noAudio }
            return url
        }
        await original.value
        current = nil
        attempt.record.state = .ready
        attempt.record.durationMilliseconds = Int(duration / .milliseconds(1))
        attempt.record.disposition = outcome.disposition
        if let text = outcome.text, TranscriptSoundEvents.containsSpeech(text) {
            attempt.record.result = .init(text: text, unfilteredText: outcome.transcript?.unfilteredText, model: outcome.model)
        }
        try? attempt.inbox.save(attempt.record)
        DarwinNotifications.post(DictationBridge.Event.captureReady)
        if let result = attempt.record.result {
            deliver(DeliveryResult(attempt: attempt.id, text: result.text, documentIdentifier: attempt.documentIdentifier, createdAt: .now))
        }
        CrashReporting.breadcrumb("Keyboard dictation finished", category: "keyboard_capture",
                                  metadata: ["attempt": attempt.id.uuidString, "disposition": outcome.disposition.rawValue,
                                             "fallback_reason": outcome.fallbackReason ?? "none"].merging(outcome.transcript?.voices?.metadata ?? [:]) { _, new in new })
        if let failure = outcome.failure, outcome.disposition != .canceled {
            CrashReporting.capture(message: "Keyboard dictation did not complete", context: "keyboard_capture", error: failure,
                                   metadata: ["attempt": attempt.id.uuidString, "disposition": outcome.disposition.rawValue])
        }
        phase = .idle
    }

    private func seal(_ attempt: Attempt) async {
        do { _ = try await attempt.writer.finish() } catch {
            CrashReporting.capture(message: "Keyboard original could not be sealed", context: "keyboard_capture", error: error,
                                   metadata: ["attempt": attempt.id.uuidString])
        }
    }

    private func deliver(_ result: DeliveryResult) {
        if let inserter, inserter.documentIdentifier == result.documentIdentifier, inserter.insert(result.text) {
            if let defaults = DictationBridge.sharedDefaults { DictationBridge.writeReceipt(attempt: result.attempt, defaults: defaults) }
            CrashReporting.breadcrumb("Keyboard transcript inserted", category: "keyboard_delivery", metadata: ["attempt": result.attempt.uuidString])
            return
        }
        DictationBridge.publishResult(result)
        CrashReporting.breadcrumb("Keyboard transcript held for the next field", category: "keyboard_delivery", metadata: ["attempt": result.attempt.uuidString])
    }

    private func receive(sequence: Int, pcm: Data) {
        guard phase == .recording, let attempt = current, let format = attempt.format else { return }
        if sequence != attempt.nextSequence {
            CrashReporting.breadcrumb("Keyboard audio sequence gap", category: "keyboard_capture",
                                      metadata: ["expected": String(attempt.nextSequence), "received": String(sequence)])
        }
        attempt.nextSequence = sequence + 1
        attempt.lastAudio = .now
        let frames = AVAudioFrameCount(pcm.count / MemoryLayout<Int16>.size)
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames), let channel = buffer.int16ChannelData else { return }
        buffer.frameLength = frames
        pcm.withUnsafeBytes { bytes in
            if let base = bytes.baseAddress { channel[0].update(from: base.assumingMemoryBound(to: Int16.self), count: Int(frames)) }
        }
        attempt.writer.append(buffer)
        if let converted = attempt.converter.convert(buffer)?.pcm16MonoData { attempt.dictation.append(converted) }
        level = min(1, Double(PCM16AudioLevel.rms(from: pcm)) * 4)
        onChange?()
    }

    private func beat(_ attempt: Attempt) async {
        while !Task.isCancelled {
            try? await Task.sleep(for: Self.beatInterval)
            guard !Task.isCancelled, current === attempt else { return }
            attempt.record.lease.beat = ProcessInfo.processInfo.systemUptime
            try? attempt.inbox.save(attempt.record)
        }
    }

    private func watchSilence(_ attempt: Attempt) async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, current === attempt, phase == .recording else { return }
            if attempt.lastAudio.duration(to: .now) > Self.silenceLimit {
                CrashReporting.capture(message: "Keyboard microphone went silent", context: "keyboard_capture", metadata: ["attempt": attempt.id.uuidString])
                stop(reason: "silence")
                return
            }
        }
    }

    private func abandonOpening() async {
        await microphone.close()
        hold.release()
        current = nil
        phase = .idle
    }

    private func inserterChanged() {
        if inserter == nil, phase == .recording {
            hiddenStop?.cancel()
            hiddenStop = Task { [weak self] in
                try? await Task.sleep(for: Self.hiddenGrace)
                guard !Task.isCancelled, let self, self.inserter == nil else { return }
                self.stop(reason: "hidden")
            }
        } else if inserter != nil {
            hiddenStop?.cancel()
            hiddenStop = nil
        }
    }

    private func recoverOrphans() {
        guard let inbox = KeyboardInbox.shared else { return }
        var recovered = false
        for var attempt in inbox.attempts() where KeyboardInbox.isOrphaned(attempt, launch: launch) {
            attempt.state = .ready
            attempt.disposition = attempt.disposition ?? .uncertainDispatch
            try? inbox.save(attempt)
            recovered = true
        }
        if recovered { DarwinNotifications.post(DictationBridge.Event.captureReady) }
    }

    private static func voice(attempt: UUID) async -> OnlyMyVoice? {
        guard let source = KeyboardSnapshotStore.shared?.voiceProfileURL, FileManager.default.fileExists(atPath: source.path) else { return nil }
        let directory = FileManager.default.temporaryDirectory.appending(path: "KeyboardVoice", directoryHint: .isDirectory)
        do {
            try? FileManager.default.removeItem(at: directory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: source, to: directory.appending(path: "VoiceProfile.json"))
            let store = VoiceProfileStore(accountDirectory: directory)
            return OnlyMyVoice(profile: try await store.profile(), store: store, startedAt: .now) { stage, error in
                CrashReporting.capture(message: "Voice filter failed; delivering everyone", context: "voice_filter", error: error,
                                       metadata: ["voice_filter_stage": stage.rawValue, "attempt": attempt.uuidString])
            }
        } catch {
            CrashReporting.capture(message: "Voice profile unavailable", context: "voice_filter", error: error)
            return nil
        }
    }
}
