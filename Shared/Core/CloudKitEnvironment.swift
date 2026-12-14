import Foundation

nonisolated enum CloudKitEnvironment {
    static let infoKey = "MumlaCloudKitEnvironment"
    static let production = "Production"
    static let development = "Development"

    static let current = environment(info: Bundle.main.infoDictionary ?? [:])
    static var isIsolated: Bool { current == development }

    static func environment(info: [String: Any]) -> String {
        info[infoKey] as? String ?? production
    }

    static func directoryName(_ name: String) -> String {
        isIsolated ? name + "-IsolatedDevelopment" : name
    }
}
