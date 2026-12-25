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
    private var early: [Chunk]?
    private var current: Attempt?
    private var hiddenStop: Task<Void, Never>?
    private var rejectedSession: String?

    private struct Chunk {
        let generation: Int
        let sequence: Int
        let pcm: Data
    }

    private final class Attempt {
        let id: UUID
        let generation: Int
        let documentIdentifier: UUID?
        let record: KeyboardAttemptRecord
        let writer: DictationCaptureWriter
        let dictation: GrantedDictation
        let format: AVAudioFormat
        var budget: AudioSampleBudget
        let session: String
        let converter = StreamingAudioConverter(outputFormat: KeyboardRuntime.streamFormat)
        let started = ContinuousClock.now
        var nextSequence = 0
        var lastAudio = ContinuousClock.now
        var accepting = true
        var delivers = true
        var monitors: [Task<Void, Never>] = []
        var beat: Task<Void, Never>?

        init(id: UUID, generation: Int, documentIdentifier: UUID?, record: KeyboardAttemptRecord,
             writer: DictationCaptureWriter, dictation: GrantedDictation, format: AVAudioFormat, session: String) {
            self.id = id
            self.generation = generation
            self.documentIdentifier = documentIdentifier
            self.record = record
            self.writer = writer
            self.dictation = dictation
            self.format = format
            budget = AudioSampleBudget(samples: Int(format.sampleRate) * AccessGrant.maximumAudioSeconds)
            self.session = session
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
            return error
        }
    }

    func start(in host: UIView, attempt id: UUID, documentIdentifier: UUID?) async throws(StartFailure) {
        guard phase == .idle else { return }
        let requirements: KeyboardRequirements
        do { requirements = try self.requirements() } catch { throw .blocked(error) }
        early = []
        attemptID = id
        phase = .opening
        let snapshot = requirements.snapshot
        let voice = snapshot.voices == .onlyMine ? Task { await Self.voice(attempt: id) } : nil
        do {
            let entry = DictationEntry(id: id, startedAt: .now, archive: snapshot.archive, owner: snapshot.owner, state: .writing,
                                       lease: .current(launch: launch), uncertainDispatches: 1)
            let record = try KeyboardAttemptRecord(entry, in: requirements.inbox)
            let writer = try DictationCaptureWriter.detached(id: id, plan: snapshot.plan, source: snapshot.source, expectedAccount: snapshot.expectedAccount,
                                                            folder: requirements.inbox.captureFolder(id), capacityBytes: DictationInbox.capacityBytes)
            guard let builtIn = try hold.hold() else { throw PageMicrophone.Failure.noBuiltInMicrophone }
            let opened = try await microphone.open(in: host, builtIn: builtIn)
            guard let early else { throw CancellationError() }
            guard let format = OriginalAudio.pcm16Format(sampleRate: Int(opened.sampleRate)) else { throw PageMicrophone.Failure.pageUnavailable }
            try writer.configure(format: format)
            let dictation = GrantedDictation.live(id: id, request: snapshot.request, grants: requirements.grants,
                                                  grant: GrantedDictation.requestGrant(from: requirements.grants), voice: voice) { [weak self] in
                Task { @MainActor in self?.stop(id, reason: "audio_limit") }
            }
            let attempt = Attempt(id: id, generation: opened.generation, documentIdentifier: documentIdentifier,
                                  record: record, writer: writer, dictation: dictation, format: format, session: requirements.grants.session.token)
            self.early = nil
            current = attempt
            attempt.beat = Task { await beat(attempt) }
            for chunk in early where chunk.generation == opened.generation { append(chunk, to: attempt) }
            if phase == .finishing || attempt.budget.isSpent {
                finish(attempt, reason: "early_stop")
                return
            }
            attempt.monitors = [
                Task { [weak self] in await self?.watch(attempt) },
                Task { [weak self] in await self?.watchGrant(attempt) },
            ]
            recordingStartDate = .now
            phase = .recording
            scheduleHiddenStopIfNeeded()
            CrashReporting.breadcrumb("Keyboard capture began", category: "keyboard_capture",
                                      metadata: ["attempt": id.uuidString, "sample_rate": String(Int(opened.sampleRate)), "voices": snapshot.voices.rawValue])
        } catch {
            voice?.cancel()
            await microphone.close()
            hold.release()
            _ = await voice?.value
            Self.removeVoice(id)
            try? requirements.inbox.remove(id)
            let canceled = early == nil
            early = nil
            attemptID = nil
            phase = .idle
            guard !canceled else { return }
            CrashReporting.capture(message: "Keyboard capture could not begin", context: "keyboard_capture", error: error,
                                   metadata: ["attempt": id.uuidString])
            throw .microphone
        }
    }

    func stop(reason: StaticString = "user") {
        switch phase {
        case .opening:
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
        case .opening, .finishing:
            early = nil
            phase = .finishing
            guard let current else { return }
            current.delivers = false
            current.record.cancel()
            Task { await current.dictation.cancel() }
        case .recording:
            guard let current else { return }
            discard(current)
        }
    }

    private func requirements() throws(DictationRoute.LaunchReason) -> KeyboardRequirements {
        try KeyboardRequirements(grants: .current(), rejectedSession: rejectedSession, snapshots: .shared, inbox: .keyboard)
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
        let patience = Task {
            do { try await Task.sleep(for: GrantedDictation.latestDelivery) } catch { return }
            attempt.delivers = false
            release(attempt)
        }
        Task {
            await complete(attempt, duration: duration)
            patience.cancel()
            finished.signal()
        }
    }

    private func discard(_ attempt: Attempt) {
        attempt.delivers = false
        attempt.record.cancel()
        leaveRecording(attempt)
        let finished = Self.holdBackgroundTime()
        Task {
            await microphone.close()
            attempt.accepting = false
            hold.release()
            await attempt.dictation.cancel()
            await attempt.record.settle(sealing: Task { _ = try await attempt.writer.finish() })
            end(attempt)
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
        let original = Task { _ = try await attempt.writer.finish() }
        let outcome = await attempt.dictation.finish { sent in
            try await original.value
            try attempt.record.reserveResend(after: sent)
            return attempt.writer.originalURL
        }
        CrashReporting.breadcrumb("Keyboard dictation finished", category: "keyboard_capture",
                                  metadata: ["attempt": attempt.id.uuidString, "disposition": outcome.disposition.rawValue,
                                             "fallback_reason": outcome.fallbackReason ?? "none"].merging(outcome.transcript?.voices?.metadata ?? [:]) { _, new in new })
        if let failure = outcome.failure, outcome.disposition != .canceled {
            CrashReporting.capture(message: "Keyboard dictation did not complete", context: "keyboard_capture", error: failure,
                                   metadata: ["attempt": attempt.id.uuidString, "disposition": outcome.disposition.rawValue])
            remember(failure, session: attempt.session)
        }
        await attempt.record.complete(with: outcome, duration: duration, sealing: original) { text in
            guard attempt.delivers else { return }
            DictationBridge.publishResult(DeliveryResult(attempt: attempt.id, text: text, documentIdentifier: attempt.documentIdentifier, createdAt: .now))
        }
        end(attempt)
    }

    private func end(_ attempt: Attempt) {
        attempt.beat?.cancel()
        Self.removeVoice(attempt.id)
        release(attempt)
    }

    private func release(_ attempt: Attempt) {
        guard current === attempt else { return }
        current = nil
        attemptID = nil
        phase = .idle
    }

    private func receive(_ chunk: Chunk) {
        if early != nil {
            early?.append(chunk)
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
        let pcm = attempt.budget.admit(chunk.pcm)
        let frames = AVAudioFrameCount(pcm.count / MemoryLayout<Int16>.size)
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: attempt.format, frameCapacity: frames),
              let channel = buffer.int16ChannelData else { return }
        buffer.frameLength = frames
        pcm.withUnsafeBytes { bytes in
            if let base = bytes.baseAddress { channel[0].update(from: base.assumingMemoryBound(to: Int16.self), count: Int(frames)) }
        }
        attempt.writer.append(buffer)
        if let converted = attempt.converter.convert(buffer)?.pcm16MonoData { attempt.dictation.append(converted) }
        if attempt.budget.isSpent { stop(attempt.id, reason: "audio_limit") }
    }

    private func beat(_ attempt: Attempt) async {
        while !Task.isCancelled {
            try? await Task.sleep(for: Self.beatInterval)
            guard !Task.isCancelled else { return }
            attempt.record.beat()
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

    private func watchGrant(_ attempt: Attempt) async {
        guard case .failure(let error) = await attempt.dictation.grant.result else { return }
        remember(error, session: attempt.session)
        if AccessFailure(in: error)?.refusesDictation == true { stop(attempt.id, reason: "grant_refused") }
    }

    private func remember(_ failure: any Error, session: String) {
        if failure as? KeyboardAccessError == .sessionRejected { rejectedSession = session }
        guard AccessFailure(in: failure) == .allowanceExhausted, let defaults = DictationBridge.sharedDefaults else { return }
        KeyboardAccessState.spentThisMonth().write(to: defaults)
        DarwinNotifications.post(DictationBridge.Event.stateChanged)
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
        guard let inbox = DictationInbox.keyboard else { return }
        var recovered = false
        for var attempt in inbox.entries() where DictationInbox.isOrphaned(attempt, launch: launch) {
            attempt.state = .ready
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
