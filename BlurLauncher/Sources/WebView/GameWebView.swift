import SwiftUI
import UIKit
import WebKit

@MainActor
enum WebViewDataCleaner {
    static func clearCachePreservingSaves() async {
        let cacheTypes: Set<String> = [
            WKWebsiteDataTypeDiskCache,
            WKWebsiteDataTypeMemoryCache,
            WKWebsiteDataTypeOfflineWebApplicationCache,
            WKWebsiteDataTypeFetchCache
        ]
        await WKWebsiteDataStore.default().removeData(
            ofTypes: cacheTypes,
            modifiedSince: Date.distantPast
        )
    }

    static func clearAllDataIncludingSaves() async {
        let allTypes = WKWebsiteDataStore.allWebsiteDataTypes()
        await WKWebsiteDataStore.default().removeData(
            ofTypes: allTypes,
            modifiedSince: Date.distantPast
        )
    }
}

struct GameWebView: UIViewRepresentable {
    let url: URL
    let reloadToken: UUID
    let logStore: LogStore
    let onLoadingStateChange: (Bool) -> Void

    private static let consoleHandlerName = "blurConsole"

    private static let consoleBridgeScript = """
    (function() {
        if (window.__blurConsoleInstalled) { return; }
        window.__blurConsoleInstalled = true;

        function serializeArg(arg) {
            if (arg === null) return 'null';
            if (arg === undefined) return 'undefined';
            if (typeof arg === 'string') return arg;
            if (arg instanceof Error) {
                return (arg.name || 'Error') + ': ' + (arg.message || '') + (arg.stack ? '\\n' + arg.stack : '');
            }
            try {
                return JSON.stringify(arg);
            } catch (e) {
                return String(arg);
            }
        }

        function post(level, args) {
            try {
                var parts = [];
                for (var i = 0; i < args.length; i++) {
                    parts.push(serializeArg(args[i]));
                }
                if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.blurConsole) {
                    window.webkit.messageHandlers.blurConsole.postMessage({
                        level: level,
                        message: parts.join(' ')
                    });
                }
            } catch (_) {}
        }

        ['log', 'info', 'warn', 'error'].forEach(function(method) {
            var original = console[method];
            console[method] = function() {
                post(method, arguments);
                if (typeof original === 'function') {
                    return original.apply(console, arguments);
                }
            };
        });

        window.addEventListener('error', function(event) {
            var details = event.message || 'Uncaught error';
            if (event.filename) {
                details += ' (' + event.filename + ':' + event.lineno + ':' + event.colno + ')';
            }
            post('error', [details]);
        });

        window.addEventListener('unhandledrejection', function(event) {
            var reason = event.reason ? serializeArg(event.reason) : 'Unhandled Promise rejection';
            post('error', ['UnhandledRejection: ' + reason]);
        });
    })();
    """

    func makeCoordinator() -> Coordinator {
        Coordinator(logStore: logStore, onLoadingStateChange: onLoadingStateChange)
    }

    func makeUIView(context: Context) -> WKWebView {
        let userContentController = WKUserContentController()
        let script = WKUserScript(
            source: Self.consoleBridgeScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        userContentController.addUserScript(script)

        let weakProxy = WeakScriptMessageHandler(delegate: context.coordinator)
        userContentController.add(weakProxy, name: Self.consoleHandlerName)

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.userContentController = userContentController
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsAirPlayForMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = false
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = false
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.isInspectable = true

        let scrollView = webView.scrollView
        scrollView.backgroundColor = .black
        scrollView.bounces = false
        scrollView.alwaysBounceVertical = false
        scrollView.alwaysBounceHorizontal = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 1.0
        scrollView.pinchGestureRecognizer?.isEnabled = false
        scrollView.delegate = context.coordinator

        context.coordinator.lastLoadedURL = url
        context.coordinator.lastReloadToken = reloadToken
        webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))

        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.onLoadingStateChange = onLoadingStateChange

        if context.coordinator.lastLoadedURL != url || context.coordinator.lastReloadToken != reloadToken {
            context.coordinator.lastLoadedURL = url
            context.coordinator.lastReloadToken = reloadToken
            webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        }
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.scrollView.delegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.consoleHandlerName)
    }

    // MARK: - Weak Proxy & Coordinator

    @MainActor
    private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
        weak var delegate: WKScriptMessageHandler?

        init(delegate: WKScriptMessageHandler) {
            self.delegate = delegate
        }

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            delegate?.userContentController(userContentController, didReceive: message)
        }
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, UIScrollViewDelegate, WKScriptMessageHandler {
        let logStore: LogStore
        var onLoadingStateChange: (Bool) -> Void
        var lastLoadedURL: URL?
        var lastReloadToken: UUID?
        private var startupRetryCount = 0

        init(logStore: LogStore, onLoadingStateChange: @escaping (Bool) -> Void) {
            self.logStore = logStore
            self.onLoadingStateChange = onLoadingStateChange
        }

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            guard let body = message.body as? [String: Any],
                  let text = body["message"] as? String else {
                return
            }

            let rawLevel = (body["level"] as? String ?? "log").lowercased()
            let level: LogLevel
            switch rawLevel {
            case "error":
                level = .error
            case "warn":
                level = .warning
            default:
                level = .info
            }

            logStore.append(level: level, source: .console, message: text)
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            nil
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            onLoadingStateChange(true)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            startupRetryCount = 0
            onLoadingStateChange(false)
        }

        func webView(
            _ webView: WKWebView,
            didFail navigation: WKNavigation!,
            withError error: Error
        ) {
            onLoadingStateChange(false)
            logNavigationErrorIfRelevant(error)
        }

        func webView(
            _ webView: WKWebView,
            didFailProvisionalNavigation navigation: WKNavigation!,
            withError error: Error
        ) {
            let nsError = error as NSError
            let isTransientConnectionError = nsError.domain == NSURLErrorDomain && (
                nsError.code == NSURLErrorCannotConnectToHost ||
                nsError.code == NSURLErrorNetworkConnectionLost
            )

            if isTransientConnectionError, startupRetryCount < 3, let targetURL = lastLoadedURL {
                startupRetryCount += 1
                Task { @MainActor [weak webView] in
                    try? await Task.sleep(for: .milliseconds(200))
                    webView?.load(URLRequest(url: targetURL, cachePolicy: .reloadIgnoringLocalCacheData))
                }
                return
            }

            onLoadingStateChange(false)
            logNavigationErrorIfRelevant(error)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            logStore.append(
                level: .error,
                source: .system,
                message: "Процесс WebKit был перезапущен системой (нехватка памяти). Перезагрузка..."
            )
            webView.reload()
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
                webView.load(URLRequest(url: url))
            }
            return nil
        }

        private func logNavigationErrorIfRelevant(_ error: Error) {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                return
            }
            logStore.append(
                level: .error,
                source: .system,
                message: "Ошибка загрузки WebView: \(error.localizedDescription)"
            )
        }
    }
}
