import AVFAudio
import UIKit
import WebKit

@MainActor
final class PageMicrophone: NSObject {
    enum Failure: Error, Equatable {
        case pageUnavailable
        case noBuiltInMicrophone
        case openTimedOut
    }

    struct Input: Equatable, Sendable {
        let id: String
        let label: String
    }

    static let origin = URL(string: "https://keyboard.mumla.esmadil.se/")!
    private static let openTimeout: Duration = .seconds(5)

    struct Opened: Sendable {
        let sampleRate: Double
        let generation: Int
    }

    var onAudio: ((_ generation: Int, _ sequence: Int, _ pcm: Data) -> Void)?
    var onEnded: ((_ generation: Int) -> Void)?

    private var webView: WKWebView?
    private var loading: CheckedContinuation<Void, any Error>?
    private var isLoaded = false
    private var isOpen = false
    private var moved = false
    private var generation = 0

    func warm(in host: UIView) {
        if let webView {
            if webView.superview !== host {
                moved = true
                host.addSubview(webView)
            }
            return
        }
        let configuration = WKWebViewConfiguration()
#if DEBUG && MUMLA_KEYBOARD_CAPTURE_TEST
        KeyboardViewController.useSyntheticInput(configuration.preferences)
#endif
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.userContentController.add(WeakMessageHandler(self), name: "microphone")
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: configuration)
        webView.alpha = 0.01
        webView.isUserInteractionEnabled = false
        webView.accessibilityElementsHidden = true
        webView.uiDelegate = self
        webView.navigationDelegate = self
        host.addSubview(webView)
        self.webView = webView
        isLoaded = false
        guard let page = Bundle.main.url(forResource: "PageMicrophone", withExtension: "html"),
              let html = try? String(contentsOf: page, encoding: .utf8) else { return }
        webView.loadHTMLString(html, baseURL: Self.origin)
    }

    func discard() {
        loading?.resume(throwing: Failure.pageUnavailable)
        loading = nil
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "microphone")
        webView?.removeFromSuperview()
        webView = nil
        isLoaded = false
        isOpen = false
    }

    func open(in host: UIView, builtIn: String) async throws -> Opened {
        do {
            return try await withinOpenTimeout { try await self.openOnce(in: host, builtIn: builtIn) }
        } catch Failure.pageUnavailable {
            discard()
            return try await withinOpenTimeout { try await self.openOnce(in: host, builtIn: builtIn) }
        }
    }

    func reopenIfMoved() async {
        guard isOpen, moved else { return }
        moved = false
        let reopening = generation
        do {
            _ = try await call("await reopen(); return 0;")
            CrashReporting.breadcrumb("Keyboard microphone reopened after a view change", category: "keyboard_capture")
        } catch {
            if isOpen, generation == reopening { onEnded?(reopening) }
        }
    }

    func flush() async -> Int {
        guard isOpen, let result = try? await call("return await flush();") as? Int else { return 0 }
        return result
    }

    func close() async {
        guard isOpen else { return }
        isOpen = false
        _ = try? await call("await close(); return 0;")
    }

    private func openOnce(in host: UIView, builtIn: String) async throws -> Opened {
        warm(in: host)
        try await loaded()
        let chosen = try await inputs().first { $0.label == builtIn }
        var opened = try await openPage(deviceID: chosen?.id)
        if opened.label != builtIn {
            guard chosen == nil, let retry = try await inputs().first(where: { $0.label == builtIn }) else {
                await close()
                throw Failure.noBuiltInMicrophone
            }
            opened = try await openPage(deviceID: retry.id)
            guard opened.label == builtIn else {
                await close()
                throw Failure.noBuiltInMicrophone
            }
        }
        return Opened(sampleRate: opened.sampleRate, generation: opened.generation)
    }

    private struct PageOpened: Sendable {
        let sampleRate: Double
        let label: String
        let generation: Int
    }

    private func withinOpenTimeout<Value: Sendable>(_ operation: @escaping @MainActor () async throws -> Value) async throws -> Value {
        let work = Task { @MainActor in try await operation() }
        let result = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Value, any Error>) in
            let once = Once(continuation)
            Task { @MainActor in once.resume(with: await work.result) }
            Task { @MainActor in
                try? await Task.sleep(for: Self.openTimeout)
                if once.resume(with: .failure(Failure.openTimedOut)) {
                    work.cancel()
                    self.discard()
                }
            }
        }
        return result
    }

    private func openPage(deviceID: String?) async throws -> PageOpened {
        generation += 1
        moved = false
        let opening = generation
        let result = try await call("return await open(deviceId, generation, 0);", arguments: ["deviceId": deviceID ?? NSNull(), "generation": opening])
        guard let values = result as? [String: Any], let rate = values["sampleRate"] as? Double, rate > 0 else { throw Failure.pageUnavailable }
        isOpen = true
        if Task.isCancelled {
            await close()
            throw CancellationError()
        }
        return PageOpened(sampleRate: rate, label: values["label"] as? String ?? "", generation: opening)
    }

    private func inputs() async throws -> [Input] {
        let values = try await call("return await inputs();") as? [[String: Any]] ?? []
        return values.compactMap { value in
            guard let id = value["id"] as? String else { return nil }
            return Input(id: id, label: value["label"] as? String ?? "")
        }
    }

    private func loaded() async throws {
        guard !isLoaded else { return }
        guard webView != nil else { throw Failure.pageUnavailable }
        try await withCheckedThrowingContinuation { continuation in
            loading?.resume(throwing: Failure.pageUnavailable)
            loading = continuation
        }
    }

    private func call(_ script: String, arguments: [String: Any] = [:]) async throws -> Any? {
        guard let webView else { throw Failure.pageUnavailable }
        do {
            return try await webView.callAsyncJavaScript(script, arguments: arguments, contentWorld: .page)
        } catch let error as WKError where error.code == .webContentProcessTerminated || error.code == .webViewInvalidated {
            throw Failure.pageUnavailable
        }
    }

    fileprivate func receive(_ body: Any) {
        guard let message = body as? [String: Any], let type = message["type"] as? String else { return }
        switch type {
        case "audio":
            guard let generation = message["generation"] as? Int, let sequence = message["sequence"] as? Int,
                  let encoded = message["pcm"] as? String, let pcm = Data(base64Encoded: encoded) else { return }
            onAudio?(generation, sequence, pcm)
        case "ended":
            guard let generation = message["generation"] as? Int else { return }
            onEnded?(generation)
        default:
            break
        }
    }
}

extension PageMicrophone: WKUIDelegate {
    func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin, initiatedBy frame: WKFrameInfo,
                 type: WKMediaCaptureType) async -> WKPermissionDecision {
        guard frame.isMainFrame, type == .microphone, origin.protocol == "https", origin.host == Self.origin.host() else { return .deny }
        return .grant
    }
}

extension PageMicrophone: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoaded = true
        loading?.resume()
        loading = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        loading?.resume(throwing: Failure.pageUnavailable)
        loading = nil
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        let wasOpen = isOpen
        discard()
        if wasOpen { onEnded?(generation) }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        navigationAction.request.url?.host() == Self.origin.host() || navigationAction.request.url?.scheme == "about" ? .allow : .cancel
    }
}

@MainActor
private final class Once<Value: Sendable> {
    private var continuation: CheckedContinuation<Value, any Error>?

    init(_ continuation: CheckedContinuation<Value, any Error>) {
        self.continuation = continuation
    }

    @discardableResult func resume(with result: Result<Value, any Error>) -> Bool {
        guard let continuation else { return false }
        self.continuation = nil
        continuation.resume(with: result)
        return true
    }
}

private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var target: PageMicrophone?

    init(_ target: PageMicrophone) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.receive(message.body)
    }
}
