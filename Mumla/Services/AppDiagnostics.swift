import AppKit
import Foundation
import Network
import OSLog
import Sentry

private enum AppDiagnosticsLevel: String {
    case info
    case warning
    case error
}

enum AppDiagnostics {
    private static let subsystem = Bundle.main.bundleIdentifier ?? "emileberhard.WisprClone"

    private static let publicDSN = "https://792ca3680d241b3eb52958d0dc0fffca@o4507843025305601.ingest.de.sentry.io/4511274815914064"
    private static var didBootstrap = false
    private static let osLogger = Logger(subsystem: subsystem, category: "Diagnostics")
    private static let logStore = AppDiagnosticsLogStore()
    private static let networkMonitor = NWPathMonitor()
    private static var networkPath = "unknown"

    static func bootstrap() {
        guard !didBootstrap else { return }
        didBootstrap = true

        let tags = defaultTags

        SentrySDK.start { options in
            options.dsn = publicDSN
            options.debug = false
            options.environment = isDebugBuild ? "debug" : "release"
            options.releaseName = releaseName
            options.attachStacktrace = true
            DiagnosticPrivacy.configure(options, tags: tags)
            options.enableLogs = true
            options.tracesSampleRate = 0.2
            options.configureProfiling = { @Sendable in
                $0.sessionSampleRate = 0.0
            }
        }

        SentrySDK.configureScope { scope in
            tags.forEach { scope.setTag(value: $0.value, key: $0.key) }
        }
        SystemDiagnostics.start()
        info(
            "Diagnostics bootstrapped",
            category: "app",
            metadata: [
                "release": releaseName,
                "environment": isDebugBuild ? "debug" : "release",
            ]
        )
        networkMonitor.pathUpdateHandler = { @Sendable path in
            let description = path.debugDescription
            Task { @MainActor in networkPathChanged(to: description) }
        }
        networkMonitor.start(queue: DispatchQueue(label: "emileberhard.WisprClone.network-path-monitor"))

        Task {
            while true {
                await logStore.enforceRetention()
                try await Task.sleep(for: .seconds(60 * 60))
            }
        }
    }

    private static func networkPathChanged(to description: String) {
        guard description != networkPath else { return }
        networkPath = description
        info("Network path changed", category: "network", metadata: ["network_path": description])
    }

    static func info(
        _ message: StaticString, category: String, metadata: [String: String] = [:], measurements: [String: Int] = [:]
    ) {
        record(level: .info, message: message.description, category: category, metadata: metadata, measurements: measurements)
    }

    static func warning(
        _ message: StaticString, category: String, metadata: [String: String] = [:], measurements: [String: Int] = [:]
    ) {
        record(level: .warning, message: message.description, category: category, metadata: metadata, measurements: measurements)
    }

    static func error(
        _ message: StaticString,
        category: String,
        metadata: [String: String] = [:],
        error: Error? = nil
    ) {
        let event = DiagnosticEvent(
            message: message,
            metadata: metadata.merging(["network_path": networkPath]) { old, _ in old },
            error: error
        )
        let message = event.message
        let diagnosticMetadata = event.metadata
        record(level: .error, message: message, category: category, metadata: diagnosticMetadata)

        let describe: @Sendable (Scope) -> Void = { scope in
            scope.setTag(value: category, key: "diagnostics.category")
            diagnosticMetadata.forEach { scope.setExtra(value: $0.value, key: $0.key) }
        }
        if let error = event.error {
            SentrySDK.capture(error: error, block: describe)
        } else {
            SentrySDK.capture(message: message, block: describe)
        }
    }

    static func openLogsFolder() {
        NSWorkspace.shared.activateFileViewerSelecting([logStore.folderURL])
    }

