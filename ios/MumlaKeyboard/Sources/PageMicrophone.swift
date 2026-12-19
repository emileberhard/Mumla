import AVFAudio
import UIKit
import WebKit

@MainActor
final class PageMicrophone: NSObject {
    enum Failure: Error, Equatable {
        case pageUnavailable
        case noBuiltInMicrophone
        case openTimedOut
        case ended
    }

    struct Input: Equatable, Sendable {
        let id: String
        let label: String
    }

    static let origin = URL(string: "https://keyboard.mumla.esmadil.se/")!
    private static let openTimeout: Duration = .seconds(5)

    var onAudio: ((Int, Data) -> Void)?
    var onEnded: (() -> Void)?

    private var webView: WKWebView?
    private var loading: CheckedContinuation<Void, any Error>?
    private var isLoaded = false
    private var isOpen = false

    func warm(in host: UIView) {
        guard webView == nil else { return }
        let configuration = WKWebViewConfiguration()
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

    func open(in host: UIView, excluding unwanted: Set<String>, builtIn: String?) async throws -> Double {
        do {
            return try await openOnce(in: host, excluding: unwanted, builtIn: builtIn)
        } catch Failure.pageUnavailable {
            discard()
            return try await openOnce(in: host, excluding: unwanted, builtIn: builtIn)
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

    private func openOnce(in host: UIView, excluding unwanted: Set<String>, builtIn: String?) async throws -> Double {
        warm(in: host)
        try await loaded()
        let inputs = try await self.inputs()
        let chosen = Self.builtInInput(in: inputs, builtIn: builtIn, unwanted: unwanted)
        guard chosen != nil || inputs.allSatisfy({ $0.label.isEmpty }) else { throw Failure.noBuiltInMicrophone }
        var opened = try await openPage(deviceID: chosen?.id)
        if !Self.isBuiltIn(label: opened.label, builtIn: builtIn, unwanted: unwanted) {
            guard chosen == nil, let retry = Self.builtInInput(in: try await self.inputs(), builtIn: builtIn, unwanted: unwanted) else {
                await close()
                throw Failure.noBuiltInMicrophone
            }
            opened = try await openPage(deviceID: retry.id)
            guard Self.isBuiltIn(label: opened.label, builtIn: builtIn, unwanted: unwanted) else {
                await close()
                throw Failure.noBuiltInMicrophone
            }
        }
        return opened.sampleRate
    }

    private struct Opened: Sendable {
        let sampleRate: Double
        let label: String
    }

    private func openPage(deviceID: String?) async throws -> Opened {
        let opened = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Opened, any Error>) in
            let once = Once(continuation)
            Task { @MainActor in
                do { once.resume(with: .success(try await self.openCall(deviceID: deviceID))) }
                catch { once.resume(with: .failure(error)) }
            }
            Task { @MainActor in
                try? await Task.sleep(for: Self.openTimeout)
                if once.resume(with: .failure(Failure.openTimedOut)) { self.discard() }
            }
        }
        isOpen = true
        return opened
    }

    private func openCall(deviceID: String?) async throws -> Opened {
        let result = try await call("return await open(deviceId);", arguments: ["deviceId": deviceID ?? NSNull()])
        guard let values = result as? [String: Any], let rate = values["sampleRate"] as? Double, rate > 0 else { throw Failure.pageUnavailable }
        return Opened(sampleRate: rate, label: values["label"] as? String ?? "")
    }

    private func inputs() async throws -> [Input] {
        let values = try await call("return await inputs();") as? [[String: Any]] ?? []
        return values.compactMap { value in
            guard let id = value["id"] as? String else { return nil }
            return Input(id: id, label: value["label"] as? String ?? "")
        }
    }

    nonisolated static func builtInInput(in inputs: [Input], builtIn: String?, unwanted: Set<String>) -> Input? {
        inputs.first { isBuiltIn(label: $0.label, builtIn: builtIn, unwanted: unwanted) }
    }

    nonisolated static func isBuiltIn(label: String, builtIn: String?, unwanted: Set<String>) -> Bool {
        guard !label.isEmpty else { return false }
        if let builtIn { return label == builtIn }
        return !unwanted.contains(label)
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
            guard let sequence = message["sequence"] as? Int, let encoded = message["pcm"] as? String,
                  let pcm = Data(base64Encoded: encoded) else { return }
            onAudio?(sequence, pcm)
        case "ended":
            onEnded?()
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
        if wasOpen { onEnded?() }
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
