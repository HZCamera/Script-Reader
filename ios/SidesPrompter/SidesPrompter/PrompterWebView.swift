import SwiftUI
import UIKit
import WebKit

/// Shows the bundled web app and connects it to the native speech engine.
struct PrompterWebView: UIViewRepresentable {
    func makeCoordinator() -> Bridge { Bridge() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // Pages load from app://local/..., served from the app bundle (BundleSchemeHandler).
        // A real origin keeps saved sides (localStorage) and the PDF reader's worker working.
        config.setURLSchemeHandler(BundleSchemeHandler(), forURLScheme: "app")
        config.userContentController.add(context.coordinator, name: "native")
        config.allowsInlineMediaPlayback = true

        let web = WKWebView(frame: .zero, configuration: config)
        web.isOpaque = false
        web.backgroundColor = .systemBackground
        web.scrollView.backgroundColor = .systemBackground
        // The page handles the notch and home indicator itself (viewport-fit=cover).
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.allowsBackForwardNavigationGestures = false
        if #available(iOS 16.4, *) {
            web.isInspectable = true   // lets Safari's Web Inspector debug the page on a Mac
        }
        context.coordinator.webView = web
        if let url = URL(string: "app://local/index.html") {
            web.load(URLRequest(url: url))
        }
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

/// Serves files from the app bundle for app://local/... requests.
/// Paths are flattened: app://local/lib/pdf.min.js is the bundled pdf.min.js.
final class BundleSchemeHandler: NSObject, WKURLSchemeHandler {
    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else { return }
        var file = (url.path as NSString).lastPathComponent
        if file.isEmpty || file == "/" { file = "index.html" }
        let name = (file as NSString).deletingPathExtension
        let ext = (file as NSString).pathExtension

        guard let fileURL = Bundle.main.url(forResource: name, withExtension: ext),
              let data = try? Data(contentsOf: fileURL) else {
            urlSchemeTask.didFailWithError(NSError(domain: NSURLErrorDomain, code: NSURLErrorFileDoesNotExist))
            return
        }
        let headers = [
            "Content-Type": Self.mimeType(for: ext),
            "Content-Length": String(data.count),
            "Access-Control-Allow-Origin": "*",
            "Cache-Control": "no-cache"
        ]
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers) else {
            urlSchemeTask.didFailWithError(NSError(domain: NSURLErrorDomain, code: NSURLErrorUnknown))
            return
        }
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}

    private static func mimeType(for ext: String) -> String {
        switch ext.lowercased() {
        case "html": return "text/html; charset=utf-8"
        case "js", "mjs": return "application/javascript"
        case "css": return "text/css"
        case "json": return "application/json"
        case "png": return "image/png"
        case "svg": return "image/svg+xml"
        default: return "application/octet-stream"
        }
    }
}

/// Messages between the page and Swift.
/// Page -> app:  {cmd: "start", contextual: [...]}, {cmd: "stop"}, {cmd: "haptic"}, {cmd: "awake", on: Bool}, {cmd: "ready"}
/// App -> page:  window.__native({type: "start" | "result" | "level" | "route" | "status" | "error" | "end", ...})
final class Bridge: NSObject, WKScriptMessageHandler {
    weak var webView: WKWebView?
    private let haptic = UINotificationFeedbackGenerator()
    private lazy var speech: SpeechEngine = {
        let engine = SpeechEngine()
        engine.onEvent = { [weak self] event in
            self?.send(event)
        }
        return engine
    }()

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let cmd = body["cmd"] as? String else { return }
        switch cmd {
        case "start":
            let words = body["contextual"] as? [String] ?? []
            speech.start(contextual: words)
        case "stop":
            speech.stop()
        case "haptic":
            haptic.prepare()
            haptic.notificationOccurred(.warning)
        case "awake":
            UIApplication.shared.isIdleTimerDisabled = (body["on"] as? Bool) ?? false
        case "ready":
            speech.reportRoute()
        default:
            break
        }
    }

    /// Safe to call from any thread.
    nonisolated func send(_ event: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: event),
              let json = String(data: data, encoding: .utf8) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.webView?.evaluateJavaScript("window.__native&&window.__native(\(json))", completionHandler: nil)
        }
    }
}