    static func copyRecentDiagnostics() {
        Task {
            let text = await logStore.recentText(maxLines: 1_000)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }

    private static func record(
        level: AppDiagnosticsLevel,
        message: String,
        category: String,
        metadata: [String: String],
        measurements: [String: Int] = [:]
    ) {
        var attributes: [String: Any] = metadata
        attributes.merge(measurements) { _, measurement in measurement }
        let metadata = metadata.merging(measurements.mapValues(String.init)) { _, measurement in measurement }
        let rendered = render(message: message, metadata: metadata)

        let breadcrumb = Breadcrumb()
        switch level {
        case .info:
            breadcrumb.level = .info
            osLogger.info("[\(category, privacy: .public)] \(rendered, privacy: .public)")
        case .warning:
            breadcrumb.level = .warning
            osLogger.warning("[\(category, privacy: .public)] \(rendered, privacy: .public)")
        case .error:
            breadcrumb.level = .error
            osLogger.error("[\(category, privacy: .public)] \(rendered, privacy: .public)")
        }

        breadcrumb.category = category
        breadcrumb.type = "debug"
        breadcrumb.message = message
        for (key, value) in attributes { breadcrumb.setData(value: value, key: key) }
        SentrySDK.addBreadcrumb(breadcrumb)

        if level == .warning {
            attributes["category"] = category
            SentrySDK.logger.warn(message, attributes: attributes)
        }

        let line = "\(Date().formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))) [\(level.rawValue.uppercased())] [\(category)] \(rendered)\n"
        Task { await logStore.append(line) }
    }

    private static func render(message: String, metadata: [String: String]) -> String {
        guard !metadata.isEmpty else { return message }
        let suffix = metadata
            .sorted(by: { $0.key < $1.key })
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: " ")
        return "\(message) \(suffix)"
    }

    private static var defaultTags: [String: String] {
        [
            "bundle_id": subsystem,
            "app_version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
            "build_number": Bundle.main.object(forInfoDictionaryKey: kCFBundleVersionKey as String) as? String ?? "unknown",
        ]
    }

    private static var releaseName: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        let build = Bundle.main.object(forInfoDictionaryKey: kCFBundleVersionKey as String) as? String ?? "unknown"
        return "\(subsystem)@\(version)+\(build)"
    }

    private static var isDebugBuild: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }
}

private actor AppDiagnosticsLogStore {
    let folderURL = URL.libraryDirectory.appending(path: "Logs/WisprClone", directoryHint: .isDirectory)

    private var currentURL: URL { folderURL.appending(path: "diagnostics.log") }
    private var previousURL: URL { folderURL.appending(path: "diagnostics.1.log") }
    private let logger = Logger(subsystem: "emileberhard.WisprClone", category: "Diagnostics")
    private let maximumFileSize = 25_000_000

    func append(_ line: String) {
        do {
            if !FileManager.default.fileExists(atPath: currentURL.path) {
                try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
                try Data().write(to: currentURL)
            }
            let file = try FileHandle(forWritingTo: currentURL)
            defer { try? file.close() }
            try file.seekToEnd()
            try file.write(contentsOf: Data(line.utf8))
        } catch {
            logger.error("Failed to append diagnostics log: \(DiagnosticError(error).metadata.description, privacy: .public)")
        }
    }

    func enforceRetention() {
        let dayAgo = Date.now.addingTimeInterval(-24 * 60 * 60)
        let keys: Set<URLResourceKey> = [.creationDateKey, .contentModificationDateKey, .fileSizeKey]
        do {
            for url in try FileManager.default.contentsOfDirectory(at: folderURL, includingPropertiesForKeys: Array(keys))
            where url.lastPathComponent.hasPrefix("diagnostics.") {
                let values = try url.resourceValues(forKeys: keys)
                if url.lastPathComponent != currentURL.lastPathComponent {
                    if values.contentModificationDate ?? .distantPast < dayAgo { try FileManager.default.removeItem(at: url) }
                } else if values.creationDate ?? .now < dayAgo || values.fileSize ?? 0 > maximumFileSize {
                    if FileManager.default.fileExists(atPath: previousURL.path) { try FileManager.default.removeItem(at: previousURL) }
                    try FileManager.default.moveItem(at: currentURL, to: previousURL)
                }
            }
        } catch {
            logger.error("Failed to rotate diagnostics logs: \(DiagnosticError(error).metadata.description, privacy: .public)")
        }
    }

    func recentText(maxLines: Int) -> String {
        let text = [previousURL, currentURL].compactMap { try? String(contentsOf: $0, encoding: .utf8) }.joined()
        guard !text.isEmpty else { return "No diagnostics log available." }
        return text.split(separator: "\n").suffix(maxLines).joined(separator: "\n")
    }
}
