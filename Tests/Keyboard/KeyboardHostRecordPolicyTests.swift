import Testing

@Suite("Keyboard host record policy")
struct KeyboardHostRecordPolicyTests {
    private let current = KeyboardHostRecord(bundleIdentifier: "com.example.first", processIdentifier: 100)

    @Test func detectedHostReplacesTheCurrentRecord() {
        let updated = KeyboardHostRecordPolicy.updatedRecord(
            current: current,
            detectedBundleIdentifier: "com.example.second",
            processIdentifier: 200
        )

        #expect(updated == KeyboardHostRecord(
            bundleIdentifier: "com.example.second",
            processIdentifier: 200
        ))
    }

    @Test(arguments: [nil, ""] as [String?])
    func failedDetectionPreservesTheHostForTheSameProcess(detected: String?) {
        #expect(KeyboardHostRecordPolicy.updatedRecord(
            current: current, detectedBundleIdentifier: detected, processIdentifier: 100
        ) == current)
    }

    @Test func failedDetectionClearsAHostFromAnotherProcess() {
        let updated = KeyboardHostRecordPolicy.updatedRecord(
            current: current,
            detectedBundleIdentifier: nil,
            processIdentifier: 200
        )

        #expect(updated == nil)
    }

    @Test func invalidProcessIdentifierNeverProducesARecord() {
        let updated = KeyboardHostRecordPolicy.updatedRecord(
            current: current,
            detectedBundleIdentifier: "com.example.second",
            processIdentifier: 0
        )

        #expect(updated == nil)
    }
}
