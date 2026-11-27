import SwiftUI
import WebKit
import UIKit

struct WebPopupSession: Identifiable {
    let id = UUID()
    let webView: WKWebView
}

@MainActor
final class ClaudeWebController: NSObject, ObservableObject {
    @Published var isLoading = true
    @Published var estimatedProgress: Double = 0
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var currentURL: URL?
    @Published var popupSession: WebPopupSession?
    @Published var loadError: String?
    @Published var downloadedFileURL: URL?
    @Published var outOfDateNoticeDetected = false

    weak var mainWebView: WKWebView?
    private var progressObs: NSKeyValueObservation?
    private var canGoBackObs: NSKeyValueObservation?
    private var canGoForwardObs: NSKeyValueObservation?
    private var urlObs: NSKeyValueObservation?

    static let homeURL = URL(string: "https://claude.ai")!
    private static let cacheFlushVersionKey = "claude16_web_cache_flushed_v102"

    func configureObservers(for webView: WKWebView) {
        self.mainWebView = webView
        progressObs = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
            Task { @MainActor in
                self?.estimatedProgress = wv.estimatedProgress
            }
        }
        canGoBackObs = webView.observe(\.canGoBack, options: [.new]) { [weak self] wv, _ in
            Task { @MainActor in
                self?.canGoBack = wv.canGoBack
            }
        }
        canGoForwardObs = webView.observe(\.canGoForward, options: [.new]) { [weak self] wv, _ in
            Task { @MainActor in
                self?.canGoForward = wv.canGoForward
            }
        }
        urlObs = webView.observe(\.url, options: [.new]) { [weak self] wv, _ in
            Task { @MainActor in
                self?.currentURL = wv.url
            }
        }
    }

    func initialLoadIfNeeded(webView: WKWebView, preset: WebUserAgentPreset) {
        Task { @MainActor in
            if !UserDefaults.standard.bool(forKey: Self.cacheFlushVersionKey) {
                UserDefaults.standard.set(true, forKey: Self.cacheFlushVersionKey)
                await clearHTTPAndServiceWorkerCaches()
            }
            webView.customUserAgent = preset.userAgentString
            var req = URLRequest(url: Self.homeURL, cachePolicy: .reloadRevalidatingCacheData, timeoutInterval: 45)
            req.setValue(preset.userAgentString, forHTTPHeaderField: "User-Agent")
            webView.load(req)
        }
    }

    func reload() {
        loadError = nil
        outOfDateNoticeDetected = false
        if mainWebView?.url == nil {
            loadHome()
        } else {
            mainWebView?.reloadFromOrigin()
        }
    }

    func loadHome() {
        loadError = nil
        outOfDateNoticeDetected = false
        let req = URLRequest(url: Self.homeURL, cachePolicy: .reloadRevalidatingCacheData, timeoutInterval: 45)
        mainWebView?.load(req)
    }

    func goBack() {
        mainWebView?.goBack()
    }

    func goForward() {
        mainWebView?.goForward()
    }

    func applyUserAgent(_ preset: WebUserAgentPreset, reloadPage: Bool = true) {
        guard let wv = mainWebView else { return }
        wv.configuration.defaultWebpagePreferences.preferredContentMode = preset.isDesktop ? .desktop : .mobile
        wv.customUserAgent = preset.userAgentString
        if reloadPage {
            outOfDateNoticeDetected = false
            Task {
                await clearHTTPAndServiceWorkerCaches()
                wv.load(URLRequest(url: Self.homeURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45))
            }
        }
    }

    /// Flushes cached scripts & ServiceWorkers without signing out cookies.
    func clearHTTPAndServiceWorkerCaches() async {
        let dataStore = WKWebsiteDataStore.default()
        let cacheTypes: Set<String> = [
            WKWebsiteDataTypeDiskCache,
            WKWebsiteDataTypeMemoryCache,
            WKWebsiteDataTypeFetchCache,
            WKWebsiteDataTypeOfflineWebApplicationCache,
            WKWebsiteDataTypeServiceWorkerRegistrations
        ]
        let records = await dataStore.dataRecords(ofTypes: cacheTypes)
        await dataStore.removeData(ofTypes: cacheTypes, for: records)
    }

    func clearCacheAndReload() async {
        await clearHTTPAndServiceWorkerCaches()
        loadHome()
    }

    func clearWebsiteData() async {
        let dataStore = WKWebsiteDataStore.default()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let records = await dataStore.dataRecords(ofTypes: types)
        await dataStore.removeData(ofTypes: types, for: records)
        loadHome()
    }
}

