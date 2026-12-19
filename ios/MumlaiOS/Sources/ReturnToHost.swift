import Observation
import UIKit

@MainActor
enum ReturnToHost {
    enum Route: String {
        case system
        case url
        case manual
    }

    private static let settle: Duration = .milliseconds(250)

    static func waitUntilReady(timeout: Duration, _ isReady: @escaping @MainActor @Sendable () -> Bool) async -> Bool {
        let watch = Task { @MainActor in
            for await ready in Observations(isReady) where ready { return true }
            return false
        }
        let timer = Task {
            try? await Task.sleep(for: timeout)
            watch.cancel()
        }
        let ready = await withTaskCancellationHandler { await watch.value } onCancel: { watch.cancel() }
        timer.cancel()
        guard ready else { return false }
        try? await Task.sleep(for: settle)
        return !Task.isCancelled && isReady()
    }

    static func open(bundleIdentifier: String?) async -> Route {
        if sendSystemBack() { return .system }
        for url in bundleIdentifier.map(HostApplicationReturnRoutes.urls(for:)) ?? [] where await UIApplication.shared.open(url) {
            return .url
        }
        return .manual
    }

    private static func sendSystemBack() -> Bool {
        let actionSelector = NSSelectorFromString("_systemNavigationAction")
        let sendSelector = NSSelectorFromString("sendResponseForDestination:")
        guard UIApplication.shared.responds(to: actionSelector),
              let action = UIApplication.shared.perform(actionSelector)?.takeUnretainedValue() as? NSObject,
              action.responds(to: NSSelectorFromString("destinations")),
              let destinations = action.value(forKey: "destinations") as? [NSNumber],
              destinations.contains(0),
              action.responds(to: sendSelector) else { return false }
        typealias Send = @convention(c) (NSObject, Selector, UInt) -> Bool
        let send = unsafeBitCast(action.method(for: sendSelector), to: Send.self)
        return send(action, sendSelector, 0)
    }
}
