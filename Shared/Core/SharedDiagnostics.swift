@MainActor
enum SharedDiagnostics {
    static func info(_ message: StaticString, category: String, metadata: [String: String] = [:], measurements: [String: Int] = [:]) {
        #if os(iOS)
        CrashReporting.breadcrumb(message, category: category, metadata: metadata, measurements: measurements)
        #else
        AppDiagnostics.info(message, category: category, metadata: metadata, measurements: measurements)
        #endif
    }

    static func warning(_ message: StaticString, category: String, measurements: [String: Int]) {
        #if os(iOS)
        CrashReporting.warning(message, category: category, measurements: measurements)
        #else
        AppDiagnostics.warning(message, category: category, measurements: measurements)
        #endif
    }

    static func error(_ message: StaticString, category: String, metadata: [String: String] = [:], error: any Error) {
        #if os(iOS)
        CrashReporting.capture(message: message, context: category, error: error, metadata: metadata)
        #else
        AppDiagnostics.error(message, category: category, metadata: metadata, error: error)
        #endif
    }
}
