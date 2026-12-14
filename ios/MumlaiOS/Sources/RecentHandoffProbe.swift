#if DEBUG
import CryptoKit
import Darwin
import Foundation
import SwiftData
import UIKit

@MainActor
enum RecentHandoffProbe {
    struct Receipt: Codable {
        let formatVersion: Int
        let captureID: UUID
        let environment: String
        let processUptimeAtHookMilliseconds: Int64?
        var rowID: UUID?
        var hookToProjectedMilliseconds: Int64?
        var launchToProjectedMilliseconds: Int64?
        var hookToPresentedMilliseconds: Int64?
        var launchToPresentedMilliseconds: Int64?
        var textByteCount: Int?
        var textSHA256: String?
        var copyVerified = false
        var screenshotFile: String?
        var hookToScreenshotMilliseconds: Int64?
        var hookToAudioMilliseconds: Int64?
        var audioByteCount: Int?
        var audioSHA256: String?
        var audioVerified = false
        var audioConfirmedInCloud = false
        var failure: String?
    }

    static let textTimeout: Duration = .seconds(30)
    private static var presentations: [UUID: ContinuousClock.Instant] = [:]

    static func presented(_ id: UUID) {
        guard CloudKitEnvironment.isIsolated, presentations[id] == nil else { return }
        presentations[id] = .now
    }
    static let audioTimeout: Duration = .seconds(120)

    static func run(url: URL, coordinator: DictationCoordinator) {
        let hook = ContinuousClock.now
        let uptime = processUptime()
        guard let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "capture" })?.value,
              let captureID = UUID(uuidString: value) else { return }
        let environment = CloudKitEnvironment.current
        var receipt = Receipt(formatVersion: 2, captureID: captureID, environment: environment,
                              processUptimeAtHookMilliseconds: uptime.map(milliseconds))
        Task {
            do {
                guard CloudKitEnvironment.isIsolated else { throw ProbeFailure("not an isolated Development build") }
                let dataStore = coordinator.dataStore
                coordinator.selectedTab = .transcripts
                coordinator.transcriptsPath = []
                coordinator.presentedSheet = nil
                let entry = try await poll(timeout: textTimeout) { () -> HistoryEntry? in
                    var query = FetchDescriptor<HistoryEntry>(
                        predicate: #Predicate { $0.audioRecordingID == captureID && !$0.isHidden },
                        sortBy: [SortDescriptor(\HistoryEntry.createdAt, order: .reverse)])
                    query.fetchLimit = 1
                    return try dataStore.container.mainContext.fetch(query).first
                }
                let projectedAt = ContinuousClock.now - hook
                receipt.rowID = entry.id
                receipt.hookToProjectedMilliseconds = milliseconds(projectedAt)
                receipt.launchToProjectedMilliseconds = uptime.map { milliseconds($0 + projectedAt) }
                let rowID = entry.id
                let presentedAt = try await poll(timeout: textTimeout) { presentations[rowID] } - hook
                receipt.hookToPresentedMilliseconds = milliseconds(presentedAt)
                receipt.launchToPresentedMilliseconds = uptime.map { milliseconds($0 + presentedAt) }
                receipt.textByteCount = entry.text.utf8.count
                receipt.textSHA256 = digest(Data(entry.text.utf8))
                coordinator.copy(entry)
                receipt.copyVerified = UIPasteboard.general.string == entry.text
                try await Task.sleep(for: .milliseconds(500))
                receipt.screenshotFile = screenshot(named: captureID)
                receipt.hookToScreenshotMilliseconds = milliseconds(ContinuousClock.now - hook)
                write(receipt)
                let recording = try await poll(timeout: audioTimeout) { () -> AudioRecording? in
                    var query = FetchDescriptor<AudioRecording>(predicate: #Predicate { $0.id == captureID })
                    query.fetchLimit = 1
                    return try dataStore.container.mainContext.fetch(query).first
                }
                let file = try await dataStore.audioFile(for: captureID)
                let bytes = try Data(contentsOf: file)
                receipt.hookToAudioMilliseconds = milliseconds(ContinuousClock.now - hook)
                receipt.audioByteCount = bytes.count
                receipt.audioSHA256 = digest(bytes)
                receipt.audioVerified = recording.info.map { $0.sha256 == receipt.audioSHA256 && $0.byteCount == bytes.count } ?? false
                receipt.audioConfirmedInCloud = recording.uploaded
            } catch {
                receipt.failure = (error as? ProbeFailure)?.reason ?? String(reflecting: type(of: error))
            }
            write(receipt)
        }
    }

    private struct ProbeFailure: Error {
        let reason: String
        init(_ reason: String) { self.reason = reason }
    }

    private static func poll<Value>(timeout: Duration, _ read: () throws -> Value?) async throws -> Value {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let value = try read() { return value }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw ProbeFailure("timed out")
    }

    private static let directory = URL.documentsDirectory.appendingPathComponent("RecentHandoff", isDirectory: true)

    private static func screenshot(named captureID: UUID) -> String? {
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows)
            .first(where: \.isKeyWindow) else { return nil }
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let name = "\(captureID.uuidString).png"
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            guard let png = image.pngData() else { return nil }
            try png.write(to: directory.appendingPathComponent(name), options: .atomic)
            return name
        } catch {
            return nil
        }
    }

    private static func write(_ receipt: Receipt) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try encoder.encode(receipt).write(to: directory.appendingPathComponent("\(receipt.captureID.uuidString).json"), options: .atomic)
        } catch {
            CrashReporting.capture(message: "Recent handoff receipt failed", context: "dictation_library", error: error)
        }
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func milliseconds(_ duration: Duration) -> Int64 {
        duration.components.seconds * 1_000 + duration.components.attoseconds / 1_000_000_000_000_000
    }

    private static func processUptime() -> Duration? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0 else { return nil }
        let started = info.kp_proc.p_un.__p_starttime
        let elapsed = Date.now.timeIntervalSince1970 - (Double(started.tv_sec) + Double(started.tv_usec) / 1_000_000)
        return elapsed >= 0 ? .milliseconds(Int64(elapsed * 1_000)) : nil
    }
}
#endif