struct ClaudeWebViewRepresentable: UIViewRepresentable {
    @ObservedObject var controller: ClaudeWebController
    let userAgentPreset: WebUserAgentPreset

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        config.applicationNameForUserAgent = nil
        config.preferences.javaScriptCanOpenWindowsAutomatically = true

        let prefs = WKWebpagePreferences()
        prefs.allowsContentJavaScript = true
        prefs.preferredContentMode = userAgentPreset.isDesktop ? .desktop : .mobile
        config.defaultWebpagePreferences = prefs

        // Inject modern ES2023-2026 & WebKit polyfills at document start across all frames
        // so modern claude.ai & OAuth bundles run cleanly inside iOS 16 WebKit.
        let polyfillScript = WKUserScript(
            source: Self.modernWebKitPolyfillsJS,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        config.userContentController.addUserScript(polyfillScript)

        // Prevent white/dark tap flash
        let polishJS = """
        (function() {
            var style = document.createElement('style');
            style.textContent = 'html, body { -webkit-tap-highlight-color: transparent; }';
            (document.head || document.documentElement).appendChild(style);
        })();
        """
        let polishScript = WKUserScript(source: polishJS, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        config.userContentController.addUserScript(polishScript)

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = ClaudeColors.uiBackground
        webView.scrollView.backgroundColor = ClaudeColors.uiBackground
        webView.allowsBackForwardNavigationGestures = true
        webView.customUserAgent = userAgentPreset.userAgentString
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator

        context.coordinator.lastAppliedPreset = userAgentPreset
        controller.configureObservers(for: webView)
        controller.initialLoadIfNeeded(webView: webView, preset: userAgentPreset)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        if context.coordinator.lastAppliedPreset != userAgentPreset {
            context.coordinator.lastAppliedPreset = userAgentPreset
            controller.applyUserAgent(userAgentPreset, reloadPage: true)
        } else if webView.customUserAgent != userAgentPreset.userAgentString {
            webView.customUserAgent = userAgentPreset.userAgentString
        }
    }

    // MARK: - iOS 16 WebKit JS Polyfills

    private static let modernWebKitPolyfillsJS = #"""
    (function() {
        'use strict';
        try {
            if (!Object.hasOwn) {
                Object.defineProperty(Object, 'hasOwn', {
                    value: function(o, k) { return Object.prototype.hasOwnProperty.call(o, k); },
                    configurable: true, writable: true
                });
            }
            if (!Object.groupBy) {
                Object.defineProperty(Object, 'groupBy', {
                    value: function(items, cb) {
                        var obj = Object.create(null);
                        var idx = 0;
                        for (var item of items) {
                            var key = cb(item, idx++);
                            if (!Object.prototype.hasOwnProperty.call(obj, key)) obj[key] = [];
                            obj[key].push(item);
                        }
                        return obj;
                    },
                    configurable: true, writable: true
                });
            }
            if (typeof Map !== 'undefined' && !Map.groupBy) {
                Object.defineProperty(Map, 'groupBy', {
                    value: function(items, cb) {
                        var map = new Map();
                        var idx = 0;
                        for (var item of items) {
                            var key = cb(item, idx++);
                            var arr = map.get(key);
                            if (!arr) { arr = []; map.set(key, arr); }
                            arr.push(item);
                        }
                        return map;
                    },
                    configurable: true, writable: true
                });
            }
            if (typeof Promise !== 'undefined') {
                if (!Promise.withResolvers) {
                    Promise.withResolvers = function() {
                        var resolve, reject;
                        var promise = new this(function(res, rej) { resolve = res; reject = rej; });
                        return { promise: promise, resolve: resolve, reject: reject };
                    };
                }
                if (!Promise.try) {
                    Promise.try = function(fn) {
                        var args = Array.prototype.slice.call(arguments, 1);
                        return new this(function(res) { res(fn.apply(undefined, args)); });
                    };
                }
            }
            var arrProto = Array.prototype;
            if (!arrProto.toReversed) {
                Object.defineProperty(arrProto, 'toReversed', {
                    value: function() { return this.slice().reverse(); },
                    configurable: true, writable: true
                });
            }
            if (!arrProto.toSorted) {
                Object.defineProperty(arrProto, 'toSorted', {
                    value: function(cmp) { return this.slice().sort(cmp); },
                    configurable: true, writable: true
                });
            }
            if (!arrProto.toSpliced) {
                Object.defineProperty(arrProto, 'toSpliced', {
                    value: function(start, deleteCount) {
                        var copy = this.slice();
                        var items = Array.prototype.slice.call(arguments, 2);
                        copy.splice.apply(copy, [start, deleteCount === undefined ? copy.length : deleteCount].concat(items));
                        return copy;
                    },
                    configurable: true, writable: true
                });
            }
            if (!arrProto.with) {
                Object.defineProperty(arrProto, 'with', {
                    value: function(index, val) {
                        var len = this.length >>> 0;
                        var rel = index < 0 ? len + index : index;
                        if (rel < 0 || rel >= len) throw new RangeError('Invalid index');
                        var copy = this.slice();
                        copy[rel] = val;
                        return copy;
                    },
                    configurable: true, writable: true
                });
            }
            if (!arrProto.findLast) {
                Object.defineProperty(arrProto, 'findLast', {
                    value: function(pred, thisArg) {
                        for (var i = this.length - 1; i >= 0; i--) {
                            if (pred.call(thisArg, this[i], i, this)) return this[i];
                        }
                        return undefined;
                    },
                    configurable: true, writable: true
                });
            }
            if (!arrProto.findLastIndex) {
                Object.defineProperty(arrProto, 'findLastIndex', {
                    value: function(pred, thisArg) {
                        for (var i = this.length - 1; i >= 0; i--) {
                            if (pred.call(thisArg, this[i], i, this)) return i;
                        }
                        return -1;
                    },
                    configurable: true, writable: true
                });
            }
            var strProto = String.prototype;
            if (!strProto.isWellFormed) {
                Object.defineProperty(strProto, 'isWellFormed', {
                    value: function() {
                        var s = String(this);
                        for (var i = 0; i < s.length; i++) {
                            var c = s.charCodeAt(i);
                            if (c >= 0xD800 && c <= 0xDBFF) {
                                var n = s.charCodeAt(i + 1);
                                if (!(n >= 0xDC00 && n <= 0xDFFF)) return false;
                                i++;
                            } else if (c >= 0xDC00 && c <= 0xDFFF) {
                                return false;
                            }
                        }
                        return true;
                    },
                    configurable: true, writable: true
                });
            }
            if (!strProto.toWellFormed) {
                Object.defineProperty(strProto, 'toWellFormed', {
                    value: function() {
                        var s = String(this), out = '';
                        for (var i = 0; i < s.length; i++) {
                            var c = s.charCodeAt(i);
                            if (c >= 0xD800 && c <= 0xDBFF) {
                                var n = s.charCodeAt(i + 1);
                                if (n >= 0xDC00 && n <= 0xDFFF) { out += s[i] + s[i + 1]; i++; }
                                else { out += '\uFFFD'; }
                            } else if (c >= 0xDC00 && c <= 0xDFFF) {
                                out += '\uFFFD';
                            } else {
                                out += s[i];
                            }
                        }
                        return out;
                    },
                    configurable: true, writable: true
                });
            }
            if (typeof Set !== 'undefined') {
                var sp = Set.prototype;
                if (!sp.union) sp.union = function(other) { var r = new Set(this); for (var v of other) r.add(v); return r; };
                if (!sp.intersection) sp.intersection = function(other) {
                    var o = other instanceof Set ? other : new Set(other);
                    var r = new Set();
                    for (var v of this) if (o.has(v)) r.add(v);
                    return r;
                };
                if (!sp.difference) sp.difference = function(other) {
                    var o = other instanceof Set ? other : new Set(other);
                    var r = new Set(this);
                    for (var v of o) r.delete(v);
                    return r;
                };
                if (!sp.symmetricDifference) sp.symmetricDifference = function(other) {
                    var o = other instanceof Set ? other : new Set(other);
                    var r = new Set(this);
                    for (var v of o) { if (r.has(v)) r.delete(v); else r.add(v); }
                    return r;
                };
                if (!sp.isSubsetOf) sp.isSubsetOf = function(other) {
                    var o = other instanceof Set ? other : new Set(other);
                    for (var v of this) if (!o.has(v)) return false;
                    return true;
                };
                if (!sp.isSupersetOf) sp.isSupersetOf = function(other) {
                    for (var v of other) if (!this.has(v)) return false;
                    return true;
                };
                if (!sp.isDisjointFrom) sp.isDisjointFrom = function(other) {
                    var o = other instanceof Set ? other : new Set(other);
                    for (var v of this) if (o.has(v)) return false;
                    return true;
                };
            }
            if (typeof RegExp !== 'undefined' && !RegExp.escape) {
                RegExp.escape = function(str) {
                    return String(str).replace(/[\\^$.*+?()[\]{}|\/]/g, '\\$&');
                };
            }
            if (typeof URL !== 'undefined') {
                if (!URL.canParse) {
                    URL.canParse = function(url, base) {
                        try { base !== undefined ? new URL(url, base) : new URL(url); return true; }
                        catch (_) { return false; }
                    };
                }
                if (!URL.parse) {
                    URL.parse = function(url, base) {
                        try { return base !== undefined ? new URL(url, base) : new URL(url); }
                        catch (_) { return null; }
                    };
                }
            }
            if (typeof AbortSignal !== 'undefined') {
                if (!AbortSignal.any) {
                    AbortSignal.any = function(signals) {
                        var ctrl = new AbortController();
                        for (var s of signals) {
                            if (s && s.aborted) { ctrl.abort(s.reason); return ctrl.signal; }
                            if (s) s.addEventListener('abort', function(e) { ctrl.abort(e.target.reason); }, { once: true });
                        }
                        return ctrl.signal;
                    };
                }
                if (!AbortSignal.timeout) {
                    AbortSignal.timeout = function(ms) {
                        var ctrl = new AbortController();
                        setTimeout(function() { ctrl.abort(new DOMException('The operation timed out.', 'TimeoutError')); }, ms);
                        return ctrl.signal;
                    };
                }
            }
            if (typeof window !== 'undefined' && !window.requestIdleCallback) {
                window.requestIdleCallback = function(cb, opts) {
                    var start = Date.now();
                    return setTimeout(function() {
                        cb({ didTimeout: false, timeRemaining: function() { return Math.max(0, 50 - (Date.now() - start)); } });
                    }, (opts && opts.timeout) ? Math.min(opts.timeout, 16) : 1);
                };
                window.cancelIdleCallback = function(id) { clearTimeout(id); };
            }
            if (typeof globalThis !== 'undefined' && !globalThis.scheduler) {
                globalThis.scheduler = {
                    yield: function() { return new Promise(function(res) { setTimeout(res, 0); }); },
                    postTask: function(fn) { return Promise.resolve().then(fn); }
                };
            } else if (typeof globalThis !== 'undefined' && globalThis.scheduler && !globalThis.scheduler.yield) {
                globalThis.scheduler.yield = function() { return new Promise(function(res) { setTimeout(res, 0); }); };
            }
            if (typeof Intl !== 'undefined' && !Intl.DurationFormat) {
                Intl.DurationFormat = function() {
                    this.format = function(dur) {
                        if (!dur) return '';
                        var parts = [];
                        if (dur.hours) parts.push(dur.hours + 'h');
                        if (dur.minutes) parts.push(dur.minutes + 'm');
                        if (dur.seconds) parts.push(dur.seconds + 's');
                        return parts.join(' ') || '0s';
                    };
                };
            }
            if (typeof crypto !== 'undefined' && !crypto.randomUUID) {
                crypto.randomUUID = function() {
                    return '10000000-1000-4000-8000-100000000000'.replace(/[018]/g, function(c) {
                        return (c ^ (crypto.getRandomValues(new Uint8Array(1))[0] & (15 >> (c / 4)))).toString(16);
                    });
                };
            }
        } catch (e) {}
    })();
    """#

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
        let controller: ClaudeWebController
        var lastAppliedPreset: WebUserAgentPreset?
        private var pendingDownloadURL: URL?

        private let inAppHostSuffixes = [
            "claude.ai",
            "claude.com",
            "anthropic.com",
            "claudeusercontent.com",
            "google.com",
            "googleapis.com",
            "gstatic.com",
            "googleusercontent.com",
            "apple.com",
            "icloud.com",
            "cloudflare.com",
            "turnstile.com",
            "auth0.com",
            "okta.com",
            "workos.com",
            "stytch.com",
            "microsoftonline.com",
            "live.com",
            "stripe.com",
            "hcaptcha.com",
            "recaptcha.net",
            "arkoselabs.com"
        ]

        init(controller: ClaudeWebController) {
            self.controller = controller
        }

        private func shouldStayInApp(url: URL) -> Bool {
            guard let host = url.host?.lowercased() else {
                return url.scheme == "about" || url.scheme == "blob" || url.scheme == "data"
            }
            return inAppHostSuffixes.contains { suffix in
                host == suffix || host.hasSuffix("." + suffix)
            }
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            Task { @MainActor in
                controller.isLoading = true
                controller.loadError = nil
                controller.outOfDateNoticeDetected = false
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Task { @MainActor in
                controller.isLoading = false
            }
            webView.evaluateJavaScript(
                "(document.body && document.body.innerText ? document.body.innerText.toLowerCase().includes('software is out of date') : false)"
            ) { [weak self] result, _ in
                if let matched = result as? Bool, matched {
                    Task { @MainActor in
                        self?.controller.outOfDateNoticeDetected = true
                    }
                }
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            handleError(error)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            handleError(error)
        }

        private func handleError(_ error: Error) {
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled { return }
            if nsErr.domain == "WebKitErrorDomain" && nsErr.code == 102 { return }
            Task { @MainActor in
                controller.isLoading = false
                controller.loadError = error.localizedDescription
                SoundPlayer.shared.play("disconnected")
            }
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.allow)
                return
            }

            let scheme = (url.scheme ?? "").lowercased()
            if scheme != "http" && scheme != "https" && scheme != "about" && scheme != "blob" && scheme != "data" {
                UIApplication.shared.open(url)
                decisionHandler(.cancel)
                return
            }

            let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
            if isMainFrame && navigationAction.navigationType == .linkActivated && !shouldStayInApp(url: url) {
                UIApplication.shared.open(url)
                decisionHandler(.cancel)
                return
            }

            if navigationAction.shouldPerformDownload {
                decisionHandler(.download)
                return
            }

            decisionHandler(.allow)
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationResponse: WKNavigationResponse,
            decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
        ) {
            if !navigationResponse.canShowMIMEType {
                decisionHandler(.download)
            } else {
                decisionHandler(.allow)
            }
        }

        func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
            download.delegate = self
        }

        func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
            download.delegate = self
        }

        // MARK: - WKDownloadDelegate

        func download(
            _ download: WKDownload,
            decideDestinationUsing response: URLResponse,
            suggestedFilename: String,
            completionHandler: @escaping (URL?) -> Void
        ) {
            let safeName = suggestedFilename.isEmpty ? "claude-export" : suggestedFilename
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(UUID().uuidString)-\(safeName)")
            pendingDownloadURL = dest
            completionHandler(dest)
        }

        func downloadDidFinish(_ download: WKDownload) {
            guard let url = pendingDownloadURL else { return }
            pendingDownloadURL = nil
            Task { @MainActor in
                controller.downloadedFileURL = url
            }
        }

        func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
            pendingDownloadURL = nil
        }

        // MARK: - WKUIDelegate (OAuth Popups + JS Dialogs)

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            guard let url = navigationAction.request.url else { return nil }

            if !shouldStayInApp(url: url) {
                UIApplication.shared.open(url)
                return nil
            }

            let popupWV = WKWebView(frame: .zero, configuration: configuration)
            popupWV.customUserAgent = webView.customUserAgent
            popupWV.backgroundColor = ClaudeColors.uiBackground
            popupWV.uiDelegate = self
            popupWV.navigationDelegate = self

            Task { @MainActor in
                controller.popupSession = WebPopupSession(webView: popupWV)
            }
            return popupWV
        }

        func webViewDidClose(_ webView: WKWebView) {
            Task { @MainActor in
                if controller.popupSession?.webView === webView {
                    controller.popupSession = nil
                }
            }
        }

        func webView(
            _ webView: WKWebView,
            runJavaScriptAlertPanelWithMessage message: String,
            initiatedByFrame frame: WKFrameInfo,
            completionHandler: @escaping () -> Void
        ) {
            presentAlert(
                title: "Claude",
                message: message,
                actions: [
                    UIAlertAction(title: "OK", style: .default) { _ in completionHandler() }
                ],
                fallback: completionHandler
            )
        }

        func webView(
            _ webView: WKWebView,
            runJavaScriptConfirmPanelWithMessage message: String,
            initiatedByFrame frame: WKFrameInfo,
            completionHandler: @escaping (Bool) -> Void
        ) {
            presentAlert(
                title: "Claude",
                message: message,
                actions: [
                    UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(false) },
                    UIAlertAction(title: "Confirm", style: .default) { _ in completionHandler(true) }
                ],
                fallback: { completionHandler(false) }
            )
        }

        func webView(
            _ webView: WKWebView,
            runJavaScriptTextInputPanelWithPrompt prompt: String,
            defaultText: String?,
            initiatedByFrame frame: WKFrameInfo,
            completionHandler: @escaping (String?) -> Void
        ) {
            guard let vc = topViewController() else {
                completionHandler(nil)
                return
            }
            let alert = UIAlertController(title: "Claude", message: prompt, preferredStyle: .alert)
            alert.addTextField { tf in
                tf.text = defaultText
            }
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in
                completionHandler(nil)
            })
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
                completionHandler(alert.textFields?.first?.text)
            })
            vc.present(alert, animated: true)
        }

        private func presentAlert(
            title: String,
            message: String,
            actions: [UIAlertAction],
            fallback: () -> Void
        ) {
            guard let vc = topViewController() else {
                fallback()
                return
            }
            let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
            actions.forEach { alert.addAction($0) }
            vc.present(alert, animated: true)
        }

        private func topViewController() -> UIViewController? {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let windows = scenes.flatMap { $0.windows }
            let keyWindow = windows.first { $0.isKeyWindow } ?? windows.first
            var top = keyWindow?.rootViewController
            while let presented = top?.presentedViewController {
                top = presented
            }
            return top
        }
    }
}

struct WebPopupSheetView: View {
    let webView: WKWebView
    let onDismiss: () -> Void

    var body: some View {
        NavigationStack {
            PopupWebViewHolder(webView: webView)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle("Sign in")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button("Close", action: onDismiss)
                            .foregroundColor(ClaudeColors.accent)
                    }
                }
        }
    }
}

private struct PopupWebViewHolder: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct ClaudeWebModeView: View {
    @ObservedObject var controller: ClaudeWebController
    let userAgentPreset: WebUserAgentPreset
    @Binding var selectedUAPresetRaw: String
    let showFloatingPill: Bool
    let onOpenSettings: () -> Void
    let onSwitchToNative: () -> Void

    @State private var pillOffset: CGSize = .zero
    @GestureState private var dragDelta: CGSize = .zero

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            ClaudeColors.background.ignoresSafeArea()

            ClaudeWebViewRepresentable(
                controller: controller,
                userAgentPreset: userAgentPreset
            )
            .ignoresSafeArea(edges: .bottom)

            if controller.isLoading && controller.estimatedProgress < 0.98 {
                VStack {
                    ProgressView(value: controller.estimatedProgress)
                        .progressViewStyle(.linear)
                        .tint(ClaudeColors.accent)
                    Spacer()
                }
                .allowsHitTesting(false)
            }

            if controller.outOfDateNoticeDetected {
                VStack {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Browser Compatibility Tip")
                                .font(ClaudeFonts.sans(13, weight: .semibold))
                                .foregroundColor(ClaudeColors.textPrimary)
                            Text("Try Desktop Safari 26 or flush web cache if a sign-in page shows an older browser notice.")
                                .font(ClaudeFonts.sans(12))
                                .foregroundColor(ClaudeColors.textSecondary)
                        }
                        Spacer()
                        Button("Desktop") {
                            selectedUAPresetRaw = WebUserAgentPreset.desktop.rawValue
                        }
                        .font(ClaudeFonts.sans(12.5, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(ClaudeColors.accent)
                        .clipShape(Capsule())

                        Button("Retry") {
                            Task { await controller.clearCacheAndReload() }
                        }
                        .font(ClaudeFonts.sans(12.5, weight: .medium))
                        .foregroundColor(ClaudeColors.textPrimary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(ClaudeColors.surface)
                        .clipShape(Capsule())
                    }
                    .padding(12)
                    .background(ClaudeColors.card)
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(ClaudeColors.border, lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .shadow(color: Color.black.opacity(0.12), radius: 8, x: 0, y: 3)
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                    Spacer()
                }
            }

            if let errorMsg = controller.loadError {
                VStack(spacing: 16) {
                    ClaudeStarburstShape()
                        .fill(ClaudeColors.accent)
                        .frame(width: 44, height: 44)

                    Text("Couldn't reach claude.ai")
                        .font(ClaudeFonts.serif(22, weight: .medium))
                        .foregroundColor(ClaudeColors.textPrimary)

                    Text(errorMsg)
                        .font(ClaudeFonts.sans(14))
                        .foregroundColor(ClaudeColors.textSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)

                    HStack(spacing: 12) {
                        Button {
                            controller.reload()
                        } label: {
                            Text("Retry")
                                .font(ClaudeFonts.sans(15, weight: .medium))
                                .foregroundColor(.white)
                                .padding(.horizontal, 20)
                                .padding(.vertical, 10)
                                .background(ClaudeColors.accent)
                                .clipShape(Capsule())
                        }

                        Button {
                            onSwitchToNative()
                        } label: {
                            Text("Use Native API")
                                .font(ClaudeFonts.sans(15, weight: .medium))
                                .foregroundColor(ClaudeColors.textPrimary)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 10)
                                .background(ClaudeColors.surface)
                                .overlay(Capsule().stroke(ClaudeColors.border, lineWidth: 1))
                                .clipShape(Capsule())
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(ClaudeColors.background)
            }

            if showFloatingPill {
                floatingControlMenu
                    .padding(.trailing, 14)
                    .padding(.bottom, 76)
                    .offset(x: pillOffset.width + dragDelta.width, y: pillOffset.height + dragDelta.height)
                    .gesture(
                        DragGesture()
                            .updating($dragDelta) { value, state, _ in
                                state = value.translation
                            }
                            .onEnded { value in
                                pillOffset.width += value.translation.width
                                pillOffset.height += value.translation.height
                            }
                    )
            }
        }
        .sheet(item: $controller.popupSession) { session in
            WebPopupSheetView(webView: session.webView) {
                controller.popupSession = nil
            }
        }
        .sheet(isPresented: Binding(
            get: { controller.downloadedFileURL != nil },
            set: { if !$0 { controller.downloadedFileURL = nil } }
        )) {
            if let fileURL = controller.downloadedFileURL {
                ShareSheetView(activityItems: [fileURL])
            }
        }
    }

    private var floatingControlMenu: some View {
        Menu {
            Button {
                onSwitchToNative()
            } label: {
                Label("Switch to Native API Mode", systemImage: "sparkles")
            }

            if controller.canGoBack {
                Button {
                    controller.goBack()
                } label: {
                    Label("Back", systemImage: "chevron.left")
                }
            }

            Button {
                controller.reload()
            } label: {
                Label("Reload Page", image: "anthropicon_arrowClockwise")
            }

            Button {
                Task { await controller.clearCacheAndReload() }
            } label: {
                Label("Flush Cache & Reload", image: "anthropicon_arrowClockwise")
            }

            Button {
                controller.loadHome()
            } label: {
                Label("Claude.ai Home", image: "anthropicon_home")
            }

            Menu("Browser Profile") {
                ForEach(WebUserAgentPreset.allCases) { preset in
                    Button {
                        selectedUAPresetRaw = preset.rawValue
                    } label: {
                        HStack {
                            Text(preset.label)
                            if userAgentPreset == preset {
                                Image("anthropicon_check")
                            }
                        }
                    }
                }
            }

            Divider()

            Button {
                onOpenSettings()
            } label: {
                Label("Settings", image: "anthropicon_settings")
            }
        } label: {
            ClaudeStarburstShape()
                .fill(ClaudeColors.accent)
                .frame(width: 20, height: 20)
                .padding(10)
                .background(ClaudeColors.card.opacity(0.94))
                .overlay(Circle().stroke(ClaudeColors.border, lineWidth: 1))
                .clipShape(Circle())
                .shadow(color: Color.black.opacity(0.14), radius: 8, x: 0, y: 3)
        }
    }
}

struct ShareSheetView: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
