import AVFAudio
import CloudKit
@testable import DictationLibrary
import Foundation
import Testing

actor SyntheticLibraryCloud: LibraryCloud {
    private struct Zone {
        var records: [String: CKRecord] = [:]
        var log: [String] = []
        var chunks: [String: Data] = [:]
    }

    private var account: String
    private var profileValue: DictationProfile
    private var zones: [String: Zone] = [:]
    private(set) var changesCalls = 0
    private var isReachable = true
    private var holdNextChanges = false
    private var heldChanges: CheckedContinuation<Void, Never>?
    private var changesHeld: CheckedContinuation<Void, Never>?

    init(account: String, profile: DictationProfile) {
        self.account = account
        profileValue = profile
    }

    func setAccount(_ value: String) { account = value }
    func setReachable(_ value: Bool) { isReachable = value }
    func holdChanges() { holdNextChanges = true }
    func waitUntilChangesHeld() async {
        if heldChanges != nil { return }
        await withCheckedContinuation { changesHeld = $0 }
    }
    func releaseChanges() { heldChanges?.resume(); heldChanges = nil }

    func accountIdentifier() throws -> String? {
        guard isReachable else { throw CKError(.networkUnavailable) }
        return account
    }

    func profile() throws -> DictationProfile? {
        guard isReachable else { throw CKError(.networkUnavailable) }
        return profileValue
    }

    func saveProfile(_ profile: DictationProfile) { profileValue = profile }

    func create(_ records: [CKRecord]) throws {
        var zone = zones[account] ?? Zone()
        for record in records {
            let name = record.recordID.recordName
            if let existing = zone.records[name] {
                guard existing.encryptedValues[DictationLibrarySchema.contentHashKey] as? String
                        == record.encryptedValues[DictationLibrarySchema.contentHashKey] as? String else {
                    throw DictationLibraryError.contentConflict(name)
                }
                continue
            }
            if let asset = record[DictationLibrarySchema.originalAssetKey] as? CKAsset, let url = asset.fileURL {
                zone.chunks[name] = try Data(contentsOf: url)
            }
            zone.records[name] = record
            zone.log.append(name)
        }
        zones[account] = zone
    }

    func missing(_ ids: [CKRecord.ID]) -> Set<CKRecord.ID> {
        Set(ids.filter { zones[account]?.records[$0.recordName] == nil })
    }

    func records(_ ids: [CKRecord.ID], desiredKeys: [String]) -> [CKRecord.ID: CKRecord] {
        var found: [CKRecord.ID: CKRecord] = [:]
        for id in ids {
            if let record = zones[account]?.records[id.recordName] { found[id] = Self.project(record, desiredKeys: desiredKeys) }
        }
        return found
    }

    func changes(since token: Data?, desiredKeys: [String]) async -> LibraryCloudPage {
        changesCalls += 1
        let zone = zones[account] ?? Zone()
        let start = token.flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
        let page = zone.log[start...].compactMap { zone.records[$0].map { Self.project($0, desiredKeys: desiredKeys) } }
        if holdNextChanges {
            holdNextChanges = false
            await withCheckedContinuation { heldChanges = $0; changesHeld?.resume(); changesHeld = nil }
        }
        return LibraryCloudPage(records: page, deletedCount: 0, token: Data(String(zone.log.count).utf8), moreComing: false)
    }

    func originalChunk(_ id: CKRecord.ID) throws -> Data {
        guard let data = zones[account]?.chunks[id.recordName] else { throw CKError(.unknownItem) }
        return data
    }

    private static func project(_ source: CKRecord, desiredKeys: [String]) -> CKRecord {
        let projected = CKRecord(recordType: source.recordType, recordID: source.recordID)
        for key in desiredKeys {
            if let value = source.encryptedValues[key] { projected.encryptedValues[key] = value }
        }
        return projected
    }
}

enum SyntheticCapture {
    static func profile(archiveEnabled: Bool = true) -> DictationProfile {
        var profile = DictationProfile(languages: ["en"], dictionary: [])
        profile.archiveEnabled = archiveEnabled
        return profile
    }

    @MainActor
    static func publish(_ text: String, from store: DictationLibraryStore) async throws -> UUID {
        let id = try await record(text, in: store)
        let status = try await store.publishPending()
        #expect(status.pendingCaptureCount == 0)
        return id
    }

    @MainActor
    static func record(_ text: String, in store: DictationLibraryStore) async throws -> UUID {
        let plan = try await store.makePlan(context: .prose, capabilities: UnifiedDictationLibrary.capabilities(style: .clean))
        let writer = try await store.beginCapture(plan: plan)
        try appendAudio(to: writer)
        let capture = try await writer.finish()
        try await store.addResult(DictationResultVersion(id: UUID(), captureID: capture.id, createdAt: .now, kind: .providerOutput,
            text: text, model: "synthetic", contextWasUsed: false, parentResultID: nil, plan: plan))
        return capture.id
    }

    static func appendAudio(to writer: DictationCaptureWriter) throws {
        let audio = try audio(frames: 4_800)
        try writer.configure(format: audio.format)
        writer.append(audio)
    }

    static func audio(frames: AVAudioFrameCount) throws -> AVAudioPCMBuffer {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let audio = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        audio.frameLength = frames
        let samples = try #require(audio.floatChannelData?[0])
        for index in 0..<Int(frames) { samples[index] = Float(sin(Double(index) * 0.1)) * 0.2 }
        return audio
    }

    static func switchAccount(of stores: [DictationLibraryStore], in cloud: SyntheticLibraryCloud, to account: String) async throws {
        await cloud.setAccount(account)
        for store in stores {
            await store.accountStatusDidChange()
            _ = try? await store.refresh()
            _ = try await store.refresh()
        }
    }
}
