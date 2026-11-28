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
    @Published var showingDiagnostics = false

    // Diagnostic telemetry for diagnosing browser compatibility / edge blocks
    @Published var lastHTTPStatus: Int?
    @Published var lastResponseHeaders: [String: String] = [:]
    @Published var capturedJSErrors: [String] = []
    @Published var pageTitle: String = ""
    @Published var visibleTextSnippet: String = ""
    @Published var htmlSnippet: String = ""
    @Published var navigatorPlatform: String = ""

    weak var mainWebView: WKWebView?
    private var currentPreset: WebUserAgentPreset = .safari26
    private var progressObs: NSKeyValueObservation?
    private var canGoBackObs: NSKeyValueObservation?
    private var canGoForwardObs: NSKeyValueObservation?
    private var urlObs: NSKeyValueObservation?

    static let homeURL = URL(string: "https://claude.ai")!
    private static let cacheFlushVersionKey = "claude16_web_cache_flushed_v103"

    func configureObservers(for webView: WKWebView, preset: WebUserAgentPreset) {
        self.mainWebView = webView
        self.currentPreset = preset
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
        currentPreset = preset
        Task { @MainActor in
            if !UserDefaults.standard.bool(forKey: Self.cacheFlushVersionKey) {
                UserDefaults.standard.set(true, forKey: Self.cacheFlushVersionKey)
                await clearHTTPAndServiceWorkerCaches()
            }
            webView.customUserAgent = preset.userAgentString
            var req = URLRequest(url: Self.homeURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45)
            req.setValue(preset.userAgentString, forHTTPHeaderField: "User-Agent")
            webView.load(req)
        }
    }

    func reload() {
        loadError = nil
        outOfDateNoticeDetected = false
        capturedJSErrors.removeAll()
        if mainWebView?.url == nil {
            loadHome()
        } else {
            mainWebView?.reloadFromOrigin()
        }
    }

    func loadHome() {
        loadError = nil
        outOfDateNoticeDetected = false
        capturedJSErrors.removeAll()
        var req = URLRequest(url: Self.homeURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45)
        req.setValue(currentPreset.userAgentString, forHTTPHeaderField: "User-Agent")
        mainWebView?.load(req)
    }

    func goBack() {
        mainWebView?.goBack()
    }

    func goForward() {
        mainWebView?.goForward()
    }

    func applyUserAgent(_ preset: WebUserAgentPreset, reloadPage: Bool = true) {
        currentPreset = preset
        guard let wv = mainWebView else { return }
        wv.configuration.defaultWebpagePreferences.preferredContentMode = preset.isDesktop ? .desktop : .mobile
        wv.customUserAgent = preset.userAgentString
        if reloadPage {
            outOfDateNoticeDetected = false
            capturedJSErrors.removeAll()
            Task {
                await clearHTTPAndServiceWorkerCaches()
                var req = URLRequest(url: Self.homeURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45)
                req.setValue(preset.userAgentString, forHTTPHeaderField: "User-Agent")
                wv.load(req)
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

    func captureDOMSnapshot() {
        guard let webView = mainWebView else { return }
        let js = #"""
        (function() {
            return {
                url: String(window.location.href || ''),
                title: String(document.title || ''),
                platform: String(navigator.platform || ''),
                ua: String(navigator.userAgent || ''),
                text: String((document.body && document.body.innerText) ? document.body.innerText.slice(0, 1500) : ''),
                html: String(document.documentElement ? document.documentElement.outerHTML.slice(0, 2200) : ''),
                errs: (window.__claude16Errors || []).slice(0, 20)
            };
        })();
        """#
        webView.evaluateJavaScript(js) { [weak self] result, _ in
            guard let dict = result as? [String: Any] else { return }
            Task { @MainActor in
                guard let self else { return }
                self.pageTitle = dict["title"] as? String ?? ""
                self.navigatorPlatform = dict["platform"] as? String ?? ""
                self.visibleTextSnippet = dict["text"] as? String ?? ""
                self.htmlSnippet = dict["html"] as? String ?? ""
                if let errs = dict["errs"] as? [String], !errs.isEmpty {
                    for e in errs where !self.capturedJSErrors.contains(e) {
                        self.capturedJSErrors.append(e)
                    }
                }
                let lower = self.visibleTextSnippet.lowercased()
                if lower.contains("out of date") || lower.contains("browser is unsupported") {
                    self.outOfDateNoticeDetected = true
                }
            }
        }
    }

    func diagnosticsReport() -> String {
        var lines: [String] = []
        lines.append("Device iOS: \(UIDevice.current.systemVersion)")
        lines.append("Profile: \(currentPreset.label)")
        lines.append("Configured UA: \(currentPreset.userAgentString)")
        lines.append("navigator.platform: \(navigatorPlatform)")
        lines.append("URL: \(currentURL?.absoluteString ?? "nil")")
        lines.append("Page Title: \(pageTitle)")
        if let status = lastHTTPStatus {
            lines.append("Last Main HTTP Status: \(status)")
        }
        if !lastResponseHeaders.isEmpty {
            let hdrs = lastResponseHeaders.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: " | ")
            lines.append("Response Headers: \(hdrs)")
        }
        if let err = loadError {
            lines.append("Load Error: \(err)")
        }
        lines.append("Captured JS/Resource Errors (\(capturedJSErrors.count)):")
        if capturedJSErrors.isEmpty {
            lines.append("  (none)")
        } else {
            for e in capturedJSErrors.prefix(15) {
                lines.append("  - \(e)")
            }
        }
        lines.append("--- Visible Text ---")
        lines.append(visibleTextSnippet.isEmpty ? "(empty)" : visibleTextSnippet)
        lines.append("--- HTML Head/Root Preview ---")
        lines.append(htmlSnippet.isEmpty ? "(empty)" : htmlSnippet)
        return lines.joined(separator: "\n")
    }
}

private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?
    init(_ delegate: WKScriptMessageHandler) {
        self.delegate = delegate
    }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(userContentController, didReceive: message)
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

        config.userContentController.add(WeakScriptMessageHandler(context.coordinator), name: "claudeDiag")

        // Inject modern Safari 16.4-26 & ES2023-2026 polyfills + JS error capture at document start
        let polyfillSource = Self.buildStartScript(isDesktop: userAgentPreset.isDesktop)
        let polyfillScript = WKUserScript(
            source: polyfillSource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        config.userContentController.addUserScript(polyfillScript)

        let polishScript = WKUserScript(source: Self.polishCSSJS, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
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
        controller.configureObservers(for: webView, preset: userAgentPreset)
        controller.initialLoadIfNeeded(webView: webView, preset: userAgentPreset)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        if context.coordinator.lastAppliedPreset != userAgentPreset {
            context.coordinator.lastAppliedPreset = userAgentPreset
            let ucc = webView.configuration.userContentController
            ucc.removeAllUserScripts()
            ucc.addUserScript(WKUserScript(
                source: Self.buildStartScript(isDesktop: userAgentPreset.isDesktop),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            ))
            ucc.addUserScript(WKUserScript(
                source: Self.polishCSSJS,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true
            ))
            self.controller.applyUserAgent(userAgentPreset, reloadPage: true)
        } else if webView.customUserAgent != userAgentPreset.userAgentString {
            webView.customUserAgent = userAgentPreset.userAgentString
        }
    }

    // MARK: - iOS 16 WebKit Polyfills + Runtime Error Capture

    private static let polishCSSJS = """
    (function() {
        var style = document.createElement('style');
        style.textContent = 'html, body { -webkit-tap-highlight-color: transparent; }';
        (document.head || document.documentElement).appendChild(style);
    })();
    """

    private static func buildStartScript(isDesktop: Bool) -> String {
        let desktopFlag = isDesktop ? "true" : "false"
        return """
        (function() {
            var __CLAUDE16_IS_DESKTOP = \(desktopFlag);
            \(modernWebKitPolyfillsJS)
        })();
        """
    }

    private static let modernWebKitPolyfillsJS = #"""
    'use strict';
    function safeRun(fn) {
        try { fn(); } catch (_) {}
    }

    // 0. Capture runtime JS errors, unhandled rejections, and failed script loads
    safeRun(function() {
        window.__claude16Errors = window.__claude16Errors || [];
        function reportErr(msg) {
            try {
                var s = String(msg).slice(0, 320);
                if (window.__claude16Errors.length < 30) window.__claude16Errors.push(s);
                if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.claudeDiag) {
                    window.webkit.messageHandlers.claudeDiag.postMessage(s);
                }
            } catch (_) {}
        }
        window.addEventListener('error', function(e) {
            if (e && e.target && e.target !== window && (e.target.tagName === 'SCRIPT' || e.target.tagName === 'LINK')) {
                reportErr('ResourceError <' + e.target.tagName + '>: ' + (e.target.src || e.target.href || 'inline'));
            } else if (e) {
                reportErr('JSError: ' + e.message + ' @ ' + (e.filename || '') + ':' + (e.lineno || 0) + ':' + (e.colno || 0));
            }
        }, true);
        window.addEventListener('unhandledrejection', function(e) {
            var r = e && e.reason ? (e.reason.stack || e.reason.message || String(e.reason)) : 'unknown';
            reportErr('UnhandledRejection: ' + r);
        });
    });

    // 1. Desktop navigator fingerprint alignment when Desktop profile is selected
    safeRun(function() {
        if (__CLAUDE16_IS_DESKTOP && typeof Navigator !== 'undefined') {
            Object.defineProperty(Navigator.prototype, 'platform', {
                get: function() { return 'MacIntel'; }, configurable: true
            });
            Object.defineProperty(Navigator.prototype, 'maxTouchPoints', {
                get: function() { return 0; }, configurable: true
            });
        }
    });

    // 2. Object.hasOwn / Object.groupBy / Map.groupBy
    safeRun(function() {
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
    });

    // 3. Promise.withResolvers / Promise.try
    safeRun(function() {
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
    });

    // 4. Array & TypedArray ES2023 immutable methods + findLast
    safeRun(function() {
        var targets = [Array.prototype];
        var taNames = ['Int8Array', 'Uint8Array', 'Uint8ClampedArray', 'Int16Array', 'Uint16Array', 'Int32Array', 'Uint32Array', 'Float32Array', 'Float64Array'];
        for (var k = 0; k < taNames.length; k++) {
            if (typeof globalThis[taNames[k]] !== 'undefined') targets.push(globalThis[taNames[k]].prototype);
        }
        for (var j = 0; j < targets.length; j++) {
            var p = targets[j];
            if (!p.toReversed) Object.defineProperty(p, 'toReversed', { value: function() { return this.slice().reverse(); }, configurable: true, writable: true });
            if (!p.toSorted) Object.defineProperty(p, 'toSorted', { value: function(cmp) { return this.slice().sort(cmp); }, configurable: true, writable: true });
            if (!p.with) Object.defineProperty(p, 'with', {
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
            if (!p.findLast) Object.defineProperty(p, 'findLast', {
                value: function(pred, thisArg) {
                    for (var i = this.length - 1; i >= 0; i--) { if (pred.call(thisArg, this[i], i, this)) return this[i]; }
                    return undefined;
                },
                configurable: true, writable: true
            });
            if (!p.findLastIndex) Object.defineProperty(p, 'findLastIndex', {
                value: function(pred, thisArg) {
                    for (var i = this.length - 1; i >= 0; i--) { if (pred.call(thisArg, this[i], i, this)) return i; }
                    return -1;
                },
                configurable: true, writable: true
            });
        }
        if (!Array.prototype.toSpliced) {
            Object.defineProperty(Array.prototype, 'toSpliced', {
                value: function(start, deleteCount) {
                    var copy = this.slice();
                    var items = Array.prototype.slice.call(arguments, 2);
                    copy.splice.apply(copy, [start, deleteCount === undefined ? copy.length : deleteCount].concat(items));
                    return copy;
                },
                configurable: true, writable: true
            });
        }
        if (!Array.fromAsync) {
            Array.fromAsync = function(iter, mapFn, thisArg) {
                return Promise.resolve().then(async function() {
                    var out = [];
                    var idx = 0;
                    if (iter && typeof iter[Symbol.asyncIterator] === 'function') {
                        for await (var item of iter) out.push(mapFn ? await mapFn.call(thisArg, item, idx++) : item);
                    } else if (iter) {
                        var arr = Array.from(iter);
                        for (var i = 0; i < arr.length; i++) out.push(mapFn ? await mapFn.call(thisArg, await arr[i], i) : await arr[i]);
                    }
                    return out;
                });
            };
        }
    });

    // 5. String well-formedness & RegExp.escape
    safeRun(function() {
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
                        } else if (c >= 0xDC00 && c <= 0xDFFF) return false;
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
                            if (n >= 0xDC00 && n <= 0xDFFF) { out += s[i] + s[i + 1]; i++; } else { out += '\uFFFD'; }
                        } else if (c >= 0xDC00 && c <= 0xDFFF) { out += '\uFFFD'; } else { out += s[i]; }
                    }
                    return out;
                },
                configurable: true, writable: true
            });
        }
        if (typeof RegExp !== 'undefined' && !RegExp.escape) {
            RegExp.escape = function(str) { return String(str).replace(/[\\^$.*+?()[\]{}|\/]/g, '\\$&'); };
        }
    });

    // 6. Set methods (ES2025)
    safeRun(function() {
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
    });

    // 7. URL.canParse / URL.parse / URLSearchParams.prototype.size
    safeRun(function() {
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
        if (typeof URLSearchParams !== 'undefined' && !('size' in URLSearchParams.prototype)) {
            Object.defineProperty(URLSearchParams.prototype, 'size', {
                get: function() {
                    var c = 0;
                    this.forEach(function() { c++; });
                    return c;
                },
                configurable: true
            });
        }
    });

    // 8. AbortSignal.any / timeout & ReadableStream asyncIterator
    safeRun(function() {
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
        if (typeof ReadableStream !== 'undefined' && !ReadableStream.prototype[Symbol.asyncIterator]) {
            ReadableStream.prototype[Symbol.asyncIterator] = function() {
                var reader = this.getReader();
                return {
                    next: function() { return reader.read(); },
                    return: function() { reader.releaseLock(); return Promise.resolve({ done: true }); },
                    [Symbol.asyncIterator]: function() { return this; }
                };
            };
            if (!ReadableStream.prototype.values) {
                ReadableStream.prototype.values = ReadableStream.prototype[Symbol.asyncIterator];
            }
        }
    });

    // 9. DOM / CSS / Popover / ViewTransitions / StorageAccess / Locks (Safari 16.4-26)
    safeRun(function() {
        if (typeof Document !== 'undefined' && !Document.prototype.startViewTransition) {
            Document.prototype.startViewTransition = function(cb) {
                var fn = typeof cb === 'function' ? cb : (cb && cb.update ? cb.update : null);
                var p = Promise.resolve().then(function() { return fn ? fn() : undefined; });
                return {
                    updateCallbackDone: p,
                    ready: p,
                    finished: p,
                    skipTransition: function() {}
                };
            };
        }
        if (typeof CSSStyleSheet !== 'undefined' && !CSSStyleSheet.prototype.replaceSync) {
            CSSStyleSheet.prototype.replaceSync = function(text) {
                try {
                    while (this.cssRules && this.cssRules.length > 0) this.deleteRule(0);
                    if (text) this.insertRule('@media all { ' + text + ' }', 0);
                } catch (_) {}
            };
            CSSStyleSheet.prototype.replace = function(text) {
                this.replaceSync(text);
                return Promise.resolve(this);
            };
        }
        if (typeof Element !== 'undefined' && !Element.prototype.checkVisibility) {
            Element.prototype.checkVisibility = function() {
                return !!(this.offsetWidth || this.offsetHeight || this.getClientRects().length);
            };
        }
        if (typeof HTMLElement !== 'undefined') {
            if (!HTMLElement.prototype.showPopover) HTMLElement.prototype.showPopover = function() { this.style.display = 'block'; };
            if (!HTMLElement.prototype.hidePopover) HTMLElement.prototype.hidePopover = function() { this.style.display = 'none'; };
            if (!HTMLElement.prototype.togglePopover) HTMLElement.prototype.togglePopover = function(force) {
                var show = force !== undefined ? !!force : (this.style.display === 'none');
                this.style.display = show ? 'block' : 'none';
                return show;
            };
        }
        if (typeof HTMLDialogElement !== 'undefined' && !HTMLDialogElement.prototype.requestClose) {
            HTMLDialogElement.prototype.requestClose = function(returnValue) {
                if (this.close) this.close(returnValue);
            };
        }
        if (typeof document !== 'undefined') {
            if (!document.hasStorageAccess) document.hasStorageAccess = function() { return Promise.resolve(true); };
            if (!document.requestStorageAccess) document.requestStorageAccess = function() { return Promise.resolve(); };
        }
    });

    // 10. requestIdleCallback / scheduler / locks / Intl / crypto.randomUUID
    safeRun(function() {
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
        if (typeof navigator !== 'undefined' && !navigator.locks) {
            try {
                Object.defineProperty(navigator, 'locks', {
                    value: {
                        request: function(_name, optsOrCb, maybeCb) {
                            var cb = typeof optsOrCb === 'function' ? optsOrCb : maybeCb;
                            return Promise.resolve().then(function() { return cb({ name: _name, mode: 'exclusive' }); });
                        },
                        query: function() { return Promise.resolve({ held: [], pending: [] }); }
                    },
                    configurable: true
                });
            } catch (_) {}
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
    });
    """#

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate, WKScriptMessageHandler {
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

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "claudeDiag", let msg = message.body as? String else { return }
            Task { @MainActor in
                if !controller.capturedJSErrors.contains(msg) {
                    controller.capturedJSErrors.append(msg)
                }
            }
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
                controller.captureDOMSnapshot()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                Task { @MainActor in
                    self?.controller.captureDOMSnapshot()
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
                Task { @MainActor in
                    self?.controller.captureDOMSnapshot()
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
            if navigationResponse.isForMainFrame, let http = navigationResponse.response as? HTTPURLResponse {
                var interesting: [String: String] = [:]
                for key in ["Server", "Cf-Mitigated", "Content-Type", "CF-RAY", "Location"] {
                    if let val = http.value(forHTTPHeaderField: key) {
                        interesting[key] = val
                    }
                }
                let code = http.statusCode
                Task { @MainActor in
                    controller.lastHTTPStatus = code
                    controller.lastResponseHeaders = interesting
                }
            }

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

struct WebDiagnosticsSheet: View {
    @ObservedObject var controller: ClaudeWebController
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(controller.diagnosticsReport())
                    .font(ClaudeFonts.mono(12))
                    .foregroundColor(ClaudeColors.textPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .background(ClaudeColors.background)
            .navigationTitle("Page Diagnostics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Close") { dismiss() }
                        .foregroundColor(ClaudeColors.textSecondary)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(copied ? "Copied" : "Copy") {
                        UIPasteboard.general.string = controller.diagnosticsReport()
                        copied = true
                    }
                    .font(ClaudeFonts.sans(15, weight: .semibold))
                    .foregroundColor(ClaudeColors.accent)
                }
            }
            .onAppear {
                controller.captureDOMSnapshot()
            }
        }
    }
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
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Out-of-date Browser Notice Detected")
                            .font(ClaudeFonts.sans(13, weight: .semibold))
                            .foregroundColor(ClaudeColors.textPrimary)
                        Text("Inspect exact HTTP status & JS errors to see what triggered this check, or switch profile.")
                            .font(ClaudeFonts.sans(12))
                            .foregroundColor(ClaudeColors.textSecondary)

                        HStack(spacing: 8) {
                            Button("Inspect Page") {
                                controller.captureDOMSnapshot()
                                controller.showingDiagnostics = true
                            }
                            .font(ClaudeFonts.sans(12.5, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(ClaudeColors.accent)
                            .clipShape(Capsule())

                            Button("Desktop UA") {
                                selectedUAPresetRaw = WebUserAgentPreset.desktop.rawValue
                            }
                            .font(ClaudeFonts.sans(12.5, weight: .medium))
                            .foregroundColor(ClaudeColors.textPrimary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(ClaudeColors.surface)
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
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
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
        .sheet(isPresented: $controller.showingDiagnostics) {
            WebDiagnosticsSheet(controller: controller)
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

            Button {
                controller.captureDOMSnapshot()
                controller.showingDiagnostics = true
            } label: {
                Label("Page Diagnostics", systemImage: "ladybug")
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
