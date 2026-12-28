#if os(iOS)
typealias Diagnostics = CrashReporting

nonisolated extension CrashReporting {
    static func info(_ message: StaticString, category: String, metadata: [String: String] = [:], measurements: [String: Int] = [:]) {
        breadcrumb(message, category: category, metadata: metadata, measurements: measurements)
    }

    static func error(_ message: StaticString, category: String, metadata: [String: String] = [:], error: (any Error)? = nil) {
        capture(message: message, context: category, error: error, metadata: metadata)
    }
}
#else
typealias Diagnostics = AppDiagnostics
#endif
