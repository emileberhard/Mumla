import Foundation
import Testing

@Suite struct InstantDictationPolicyTests {
    @Test func visibleRefreshBacksOffUntilSomethingChanges() {
        var schedule = VisibleRefreshSchedule()
        let quiet = (0..<8).map { _ in schedule.next(changed: false) }
        #expect(quiet == [.seconds(2), .seconds(4), .seconds(8), .seconds(15), .seconds(30), .seconds(60), .seconds(60), .seconds(60)])
        #expect(schedule.next(changed: true) == .seconds(1))
        #expect(schedule.next(changed: false) == .seconds(2))
    }

    @Test func recentSharingNeedsTheDictationsGroupAndAKnownEnvironment() {
        let group = "group.emileberhard.dictations"
        #expect(RecentSharingConfiguration(info: ["DictationRecentAppGroup": group])?.environment == "Production")
        #expect(RecentSharingConfiguration(info: ["DictationRecentAppGroup": group, "MumlaCloudKitEnvironment": "Development"])?.environment == "Development")
        #expect(RecentSharingConfiguration(info: ["DictationRecentAppGroup": group, "MumlaCloudKitEnvironment": "Staging"]) == nil)
        #expect(RecentSharingConfiguration(info: ["DictationRecentAppGroup": "emileberhard.dictations"]) == nil)
        #expect(RecentSharingConfiguration(info: [:]) == nil)
    }

    @Test func productionIsTheDefaultEnvironment() {
        #expect(CloudKitEnvironment.environment(info: [:]) == "Production")
        #expect(!CloudKitEnvironment.isIsolated)
        #expect(CloudKitEnvironment.directoryName("WisprClone") == "WisprClone")
    }
}
