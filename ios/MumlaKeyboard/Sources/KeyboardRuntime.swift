import AVFAudio
import DictationLibrary
import Foundation
import SpeakerRecognition
import SpeechKit
import UIKit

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
    private(set) var attemptID: UUID?
    private(set) var recordingStartDate: Date?
    private(set) var level: Double = 0
    var onChange: (() -> Void)?
    weak var visibleController: UIViewController? {
        didSet { scheduleHiddenStopIfNeeded() }
    }

    private let launch = UUID()
    private let microphone = PageMicrophone()
    private let hold = KeyboardMediaHold()
    private var opening: Opening?
    private var current: Attempt?
    private var hiddenStop: Task<Void, Never>?
    private var refusal: (session: String, reason: DictationRoute.LaunchReason)?

    private struct Requirements {
        let grants: KeyboardGrants
        let snapshot: KeyboardDictationSnapshot
        let inbox: KeyboardInbox
    }

    private struct Chunk {
        let generation: Int
        let sequence: Int
        let pcm: Data
    }

    private final class Opening {
        let id: UUID
        var early: [Chunk] = []

        init(id: UUID) {
            self.id = id
        }
    }

    private final class Attempt {
        let id: UUID
        let generation: Int
        let documentIdentifier: UUID?
        let inbox: KeyboardInbox
        var record: KeyboardAttempt
        let writer: DictationCaptureWriter
        let dictation: GrantedDictation
        let format: AVAudioFormat
        let converter = StreamingAudioConverter(outputFormat: KeyboardRuntime.streamFormat)
        let started = ContinuousClock.now
        var nextSequence = 0
        var lastAudio = ContinuousClock.now
        var accepting = true
        var delivers = true
        var hasAudio = true
        var monitors: [Task<Void, Never>] = []
        var beat: Task<Void, Never>?

        init(id: UUID, generation: Int, documentIdentifier: UUID?, inbox: KeyboardInbox, record: KeyboardAttempt,
             writer: DictationCaptureWriter, dictation: GrantedDictation, format: AVAudioFormat) {
            self.id = id
            self.generation = generation
            self.documentIdentifier = documentIdentifier
            self.inbox = inbox
            self.record = record
            self.writer = writer
            self.dictation = dictation
            self.format = format
        }
    }

    private init() {
        microphone.onAudio = { [weak self] generation, sequence, pcm in
            self?.receive(Chunk(generation: generation, sequence: sequence, pcm: pcm))
        }
        microphone.onEnded = { [weak self] generation in
            guard let self, let current = self.current, current.generation == generation else { return }
            self.stop(current.id, reason: "track_ended")
        }
    }

    func warm(in host: UIView) {
        microphone.warm(in: host)
        recoverOrphans()
    }

    func preflight() -> DictationRoute.LaunchReason? {
        do {
            _ = try requirements()
            return nil
        } catch {
            guard case .blocked(let reason) = error else { return .microphone }
            return reason
        }
    }

    func start(in host: UIView, attempt id: UUID, documentIdentifier: UUID?) async throws(StartFailure) {
        guard phase == .idle else { return }
        let requirements = try requirements()
        let opening = Opening(id: id)
        self.opening = opening
        attemptID = id
        recordingStartDate = .now
        phase = .opening
        let voice = requirements.snapshot.voices == .onlyMine ? Task { await Self.voice(attempt: id) } : nil
        let opened: PageMicrophone.Opened
        do {
            guard let builtIn = try hold.hold() else { throw PageMicrophone.Failure.noBuiltInMicrophone }
            opened = try await microphone.open(in: host, builtIn: builtIn)
        } catch {
            let abandoned = self.opening !== opening
            await endOpening(opening, voice: voice)
            guard !abandoned else { return }
            CrashReporting.capture(message: "Keyboard microphone failed to open", context: "keyboard_capture", error: error,
                                   metadata: ["attempt": id.uuidString])
            throw .microphone
        }
        let profile = await voice?.value
        guard self.opening === opening else {
            await endOpening(opening, voice: nil)
            return
        }
        do {
            try begin(opening, opened: opened, requirements: requirements, voice: profile, documentIdentifier: documentIdentifier)
        } catch {
            await endOpening(opening, voice: nil)
            try? requirements.inbox.remove(id)
            CrashReporting.capture(message: "Keyboard capture could not begin", context: "keyboard_capture", error: error,
                                   metadata: ["attempt": id.uuidString])
            throw .microphone
        }
    }

    func stop(reason: StaticString = "user") {
        switch phase {
        case .opening:
            opening = nil
            recordingStartDate = nil
            phase = .finishing
        case .recording:
            guard let current else { return }
            finish(current, reason: reason)
        case .idle, .finishing:
            break
        }
    }

    func cancel() {
        switch phase {
        case .idle:
            break
        case .opening:
            opening = nil
            recordingStartDate = nil
            phase = .finishing
        case .finishing:
            current?.delivers = false
        case .recording:
            guard let current else { return }
            discard(current)
        }
    }

    private func requirements() throws(StartFailure) -> Requirements {
        guard let grants = KeyboardGrants.current() else { throw .blocked(.noSession) }
        if let refusal, refusal.session == grants.session.token { throw .blocked(refusal.reason) }
        guard let snapshot = KeyboardSnapshotStore.shared?.load() else { throw .blocked(.noSnapshot) }
        guard snapshot.account == grants.session.account else { throw .blocked(.accountChanged) }
        guard let inbox = KeyboardInbox.shared, (inbox.freeBytes() ?? 0) >= KeyboardInbox.capacityBytes else { throw .blocked(.storage) }
        return Requirements(grants: grants, snapshot: snapshot, inbox: inbox)
    }

    private func begin(_ opening: Opening, opened: PageMicrophone.Opened, requirements: Requirements, voice: OnlyMyVoice?,
                       documentIdentifier: UUID?) throws {
        let id = opening.id
        let snapshot = requirements.snapshot
        guard let format = OriginalAudio.pcm16Format(sampleRate: Int(opened.sampleRate)) else { throw PageMicrophone.Failure.pageUnavailable }
        let record = KeyboardAttempt(id: id, startedAt: .now, archive: snapshot.archive, owner: snapshot.owner, state: .writing,
                                     lease: CaptureLease(bootSession: BootSession.current, launch: launch, beat: ProcessInfo.processInfo.systemUptime))
        try requirements.inbox.save(record)
        let writer = try DictationCaptureWriter.detached(id: id, plan: snapshot.plan, source: snapshot.source, expectedAccount: snapshot.expectedAccount,
                                                        folder: requirements.inbox.captureFolder(id), capacityBytes: KeyboardInbox.capacityBytes)
        try writer.configure(format: format)
        let dictation = GrantedDictation.live(id: id, request: snapshot.request, grants: requirements.grants,
                                              grant: GrantedDictation.requestGrant(from: requirements.grants), voice: voice) { [weak self] in
            Task { @MainActor in self?.stop(id, reason: "audio_limit") }
        }
        let attempt = Attempt(id: id, generation: opened.generation, documentIdentifier: documentIdentifier, inbox: requirements.inbox,
                              record: record, writer: writer, dictation: dictation, format: format)
        self.opening = nil
        current = attempt
        for chunk in opening.early where chunk.generation == opened.generation {
            append(chunk, to: attempt)
        }
        let session = requirements.grants.session.token
        attempt.beat = Task { [weak self] in await self?.beat(attempt) }
        attempt.monitors = [
            Task { [weak self] in await self?.watch(attempt) },
            Task { [weak self] in await self?.watchGrant(attempt, session: session) },
        ]
        phase = .recording
        scheduleHiddenStopIfNeeded()
        CrashReporting.breadcrumb("Keyboard capture began", category: "keyboard_capture",
                                  metadata: ["attempt": id.uuidString, "sample_rate": String(Int(opened.sampleRate)), "voices": snapshot.voices.rawValue])
    }

    private func endOpening(_ opening: Opening, voice: Task<OnlyMyVoice?, Never>?) async {
        voice?.cancel()
        _ = await voice?.value
        await microphone.close()
        hold.release()
        Self.removeVoice(opening.id)
        if self.opening === opening { self.opening = nil }
        attemptID = nil
        recordingStartDate = nil
        phase = .idle
    }

    private func stop(_ id: UUID, reason: StaticString) {
        guard phase == .recording, current?.id == id else { return }
        stop(reason: reason)
    }

    private func finish(_ attempt: Attempt, reason: StaticString) {
        let duration = attempt.started.duration(to: .now)
        leaveRecording(attempt)
        CrashReporting.breadcrumb("Keyboard capture stopping", category: "keyboard_capture",
                                  metadata: ["attempt": attempt.id.uuidString, "reason": String(describing: reason)])
        let finished = Self.holdBackgroundTime()
        Task {
            await complete(attempt, duration: duration)
            finished.signal()
        }
    }

    private func discard(_ attempt: Attempt) {
        attempt.delivers = false
        attempt.record.disposition = .canceled
        try? attempt.inbox.save(attempt.record)
        leaveRecording(attempt)
        let finished = Self.holdBackgroundTime()
        Task {
            await microphone.close()
            attempt.accepting = false
            hold.release()
            await attempt.dictation.cancel()
            await seal(attempt)
            attempt.record.state = .ready
            settle(attempt)
            CrashReporting.breadcrumb("Keyboard dictation canceled", category: "keyboard_capture", metadata: ["attempt": attempt.id.uuidString])
            finished.signal()
        }
    }

    private func leaveRecording(_ attempt: Attempt) {
        phase = .finishing
        recordingStartDate = nil
        level = 0
        hiddenStop?.cancel()
        hiddenStop = nil
        attempt.monitors.forEach { $0.cancel() }
    }

    private func complete(_ attempt: Attempt, duration: Duration) async {
        _ = await microphone.flush()
        await microphone.close()
        attempt.accepting = false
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
        attempt.record.state = .ready
        attempt.record.durationMilliseconds = Int(duration / .milliseconds(1))
        attempt.record.disposition = outcome.disposition
        if let text = outcome.text, TranscriptSoundEvents.containsSpeech(text) {
            attempt.record.result = .init(text: text, unfilteredText: outcome.transcript?.unfilteredText, model: outcome.model)
        }
        if attempt.delivers, let result = attempt.record.result {
            DictationBridge.publishResult(DeliveryResult(attempt: attempt.id, text: result.text, documentIdentifier: attempt.documentIdentifier, createdAt: .now))
        }
        CrashReporting.breadcrumb("Keyboard dictation finished", category: "keyboard_capture",
                                  metadata: ["attempt": attempt.id.uuidString, "disposition": outcome.disposition.rawValue,
                                             "fallback_reason": outcome.fallbackReason ?? "none"].merging(outcome.transcript?.voices?.metadata ?? [:]) { _, new in new })
        if let failure = outcome.failure, outcome.disposition != .canceled {
            CrashReporting.capture(message: "Keyboard dictation did not complete", context: "keyboard_capture", error: failure,
                                   metadata: ["attempt": attempt.id.uuidString, "disposition": outcome.disposition.rawValue])
        }
        settle(attempt)
    }

    private func settle(_ attempt: Attempt) {
        attempt.beat?.cancel()
        if attempt.hasAudio {
            try? attempt.inbox.save(attempt.record)
            DarwinNotifications.post(DictationBridge.Event.captureReady)
        } else {
            try? attempt.inbox.remove(attempt.id)
        }
        Self.removeVoice(attempt.id)
        current = nil
        attemptID = nil
        phase = .idle
    }

    private func seal(_ attempt: Attempt) async {
        do { _ = try await attempt.writer.finish() } catch DictationLibraryError.noAudio {
            attempt.hasAudio = false
        } catch {
            CrashReporting.capture(message: "Keyboard original could not be sealed", context: "keyboard_capture", error: error,
                                   metadata: ["attempt": attempt.id.uuidString])
        }
    }

    private func receive(_ chunk: Chunk) {
        if let opening {
            opening.early.append(chunk)
            return
        }
        guard let attempt = current, attempt.accepting, chunk.generation == attempt.generation else { return }
        append(chunk, to: attempt)
        guard phase == .recording else { return }
        level = min(1, Double(PCM16AudioLevel.rms(from: chunk.pcm)) * 4)
        onChange?()
    }

    private func append(_ chunk: Chunk, to attempt: Attempt) {
        if chunk.sequence != attempt.nextSequence {
            CrashReporting.breadcrumb("Keyboard audio sequence gap", category: "keyboard_capture",
                                      metadata: ["expected": String(attempt.nextSequence), "received": String(chunk.sequence)])
        }
        attempt.nextSequence = chunk.sequence + 1
        attempt.lastAudio = .now
        let frames = AVAudioFrameCount(chunk.pcm.count / MemoryLayout<Int16>.size)
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: attempt.format, frameCapacity: frames),
              let channel = buffer.int16ChannelData else { return }
        buffer.frameLength = frames
        chunk.pcm.withUnsafeBytes { bytes in
            if let base = bytes.baseAddress { channel[0].update(from: base.assumingMemoryBound(to: Int16.self), count: Int(frames)) }
        }
        attempt.writer.append(buffer)
        if let converted = attempt.converter.convert(buffer)?.pcm16MonoData { attempt.dictation.append(converted) }
    }

    private func beat(_ attempt: Attempt) async {
        while !Task.isCancelled {
            try? await Task.sleep(for: Self.beatInterval)
            guard !Task.isCancelled, current === attempt else { return }
            attempt.record.lease.beat = ProcessInfo.processInfo.systemUptime
            try? attempt.inbox.save(attempt.record)
        }
    }

    private func watch(_ attempt: Attempt) async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, current === attempt, phase == .recording else { return }
            if hiddenStop == nil { scheduleHiddenStopIfNeeded() }
            if attempt.lastAudio.duration(to: .now) > Self.silenceLimit {
                CrashReporting.capture(message: "Keyboard microphone went silent", context: "keyboard_capture", metadata: ["attempt": attempt.id.uuidString])
                stop(attempt.id, reason: "silence")
                return
            }
        }
    }

    private func watchGrant(_ attempt: Attempt, session: String) async {
        guard case .failure(let error) = await attempt.dictation.grant.result else { return }
        if error as? KeyboardAccessError == .sessionRejected {
            refusal = (session, .sessionRejected)
        } else if error as? AccessFailure == .allowanceExhausted {
            refusal = (session, .allowanceExhausted)
        } else {
            return
        }
        stop(attempt.id, reason: "grant_refused")
    }

    private func scheduleHiddenStopIfNeeded() {
        hiddenStop?.cancel()
        hiddenStop = nil
        guard visibleController == nil, phase == .recording, let id = current?.id else { return }
        hiddenStop = Task { [weak self] in
            try? await Task.sleep(for: Self.hiddenGrace)
            guard !Task.isCancelled, let self, self.visibleController == nil else { return }
            self.stop(id, reason: "hidden")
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

    private nonisolated static func holdBackgroundTime() -> DispatchSemaphore {
        let finished = DispatchSemaphore(value: 0)
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Finish dictation") { expired in
            if expired { finished.signal() } else { finished.wait() }
        }
        return finished
    }

    private nonisolated static func voiceDirectory(_ attempt: UUID) -> URL {
        FileManager.default.temporaryDirectory.appending(path: "KeyboardVoice", directoryHint: .isDirectory)
            .appending(path: attempt.uuidString, directoryHint: .isDirectory)
    }

    private static func removeVoice(_ attempt: UUID) {
        try? FileManager.default.removeItem(at: voiceDirectory(attempt))
    }

    private static func voice(attempt: UUID) async -> OnlyMyVoice? {
        guard let source = KeyboardSnapshotStore.shared?.voiceProfileURL, FileManager.default.fileExists(atPath: source.path) else { return nil }
        let directory = voiceDirectory(attempt)
        do {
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
