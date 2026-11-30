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

    // Diagnostic telemetry for diagnosing browser compatibility / edge / transpiler status
    @Published var lastHTTPStatus: Int?
    @Published var lastResponseHeaders: [String: String] = [:]
    @Published var capturedJSErrors: [String] = []
    @Published var pageTitle: String = ""
    @Published var visibleTextSnippet: String = ""
    @Published var htmlSnippet: String = ""
    @Published var navigatorPlatform: String = ""
    @Published var transpiledModulesCount: Int = 0
    @Published var contentRuleActive: Bool = false
    @Published var loaderDiagnostics: [String: String] = [:]

    let moduleLoader = ClaudeModuleLoader()
    weak var mainWebView: WKWebView?
    fileprivate var currentPreset: WebUserAgentPreset = .safari26
    var currentCompatMode: WebCompatMode = .standard
    fileprivate var processCrashCount: Int = 0
    fileprivate var lastProcessCrashAt: Date?
    var inFlightModules: [String] = []
    var recentModules: [String] = []
    var recentFrames: [String] = []
    var recentScriptEvents: [String] = []
    private var compiledRuleMode: WebCompatMode?
    private var ruleInstallTask: Task<Bool, Never>?
    private var progressObs: NSKeyValueObservation?
    private var canGoBackObs: NSKeyValueObservation?
    private var canGoForwardObs: NSKeyValueObservation?
    private var urlObs: NSKeyValueObservation?

    static let homeURL = URL(string: "https://claude.ai")!
    var initialURL: URL

    /// True when the bundled Safari 18+ CyberKit framework is loaded from `@rpath`.
    static var isBundledCyberKitActive: Bool {
        Bundle(for: WKWebView.self).bundlePath.hasPrefix(Bundle.main.bundlePath)
    }

    static var webKitEngineSummary: String {
        let bundle = Bundle(for: WKWebView.self)
        let ver = (bundle.infoDictionary?["CFBundleVersion"] as? String) ?? "unknown"
        return isBundledCyberKitActive
            ? "Bundled CyberKit Safari 18 (\(ver))"
            : "System WebKit (\(ver))"
    }

    init(initialURL: URL = ClaudeWebController.homeURL) {
        self.initialURL = initialURL
        super.init()
    }
    private static let cacheFlushVersionKey = "claude16_web_cache_flushed_v110"

    // Flat DFA-safe WebKit WKContentRuleList rules (no optional group quantifiers that can fail URLFilterParser).
    static let assetsBlockRuleJSON = #"""
    [
      {
        "trigger": {
          "url-filter": "^https://assets-proxy\\.anthropic\\.com/.*\\.js$",
          "resource-type": ["script"],
          "if-domain": ["*claude.ai", "*claude.com", "*anthropic.com"]
        },
        "action": { "type": "block" }
      },
      {
        "trigger": {
          "url-filter": "^https://assets-proxy\\.anthropic\\.com/.*\\.js\\?",
          "resource-type": ["script"],
          "if-domain": ["*claude.ai", "*claude.com", "*anthropic.com"]
        },
        "action": { "type": "block" }
      },
      {
        "trigger": {
          "url-filter": "^https://assets-proxy\\.anthropic\\.com/.*\\.mjs$",
          "resource-type": ["script"],
          "if-domain": ["*claude.ai", "*claude.com", "*anthropic.com"]
        },
        "action": { "type": "block" }
      },
      {
        "trigger": {
          "url-filter": "^https://assets-proxy\\.anthropic\\.com/.*\\.mjs\\?",
          "resource-type": ["script"],
          "if-domain": ["*claude.ai", "*claude.com", "*anthropic.com"]
        },
        "action": { "type": "block" }
      }
    ]
    """#

    static let noThirdPartyBlockRuleJSON = #"""
    [
      {
        "trigger": {
          "url-filter": "^https://assets-proxy\\.anthropic\\.com/.*\\.js$",
          "resource-type": ["script"],
          "if-domain": ["*claude.ai", "*claude.com", "*anthropic.com"]
        },
        "action": { "type": "block" }
      },
      {
        "trigger": {
          "url-filter": "^https://assets-proxy\\.anthropic\\.com/.*\\.js\\?",
          "resource-type": ["script"],
          "if-domain": ["*claude.ai", "*claude.com", "*anthropic.com"]
        },
        "action": { "type": "block" }
      },
      {
        "trigger": {
          "url-filter": "^https://assets-proxy\\.anthropic\\.com/.*\\.mjs$",
          "resource-type": ["script"],
          "if-domain": ["*claude.ai", "*claude.com", "*anthropic.com"]
        },
        "action": { "type": "block" }
      },
      {
        "trigger": {
          "url-filter": "^https://assets-proxy\\.anthropic\\.com/.*\\.mjs\\?",
          "resource-type": ["script"],
          "if-domain": ["*claude.ai", "*claude.com", "*anthropic.com"]
        },
        "action": { "type": "block" }
      },
      {
        "trigger": {
          "url-filter": "^https://.*\\.hcaptcha\\.com/.*",
          "if-domain": ["*claude.ai", "*claude.com", "*anthropic.com", "*hcaptcha.com"]
        },
        "action": { "type": "block" }
      },
      {
        "trigger": {
          "url-filter": "^https://s-cdn\\.anthropic\\.com/.*",
          "if-domain": ["*claude.ai", "*claude.com", "*anthropic.com"]
        },
        "action": { "type": "block" }
      },
      {
        "trigger": {
          "url-filter": "^https://.*\\.intercomcdn\\.com/.*",
          "if-domain": ["*claude.ai", "*claude.com", "*anthropic.com"]
        },
        "action": { "type": "block" }
      },
      {
        "trigger": {
          "url-filter": "^https://widget\\.intercom\\.io/.*",
          "if-domain": ["*claude.ai", "*claude.com", "*anthropic.com"]
        },
        "action": { "type": "block" }
      },
      {
        "trigger": {
          "url-filter": "^https://.*\\.datadoghq\\.com/.*",
          "if-domain": ["*claude.ai", "*claude.com", "*anthropic.com"]
        },
        "action": { "type": "block" }
      }
    ]
    """#

    // Third-party tracker/captcha blocklist without blocking claude.ai's native ES modules (used with Safari 18 CyberKit).
    static let thirdPartyOnlyBlockRuleJSON = #"""
    [
      {
        "trigger": {
          "url-filter": "^https://.*\\.hcaptcha\\.com/.*",
          "if-domain": ["*claude.ai", "*claude.com", "*anthropic.com", "*hcaptcha.com"]
        },
        "action": { "type": "block" }
      },
      {
        "trigger": {
          "url-filter": "^https://s-cdn\\.anthropic\\.com/.*",
          "if-domain": ["*claude.ai", "*claude.com", "*anthropic.com"]
        },
        "action": { "type": "block" }
      },
      {
        "trigger": {
          "url-filter": "^https://.*\\.intercomcdn\\.com/.*",
          "if-domain": ["*claude.ai", "*claude.com", "*anthropic.com"]
        },
        "action": { "type": "block" }
      },
      {
        "trigger": {
          "url-filter": "^https://widget\\.intercom\\.io/.*",
          "if-domain": ["*claude.ai", "*claude.com", "*anthropic.com"]
        },
        "action": { "type": "block" }
      },
      {
        "trigger": {
          "url-filter": "^https://.*\\.datadoghq\\.com/.*",
          "if-domain": ["*claude.ai", "*claude.com", "*anthropic.com"]
        },
        "action": { "type": "block" }
      }
    ]
    """#

    func configureObservers(for webView: WKWebView, preset: WebUserAgentPreset, compatMode: WebCompatMode) {
        self.mainWebView = webView
        self.currentPreset = preset
        self.currentCompatMode = compatMode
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

    func initialLoadIfNeeded(webView: WKWebView, preset: WebUserAgentPreset, compatMode: WebCompatMode) {
        currentPreset = preset
        currentCompatMode = compatMode
        Task { @MainActor in
            if !UserDefaults.standard.bool(forKey: Self.cacheFlushVersionKey) {
                UserDefaults.standard.set(true, forKey: Self.cacheFlushVersionKey)
                await clearHTTPAndServiceWorkerCaches()
                moduleLoader.clearCache()
            }
            _ = await ensureContentRuleListInstalled(on: webView.configuration.userContentController)
            webView.customUserAgent = preset.userAgentString
            var req = URLRequest(url: initialURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45)
            req.setValue(preset.userAgentString, forHTTPHeaderField: "User-Agent")
            webView.load(req)
        }
    }

    @discardableResult
    private func ensureContentRuleListInstalled(on ucc: WKUserContentController) async -> Bool {
        let mode = currentCompatMode
        let usingCyberKit = Self.isBundledCyberKitActive

        if usingCyberKit && mode == .standard {
            ruleInstallTask = nil
            ucc.removeAllContentRuleLists()
            compiledRuleMode = mode
            contentRuleActive = false
            return true
        }

        if contentRuleActive && compiledRuleMode == mode { return true }
        if compiledRuleMode != mode {
            ruleInstallTask = nil
            contentRuleActive = false
        }
        if let existing = ruleInstallTask {
            return await existing.value
        }

        let ruleId: String
        let ruleJSON: String
        if usingCyberKit && mode == .noThirdParty {
            ruleId = "ClaudeThirdPartyOnlyV1"
            ruleJSON = Self.thirdPartyOnlyBlockRuleJSON
        } else if mode == .noThirdParty {
            ruleId = "ClaudeAssetsJSBlockerNo3P_V2"
            ruleJSON = Self.noThirdPartyBlockRuleJSON
        } else {
            ruleId = "ClaudeAssetsJSBlockerV2"
            ruleJSON = Self.assetsBlockRuleJSON
        }
        let task = Task<Bool, Never> { @MainActor [weak self] in
            guard let self else { return false }
            do {
                let list = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<WKContentRuleList, Error>) in
                    WKContentRuleListStore.default().compileContentRuleList(
                        forIdentifier: ruleId,
                        encodedContentRuleList: ruleJSON
                    ) { compiled, err in
                        if let compiled = compiled {
                            cont.resume(returning: compiled)
                        } else {
                            cont.resume(throwing: err ?? NSError(domain: "ClaudeRule", code: -1))
                        }
                    }
                }
                ucc.removeAllContentRuleLists()
                ucc.add(list)
                self.compiledRuleMode = mode
                self.contentRuleActive = true
                return true
            } catch {
                self.compiledRuleMode = nil
                self.contentRuleActive = false
                let msg = "ContentRule compile failed: \(error.localizedDescription)"
                if !self.capturedJSErrors.contains(msg) {
                    self.capturedJSErrors.append(msg)
                }
                return false
            }
        }
        ruleInstallTask = task
        let ok = await task.value
        if !ok { ruleInstallTask = nil }
        return ok
    }

    func reload() {
        loadError = nil
        outOfDateNoticeDetected = false
        capturedJSErrors.removeAll()
        processCrashCount = 0
        if let wv = mainWebView {
            moduleLoader.resetForNewNavigation(webView: wv)
        }
        Task { @MainActor in
            if let ucc = mainWebView?.configuration.userContentController {
                _ = await ensureContentRuleListInstalled(on: ucc)
            }
            if let wv = mainWebView {
                moduleLoader.resetForNewNavigation(webView: wv)
                if wv.url == nil {
                    var req = URLRequest(url: initialURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45)
                    req.setValue(currentPreset.userAgentString, forHTTPHeaderField: "User-Agent")
                    wv.load(req)
                } else {
                    wv.reloadFromOrigin()
                }
            }
        }
    }

    func loadHome() {
        loadError = nil
        outOfDateNoticeDetected = false
        capturedJSErrors.removeAll()
        processCrashCount = 0
        if let wv = mainWebView {
            moduleLoader.resetForNewNavigation(webView: wv)
        }
        Task { @MainActor in
            if let ucc = mainWebView?.configuration.userContentController {
                _ = await ensureContentRuleListInstalled(on: ucc)
            }
            if let wv = mainWebView {
                moduleLoader.resetForNewNavigation(webView: wv)
                var req = URLRequest(url: initialURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45)
                req.setValue(currentPreset.userAgentString, forHTTPHeaderField: "User-Agent")
                wv.load(req)
            }
        }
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
            loadError = nil
            outOfDateNoticeDetected = false
            capturedJSErrors.removeAll()
            processCrashCount = 0
            moduleLoader.resetForNewNavigation(webView: wv)
            Task { @MainActor in
                _ = await ensureContentRuleListInstalled(on: wv.configuration.userContentController)
                await clearHTTPAndServiceWorkerCaches()
                moduleLoader.resetForNewNavigation(webView: wv)
                var req = URLRequest(url: initialURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45)
                req.setValue(preset.userAgentString, forHTTPHeaderField: "User-Agent")
                wv.load(req)
            }
        }
    }

    func applyCompatMode(_ mode: WebCompatMode, reloadPage: Bool = true) {
        currentCompatMode = mode
        guard let wv = mainWebView else { return }
        if reloadPage {
            loadError = nil
            outOfDateNoticeDetected = false
            capturedJSErrors.removeAll()
            processCrashCount = 0
            moduleLoader.resetForNewNavigation(webView: wv)
            Task { @MainActor in
                _ = await ensureContentRuleListInstalled(on: wv.configuration.userContentController)
                moduleLoader.resetForNewNavigation(webView: wv)
                var req = URLRequest(url: initialURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45)
                req.setValue(currentPreset.userAgentString, forHTTPHeaderField: "User-Agent")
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
        moduleLoader.clearCache()
        loadHome()
    }

    func clearWebsiteData() async {
        let dataStore = WKWebsiteDataStore.default()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let records = await dataStore.dataRecords(ofTypes: types)
        await dataStore.removeData(ofTypes: types, for: records)
        moduleLoader.clearCache()
        loadHome()
    }

    func captureDOMSnapshot() {
        guard loadError == nil, let webView = mainWebView, let cur = webView.url, cur.scheme != "about" else { return }
        let js = #"""
        (function() {
            var rootEl = document.getElementById('root');
            var csEl = document.getElementById('js-cannot-start');
            return {
                url: String(window.location.href || ''),
                title: String(document.title || ''),
                readyState: String(document.readyState || ''),
                platform: String(navigator.platform || ''),
                ua: String(navigator.userAgent || ''),
                modsCount: window.__clMods ? Object.keys(window.__clMods).length : -1,
                bootEntries: window.__clBootedEntries ? Object.keys(window.__clBootedEntries).join(', ') : '',
                importMapCount: window.__clImportMap ? Object.keys(window.__clImportMap).length : -1,
                rootLen: rootEl ? rootEl.innerHTML.length : -1,
                cannotStartHidden: csEl ? String(csEl.hidden) : 'none',
                text: String((document.body && document.body.innerText) ? document.body.innerText.slice(0, 1500) : ''),
                html: String(document.documentElement ? document.documentElement.outerHTML.slice(0, 2200) : ''),
                errs: (window.__claude16Errors || []).slice(0, 25)
            };
        })();
        """#
        webView.evaluateJavaScript(js, in: nil, in: .page) { [weak self, weak webView] result in
            switch result {
            case .failure(let err):
                Task { @MainActor in
                    guard let self, self.loadError == nil, self.processCrashCount == 0 else { return }
                    let msg = "Snapshot failed (@ \(webView?.url?.absoluteString ?? "nil")): \(err.localizedDescription)"
                    if !self.capturedJSErrors.contains(msg) {
                        self.capturedJSErrors.append(msg)
                    }
                }
            case .success(let val):
                guard let dict = val as? [String: Any] else { return }
                Task { @MainActor in
                    guard let self else { return }
                    if let urlStr = dict["url"] as? String, !urlStr.isEmpty, let u = URL(string: urlStr) {
                        self.currentURL = u
                    } else if let wvUrl = webView?.url {
                        self.currentURL = wvUrl
                    }
                    self.pageTitle = dict["title"] as? String ?? ""
                    self.navigatorPlatform = dict["platform"] as? String ?? ""
                    self.visibleTextSnippet = dict["text"] as? String ?? ""
                    self.htmlSnippet = dict["html"] as? String ?? ""
                    self.loaderDiagnostics = [
                        "readyState": dict["readyState"] as? String ?? "",
                        "modsCount": "\(dict["modsCount"] ?? -1)",
                        "importMapCount": "\(dict["importMapCount"] ?? -1)",
                        "rootLen": "\(dict["rootLen"] ?? -1)",
                        "cannotStartHidden": dict["cannotStartHidden"] as? String ?? "",
                        "bootEntries": dict["bootEntries"] as? String ?? ""
                    ]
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
    }

    func diagnosticsReport() -> String {
        let info = Bundle.main.infoDictionary
        let shortVer = info?["CFBundleShortVersionString"] as? String ?? "?"
        let buildVer = info?["CFBundleVersion"] as? String ?? "?"
        var lines: [String] = []
        lines.append("App Version: \(shortVer) (\(buildVer))")
        lines.append("Device iOS: \(UIDevice.current.systemVersion)")
        lines.append("WebKit Engine: \(Self.webKitEngineSummary)")
        lines.append("Profile: \(currentPreset.label)")
        lines.append("Compat Mode: \(currentCompatMode.label)")
        lines.append("Configured UA: \(currentPreset.userAgentString)")
        lines.append("navigator.platform: \(navigatorPlatform)")
        lines.append("ContentRule Active: \(contentRuleActive)")
        lines.append("Transpiled Modules Loaded (Session): \(transpiledModulesCount)")
        if !recentFrames.isEmpty {
            lines.append("Recent Subframes: \(recentFrames.joined(separator: " | "))")
        }
        if !recentScriptEvents.isEmpty {
            lines.append("Recent Script Events: \(recentScriptEvents.joined(separator: " | "))")
        }
        if !loaderDiagnostics.isEmpty {
            let ldiag = loaderDiagnostics.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " | ")
            lines.append("Loader State: \(ldiag)")
        }
        lines.append("URL: \(currentURL?.absoluteString ?? "nil")")
        lines.append("Live WebView URL: \(mainWebView?.url?.absoluteString ?? "nil")")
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
            for e in capturedJSErrors.prefix(20) {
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
    let compatMode: WebCompatMode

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

        let handler = WeakScriptMessageHandler(context.coordinator)
        config.userContentController.add(handler, name: "claudeDiag")
        config.userContentController.add(handler, name: "claudeEvent")
        config.userContentController.add(handler, name: "claudeLoader")

        installUserScripts(on: config.userContentController, isDesktop: userAgentPreset.isDesktop)

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = ClaudeColors.uiBackground
        webView.scrollView.backgroundColor = ClaudeColors.uiBackground
        webView.allowsBackForwardNavigationGestures = true
        webView.customUserAgent = userAgentPreset.userAgentString
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator

        context.coordinator.lastAppliedPreset = userAgentPreset
        context.coordinator.lastAppliedCompatMode = compatMode
        controller.configureObservers(for: webView, preset: userAgentPreset, compatMode: compatMode)
        controller.initialLoadIfNeeded(webView: webView, preset: userAgentPreset, compatMode: compatMode)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        if context.coordinator.lastAppliedPreset != userAgentPreset {
            context.coordinator.lastAppliedPreset = userAgentPreset
            context.coordinator.lastAppliedCompatMode = compatMode
            let ucc = webView.configuration.userContentController
            ucc.removeAllUserScripts()
            installUserScripts(on: ucc, isDesktop: userAgentPreset.isDesktop)
            self.controller.currentCompatMode = compatMode
            self.controller.applyUserAgent(userAgentPreset, reloadPage: true)
        } else if context.coordinator.lastAppliedCompatMode != compatMode {
            context.coordinator.lastAppliedCompatMode = compatMode
            self.controller.applyCompatMode(compatMode, reloadPage: true)
        } else if webView.customUserAgent != userAgentPreset.userAgentString {
            webView.customUserAgent = userAgentPreset.userAgentString
        }
    }

    private func installUserScripts(on ucc: WKUserContentController, isDesktop: Bool) {
        if ClaudeWebController.isBundledCyberKitActive {
            ucc.addUserScript(WKUserScript(
                source: Self.buildCyberKitStartScript(isDesktop: isDesktop),
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            ))
            ucc.addUserScript(WKUserScript(
                source: Self.polishCSSJS,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true
            ))
            return
        }

        ucc.addUserScript(WKUserScript(
            source: Self.buildStartScript(isDesktop: isDesktop),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        ucc.addUserScript(WKUserScript(
            source: Self.moduleHookJS,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))
        ucc.addUserScript(WKUserScript(
            source: Self.polishCSSJS,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        ))
    }

    private static func buildCyberKitStartScript(isDesktop: Bool) -> String {
        let desktopFlag = isDesktop ? "true" : "false"
        return """
        (function() {
            window.__claude16Errors = window.__claude16Errors || [];
            if (\(desktopFlag)) {
                try {
                    Object.defineProperty(Navigator.prototype, 'platform', {
                        get: function() { return 'MacIntel'; },
                        configurable: true
                    });
                } catch (_) {}
            }
            window.addEventListener('error', function(e) {
                try {
                    var msg = e && e.message ? String(e.message) : 'Script error';
                    if (window.__claude16Errors.length < 30) window.__claude16Errors.push(msg);
                } catch (_) {}
            }, true);
            window.addEventListener('unhandledrejection', function(e) {
                try {
                    var reason = e && e.reason ? String(e.reason.message || e.reason) : 'Unhandled rejection';
                    if (window.__claude16Errors.length < 30) window.__claude16Errors.push(reason);
                } catch (_) {}
            });
        })();
        """
    }

    // MARK: - Injected iOS 16 WebKit Scripts

    private static let polishCSSJS = """
    (function() {
        var style = document.createElement('style');
        style.textContent = 'html, body { -webkit-tap-highlight-color: transparent; }';
        (document.head || document.documentElement).appendChild(style);
    })();
    """

    static func buildStartScript(isDesktop: Bool) -> String {
        let desktopFlag = isDesktop ? "true" : "false"
        return """
        (function() {
            var __CLAUDE16_IS_DESKTOP = \(desktopFlag);
            \(lookbehindRegExpJS)
            \(modernWebKitPolyfillsJS)
        })();
        """
    }

    /// Intercepts claude.ai's <script type="importmap"> and <script type="module" src="https://assets-proxy.anthropic.com/...">
    /// so Swift's ClaudeModuleLoader fetches, transpiles (lookbehind + static{}), and runs them cleanly via `.page`.
    static let moduleHookJS = #"""
    (function() {
        'use strict';
        if (window.__clLoaderInstalled) return;
        window.__clLoaderInstalled = true;

        window.__clMods = Object.create(null);
        window.__clImportMap = Object.create(null);
        window.__clImportMapScopes = Object.create(null);
        window.__clPendingDyn = Object.create(null);
        window.__clBootedEntries = Object.create(null);
        var dynSeq = 1;
        var inlineSeq = 1;

        function canonicalUrl(u) {
            try {
                var parsed = new URL(u, window.location.href);
                if (parsed.search) {
                    var sp = new URLSearchParams(parsed.search);
                    if (sp.get('again') === '1') {
                        sp.delete('again');
                        var s = sp.toString();
                        parsed.search = s ? ('?' + s) : '';
                    }
                }
                return parsed.href;
            } catch (_) {
                return u;
            }
        }

        function lookupImportTable(key, tbl) {
            if (!tbl) return null;
            if (Object.prototype.hasOwnProperty.call(tbl, key) && tbl[key]) return tbl[key];
            var bestPfx = '';
            var bestTgt = '';
            var keys = Object.keys(tbl);
            for (var i = 0; i < keys.length; i++) {
                var k = keys[i];
                if (k.length > bestPfx.length && k.charAt(k.length - 1) === '/' && key.indexOf(k) === 0) {
                    bestPfx = k;
                    bestTgt = tbl[k];
                }
            }
            return bestPfx ? (bestTgt + key.slice(bestPfx.length)) : null;
        }

        function resolveImportMap(spec, baseUrl) {
            var base = baseUrl || (typeof document !== 'undefined' && document.baseURI) || window.location.href;
            // 1. Check matching scopes (longest matching scope prefix first)
            var scopeKeys = Object.keys(window.__clImportMapScopes).sort(function(a, b) { return b.length - a.length; });
            for (var si = 0; si < scopeKeys.length; si++) {
                var sc = scopeKeys[si];
                if (base.indexOf(sc) === 0) {
                    var m1 = lookupImportTable(spec, window.__clImportMapScopes[sc]);
                    if (m1) return m1;
                }
            }
            // 2. Top-level bare / exact / prefix match
            var direct = lookupImportTable(spec, window.__clImportMap);
            if (direct) return direct;
            // 3. Relative URL resolution, then re-check scopes & imports
            try {
                var abs = new URL(spec, base).href;
                for (var sj = 0; sj < scopeKeys.length; sj++) {
                    if (base.indexOf(scopeKeys[sj]) === 0) {
                        var m2 = lookupImportTable(abs, window.__clImportMapScopes[scopeKeys[sj]]);
                        if (m2) return m2;
                    }
                }
                var mappedAbs = lookupImportTable(abs, window.__clImportMap);
                return mappedAbs || abs;
            } catch (_) {
                return spec;
            }
        }

        window.__clResolveMeta = resolveImportMap;

        function ensureMod(key) {
            var k = canonicalUrl(key);
            if (window.__clMods[key]) return window.__clMods[key];
            if (window.__clMods[k]) {
                window.__clMods[key] = window.__clMods[k];
                return window.__clMods[k];
            }
            var obj = Object.create(null);
            window.__clMods[key] = obj;
            window.__clMods[k] = obj;
            return obj;
        }

        window.__clGet = function(u) {
            var resolved = resolveImportMap(u, window.location.href);
            if (window.__clMods[resolved]) return window.__clMods[resolved];
            var cu = canonicalUrl(resolved);
            if (window.__clMods[cu]) return window.__clMods[cu];
            return ensureMod(resolved);
        };

        window.__clDef = function(exp, name, getter) {
            try {
                Object.defineProperty(exp, name, {
                    enumerable: true,
                    configurable: true,
                    get: getter
                });
            } catch (_) {}
        };

        window.__clReexport = function(exp, src) {
            if (!src) return;
            var keys = Object.keys(src);
            for (var i = 0; i < keys.length; i++) {
                (function(k) {
                    if (k !== 'default' && !Object.prototype.hasOwnProperty.call(exp, k)) {
                        window.__clDef(exp, k, function() { return src[k]; });
                    }
                })(keys[i]);
            }
        };

        window.__clRun = function(aliases, fn) {
            var exp = null;
            for (var j = 0; j < aliases.length; j++) {
                if (window.__clMods[aliases[j]]) { exp = window.__clMods[aliases[j]]; break; }
                var cu = canonicalUrl(aliases[j]);
                if (window.__clMods[cu]) { exp = window.__clMods[cu]; break; }
            }
            if (!exp) exp = Object.create(null);
            for (var i = 0; i < aliases.length; i++) {
                window.__clMods[aliases[i]] = exp;
                window.__clMods[canonicalUrl(aliases[i])] = exp;
            }
            try {
                fn(exp);
            } catch (err) {
                var msg = 'ModuleEval(' + (aliases[0] || '') + '): ' + (err && err.stack ? err.stack : String(err));
                if (window.__claude16Errors && window.__claude16Errors.length < 30) {
                    window.__claude16Errors.push(msg.slice(0, 320));
                }
                if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.claudeDiag) {
                    window.webkit.messageHandlers.claudeDiag.postMessage(msg.slice(0, 320));
                }
                throw err;
            }
            return exp;
        };

        window.__clRunAsync = function(aliases, fn) {
            var exp = window.__clRun(aliases, function() {});
            try {
                var p = fn(exp);
                if (p && typeof p.then === 'function') {
                    p.catch(function(err) {
                        var msg = 'ModuleAsyncEval(' + (aliases[0] || '') + '): ' + (err && err.stack ? err.stack : String(err));
                        if (window.__claude16Errors && window.__claude16Errors.length < 30) {
                            window.__claude16Errors.push(msg.slice(0, 320));
                        }
                        if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.claudeDiag) {
                            window.webkit.messageHandlers.claudeDiag.postMessage(msg.slice(0, 320));
                        }
                    });
                }
            } catch (err) {
                var msg = 'ModuleEval(' + (aliases[0] || '') + '): ' + (err && err.stack ? err.stack : String(err));
                if (window.__claude16Errors && window.__claude16Errors.length < 30) {
                    window.__claude16Errors.push(msg.slice(0, 320));
                }
                throw err;
            }
            return exp;
        };

        window.__clDyn = function(baseUrl, spec) {
            var abs = resolveImportMap(spec, baseUrl);
            if (window.__clMods[abs]) return Promise.resolve(window.__clMods[abs]);
            var cu = canonicalUrl(abs);
            if (window.__clMods[cu]) return Promise.resolve(window.__clMods[cu]);

            return new Promise(function(resolve, reject) {
                var cid = dynSeq++;
                window.__clPendingDyn[cid] = { resolve: resolve, reject: reject, url: abs };
                try {
                    window.webkit.messageHandlers.claudeLoader.postMessage({
                        type: 'dynamicImport',
                        url: abs,
                        callId: cid,
                        importMap: window.__clImportMap
                    });
                } catch (e) {
                    delete window.__clPendingDyn[cid];
                    reject(e);
                }
            });
        };

        window.__clResolveDyn = function(callId, resolvedUrl) {
            var entry = window.__clPendingDyn[callId];
            if (!entry) return;
            delete window.__clPendingDyn[callId];
            entry.resolve(window.__clGet(resolvedUrl || entry.url));
        };

        window.__clRejectDyn = function(callId, msg) {
            var entry = window.__clPendingDyn[callId];
            if (!entry) return;
            delete window.__clPendingDyn[callId];
            entry.reject(new Error(msg || 'Failed to load dynamic module'));
        };

        // Prevent synthetic error events from WKContentRuleList blocking raw assets-proxy scripts
        // from triggering claude.ai's __earlyRun error page.
        window.addEventListener('error', function(e) {
            var t = e && e.target;
            if (t && t !== window && (t.tagName === 'SCRIPT' || t.tagName === 'LINK')) {
                var u = t.src || t.href || '';
                if (u.indexOf('assets-proxy.anthropic.com') !== -1 && /\.(m?js)(\?|$)/i.test(u)) {
                    e.stopImmediatePropagation();
                    e.preventDefault();
                }
            }
        }, true);

        function applyImportMapText(rawText) {
            if (!rawText) return false;
            try {
                var parsed = JSON.parse(rawText);
                var docBase = (typeof document !== 'undefined' && document.baseURI) || window.location.href;
                var changed = false;
                if (parsed && parsed.imports) {
                    var ks = Object.keys(parsed.imports);
                    for (var i = 0; i < ks.length; i++) {
                        var val = parsed.imports[ks[i]];
                        try { val = new URL(val, docBase).href; } catch (_) {}
                        if (window.__clImportMap[ks[i]] !== val) {
                            window.__clImportMap[ks[i]] = val;
                            changed = true;
                        }
                    }
                }
                if (parsed && parsed.scopes) {
                    var sk = Object.keys(parsed.scopes);
                    for (var j = 0; j < sk.length; j++) {
                        var scopeUrl = sk[j];
                        try { scopeUrl = new URL(scopeUrl, docBase).href; } catch (_) {}
                        var dst = window.__clImportMapScopes[scopeUrl] || (window.__clImportMapScopes[scopeUrl] = Object.create(null));
                        var inner = parsed.scopes[sk[j]];
                        var ik = Object.keys(inner);
                        for (var m = 0; m < ik.length; m++) {
                            var iv = inner[ik[m]];
                            try { iv = new URL(iv, docBase).href; } catch (_) {}
                            dst[ik[m]] = iv;
                        }
                    }
                }
                return changed;
            } catch (_) {
                return false;
            }
        }

        function scanImportMaps() {
            if (!document || !document.querySelectorAll) return;
            var maps = document.querySelectorAll('script[type="importmap"]');
            for (var i = 0; i < maps.length; i++) {
                applyImportMapText(maps[i].textContent);
            }
        }

        function inspectNode(node) {
            if (!node) return;
            if (node.nodeType === 3) {
                var p = node.parentNode;
                if (p && p.tagName === 'SCRIPT' && p.type === 'importmap') {
                    if (applyImportMapText(p.textContent)) {
                        try {
                            window.webkit.messageHandlers.claudeLoader.postMessage({
                                type: 'updateImportMap',
                                url: window.location.href,
                                importMap: window.__clImportMap
                            });
                        } catch (_) {}
                    }
                }
                return;
            }
            if (node.nodeType !== 1) return;
            if (node.tagName === 'SCRIPT') {
                if (node.type === 'importmap') {
                    applyImportMapText(node.textContent);
                } else if (node.src && node.src.indexOf('assets-proxy.anthropic.com') !== -1 && /\.(m?js)(\?|$)/i.test(node.src)) {
                    node.onerror = null;
                    scanImportMaps();
                    var rawSrc = node.src;
                    var effectiveSrc = resolveImportMap(rawSrc, window.location.href);
                    if (!window.__clBootedEntries[effectiveSrc]) {
                        window.__clBootedEntries[effectiveSrc] = true;
                        try {
                            window.webkit.messageHandlers.claudeLoader.postMessage({
                                type: 'bootEntry',
                                url: effectiveSrc,
                                importMap: window.__clImportMap
                            });
                        } catch (_) {}
                    }
                } else if (node.src) {
                    if (!node.dataset.cl16Seen) {
                        node.dataset.cl16Seen = '1';
                        try {
                            if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.claudeEvent) {
                                window.webkit.messageHandlers.claudeEvent.postMessage('ExtScript:' + String(node.src).slice(0, 120));
                            }
                        } catch (_) {}
                    }
                } else if (node.type === 'module' && !node.src && node.textContent && !node.dataset.cl16Handled) {
                    var txt = node.textContent;
                    if (txt.indexOf('assets-proxy.anthropic.com') !== -1 || txt.indexOf('(?<=') !== -1 || txt.indexOf('(?<!') !== -1 || /\bstatic\s*\{/.test(txt) || /\bimport\b/.test(txt)) {
                        node.dataset.cl16Handled = '1';
                        node.textContent = '';
                        scanImportMaps();
                        try {
                            window.webkit.messageHandlers.claudeLoader.postMessage({
                                type: 'inlineModule',
                                url: window.location.href,
                                code: txt,
                                inlineId: String(inlineSeq++),
                                importMap: window.__clImportMap
                            });
                        } catch (_) {}
                    }
                }
            }
            if (node.querySelectorAll) {
                var inner = node.querySelectorAll('script');
                for (var j = 0; j < inner.length; j++) {
                    inspectNode(inner[j]);
                }
            }
        }

        try {
            var obs = new MutationObserver(function(mutations) {
                for (var i = 0; i < mutations.length; i++) {
                    var mut = mutations[i];
                    if (mut.type === 'characterData') {
                        inspectNode(mut.target);
                        continue;
                    }
                    var added = mut.addedNodes;
                    for (var j = 0; j < added.length; j++) {
                        inspectNode(added[j]);
                    }
                }
            });
            obs.observe(document, { childList: true, subtree: true, characterData: true });
        } catch (_) {}

        function scanAll() {
            scanImportMaps();
            var scripts = document.querySelectorAll('script');
            for (var i = 0; i < scripts.length; i++) {
                inspectNode(scripts[i]);
            }
        }
        document.addEventListener('DOMContentLoaded', scanAll);
        window.addEventListener('load', scanAll);
    })();
    """#

    /// Runtime lookbehind assertion compiler (`(?<=...)` and `(?<!...)`) for iOS 16.0 JavaScriptCore.
    static let lookbehindRegExpJS = #"""
    (function() {
        'use strict';
        var OrigRegExp = globalThis.RegExp;
        var hasIndicesSupport = false;
        try { new OrigRegExp('a', 'd'); hasIndicesSupport = true; } catch (_) {}
        var rxCache = Object.create(null);

        function countOuterCaptures(patSlice) {
            var c = 0;
            var idx = 0;
            var len = patSlice.length;
            while (idx < len) {
                var ch = patSlice[idx];
                if (ch === '\\' && idx + 1 < len) { idx += 2; continue; }
                if (ch === '[') {
                    idx++;
                    if (idx < len && patSlice[idx] === '^') idx++;
                    if (idx < len && patSlice[idx] === ']') idx++;
                    while (idx < len) {
                        if (patSlice[idx] === '\\' && idx + 1 < len) { idx += 2; continue; }
                        if (patSlice[idx] === ']') { idx++; break; }
                        idx++;
                    }
                    continue;
                }
                if (ch === '(') {
                    if (patSlice[idx + 1] !== '?') c++;
                    else if (patSlice[idx + 2] === '<' && patSlice[idx + 3] !== '=' && patSlice[idx + 3] !== '!') c++;
                }
                idx++;
            }
            return c;
        }

        function parseLookbehinds(pat) {
            var out = '';
            var i = 0;
            var n = pat.length;
            var origGroupCount = 0;
            var newGroupCount = 0;
            var origToNew = [0];
            var sentinels = [];

            while (i < n) {
                var c = pat[i];
                if (c === '\\' && i + 1 < n) {
                    out += pat.slice(i, i + 2);
                    i += 2;
                    continue;
                }
                if (c === '[') {
                    var clsEnd = i + 1;
                    if (clsEnd < n && pat[clsEnd] === '^') clsEnd++;
                    if (clsEnd < n && pat[clsEnd] === ']') clsEnd++;
                    while (clsEnd < n) {
                        if (pat[clsEnd] === '\\' && clsEnd + 1 < n) { clsEnd += 2; continue; }
                        if (pat[clsEnd] === ']') { clsEnd++; break; }
                        clsEnd++;
                    }
                    out += pat.slice(i, clsEnd);
                    i = clsEnd;
                    continue;
                }
                if (c === '(') {
                    if (pat.slice(i, i + 4) === '(?<=' || pat.slice(i, i + 4) === '(?<!') {
                        var isNeg = (pat[i + 3] === '!');
                        var bodyStart = i + 4;
                        var j = bodyStart;
                        var depth = 1;
                        while (j < n && depth > 0) {
                            var jc = pat[j];
                            if (jc === '\\' && j + 1 < n) { j += 2; continue; }
                            if (jc === '[') {
                                j++;
                                if (j < n && pat[j] === '^') j++;
                                if (j < n && pat[j] === ']') j++;
                                while (j < n) {
                                    if (pat[j] === '\\' && j + 1 < n) { j += 2; continue; }
                                    if (pat[j] === ']') { j++; break; }
                                    j++;
                                }
                                continue;
                            }
                            if (jc === '(') depth++;
                            else if (jc === ')') depth--;
                            j++;
                        }
                        var inner = pat.slice(bodyStart, j - 1);
                        var innerCapCount = countOuterCaptures(inner);
                        var innerMap = [];
                        for (var ic = 0; ic < innerCapCount; ic++) {
                            origGroupCount++;
                            innerMap.push(origGroupCount);
                        }
                        newGroupCount++;
                        sentinels.push({ newGroupIdx: newGroupCount, negative: isNeg, inner: inner, innerMap: innerMap });
                        out += '()';
                        i = j;
                        continue;
                    }
                    if (pat[i + 1] === '?') {
                        if (pat[i + 2] === '<' && pat[i + 3] !== '=' && pat[i + 3] !== '!') {
                            origGroupCount++;
                            newGroupCount++;
                            origToNew[origGroupCount] = newGroupCount;
                            var gt = pat.indexOf('>', i + 3);
                            if (gt !== -1) {
                                out += pat.slice(i, gt + 1);
                                i = gt + 1;
                                continue;
                            }
                        }
                        out += pat.slice(i, i + 2);
                        i += 2;
                        continue;
                    }
                    origGroupCount++;
                    newGroupCount++;
                    origToNew[origGroupCount] = newGroupCount;
                    out += '(';
                    i++;
                    continue;
                }
                out += c;
                i++;
            }

            // Remap numeric backreferences (\1 .. \99) outside character classes when sentinels shifted group indices
            if (sentinels.length > 0 && origGroupCount > 0) {
                var remapped = '';
                var ri = 0;
                var rn = out.length;
                while (ri < rn) {
                    var rc = out[ri];
                    if (rc === '[' ) {
                        var ce = ri + 1;
                        if (ce < rn && out[ce] === '^') ce++;
                        if (ce < rn && out[ce] === ']') ce++;
                        while (ce < rn) {
                            if (out[ce] === '\\' && ce + 1 < rn) { ce += 2; continue; }
                            if (out[ce] === ']') { ce++; break; }
                            ce++;
                        }
                        remapped += out.slice(ri, ce);
                        ri = ce;
                        continue;
                    }
                    if (rc === '\\' && ri + 1 < rn) {
                        var d1 = out[ri + 1];
                        if (d1 >= '1' && d1 <= '9') {
                            var numEnd = ri + 2;
                            while (numEnd < rn && out[numEnd] >= '0' && out[numEnd] <= '9') numEnd++;
                            var num = parseInt(out.slice(ri + 1, numEnd), 10);
                            if (num <= origGroupCount && origToNew[num]) {
                                remapped += '\\' + origToNew[num];
                                ri = numEnd;
                                continue;
                            }
                        }
                        remapped += out.slice(ri, ri + 2);
                        ri += 2;
                        continue;
                    }
                    remapped += rc;
                    ri++;
                }
                out = remapped;
            }

            return {
                stripped: out,
                origGroupCount: origGroupCount,
                origToNew: origToNew,
                sentinels: sentinels
            };
        }

        function adaptAnchorsForSuffixTest(inner, wasMultiline) {
            if (!wasMultiline) return inner;
            var out = '';
            var i = 0;
            var n = inner.length;
            while (i < n) {
                var c = inner[i];
                if (c === '\\' && i + 1 < n) { out += inner.slice(i, i + 2); i += 2; continue; }
                if (c === '[') {
                    var ce = i + 1;
                    if (ce < n && inner[ce] === '^') ce++;
                    if (ce < n && inner[ce] === ']') ce++;
                    while (ce < n) {
                        if (inner[ce] === '\\' && ce + 1 < n) { ce += 2; continue; }
                        if (inner[ce] === ']') { ce++; break; }
                        ce++;
                    }
                    out += inner.slice(i, ce);
                    i = ce;
                    continue;
                }
                if (c === '^') { out += '(?:^|\\n)'; i++; continue; }
                if (c === '$') { out += '(?=\\n|$)'; i++; continue; }
                out += c;
                i++;
            }
            return out;
        }

        function buildWrappedRegExp(pattern, flags) {
            var origFlags = flags ? String(flags) : '';
            var patStr = String(pattern);
            if (patStr.indexOf('(?<=') === -1 && patStr.indexOf('(?<!') === -1) {
                return new OrigRegExp(patStr, origFlags);
            }

            var key = patStr + '\u0000' + origFlags;
            var meta = rxCache[key];
            if (!meta) {
                var parsed = parseLookbehinds(patStr);
                var subFlags = origFlags.replace(/[gydm]/g, '');
                var wasMultiline = origFlags.indexOf('m') !== -1;
                for (var s = 0; s < parsed.sentinels.length; s++) {
                    var sent = parsed.sentinels[s];
                    var adapted = adaptAnchorsForSuffixTest(sent.inner, wasMultiline);
                    try {
                        sent.subRe = buildWrappedRegExp('(?:' + adapted + ')$', subFlags);
                    } catch (_) {
                        sent.subRe = null;
                    }
                }
                var baseFlags = origFlags.replace(/[gy]/g, '');
                if (hasIndicesSupport && baseFlags.indexOf('d') === -1) baseFlags += 'd';
                var searchFlags = baseFlags + 'g';
                var searchRe;
                try {
                    searchRe = new OrigRegExp(parsed.stripped, searchFlags);
                } catch (_) {
                    // Safety fallback stripping remaining assertions if unexpected syntax occurred
                    var safeStripped = patStr.replace(/\(\?<[=!][^)]*\)/g, '');
                    return new OrigRegExp(safeStripped, origFlags);
                }
                meta = { parsed: parsed, searchRe: searchRe, origFlags: origFlags };
                rxCache[key] = meta;
            }

            var wantGlobal = origFlags.indexOf('g') !== -1;
            var wantSticky = origFlags.indexOf('y') !== -1;
            var wantUnicode = origFlags.indexOf('u') !== -1;
            var wantIndices = origFlags.indexOf('d') !== -1;
            var cleanFlags = origFlags.replace(/d/g, '');
            var wrapper = new OrigRegExp('(?:)', cleanFlags);

            function verifySentinels(str, m, sentCaptures) {
                var sents = meta.parsed.sentinels;
                for (var k = 0; k < sents.length; k++) {
                    var st = sents[k];
                    if (m[st.newGroupIdx] === undefined) continue;
                    if (!st.subRe) continue;
                    var pos = (hasIndicesSupport && m.indices && m.indices[st.newGroupIdx]) ? m.indices[st.newGroupIdx][0] : m.index;
                    var prefix = str.slice(0, pos);
                    if (st.innerMap && st.innerMap.length > 0 && !st.negative) {
                        var sm = st.subRe.exec(prefix);
                        if (!sm) return false;
                        for (var im = 0; im < st.innerMap.length; im++) {
                            sentCaptures[st.innerMap[im]] = sm[im + 1];
                        }
                    } else {
                        var matched = st.subRe.test(prefix);
                        if (st.negative ? matched : !matched) return false;
                    }
                }
                return true;
            }

            function formatMatch(m, sentCaptures) {
                var parsed = meta.parsed;
                var res = [m[0]];
                for (var g = 1; g <= parsed.origGroupCount; g++) {
                    if (sentCaptures && Object.prototype.hasOwnProperty.call(sentCaptures, g)) {
                        res.push(sentCaptures[g]);
                    } else if (parsed.origToNew[g] !== undefined) {
                        res.push(m[parsed.origToNew[g]]);
                    } else {
                        res.push(undefined);
                    }
                }
                res.index = m.index;
                res.input = m.input;
                res.groups = m.groups;
                if (wantIndices && m.indices) {
                    var idxArr = [m.indices[0]];
                    for (var g2 = 1; g2 <= parsed.origGroupCount; g2++) {
                        if (parsed.origToNew[g2] !== undefined) {
                            idxArr.push(m.indices[parsed.origToNew[g2]]);
                        } else {
                            idxArr.push(undefined);
                        }
                    }
                    idxArr.groups = m.indices.groups;
                    res.indices = idxArr;
                }
                return res;
            }

            function stepCursor(str, idx) {
                if (idx >= str.length) return idx + 1;
                if (wantUnicode) {
                    var code = str.charCodeAt(idx);
                    if (code >= 0xD800 && code <= 0xDBFF && idx + 1 < str.length) {
                        var low = str.charCodeAt(idx + 1);
                        if (low >= 0xDC00 && low <= 0xDFFF) return idx + 2;
                    }
                }
                return idx + 1;
            }

            function runExec(input) {
                var str = String(input);
                var cursor = (wantGlobal || wantSticky) ? (wrapper.lastIndex | 0) : 0;
                if (cursor < 0) cursor = 0;
                if (cursor > str.length) {
                    if (wantGlobal || wantSticky) wrapper.lastIndex = 0;
                    return null;
                }
                var re = meta.searchRe;
                while (cursor <= str.length) {
                    re.lastIndex = cursor;
                    var m = re.exec(str);
                    if (!m) {
                        if (wantGlobal || wantSticky) wrapper.lastIndex = 0;
                        return null;
                    }
                    if (wantSticky && m.index !== cursor) {
                        wrapper.lastIndex = 0;
                        return null;
                    }
                    var sentCaptures = Object.create(null);
                    if (verifySentinels(str, m, sentCaptures)) {
                        if (wantGlobal || wantSticky) {
                            wrapper.lastIndex = m.index + m[0].length;
                        }
                        return formatMatch(m, sentCaptures);
                    }
                    if (wantSticky) {
                        wrapper.lastIndex = 0;
                        return null;
                    }
                    cursor = stepCursor(str, m.index);
                }
                if (wantGlobal || wantSticky) wrapper.lastIndex = 0;
                return null;
            }

            Object.defineProperty(wrapper, 'source', { get: function() { return patStr; }, configurable: true });
            Object.defineProperty(wrapper, 'flags', { get: function() { return origFlags; }, configurable: true });
            Object.defineProperty(wrapper, 'global', { get: function() { return wantGlobal; }, configurable: true });
            Object.defineProperty(wrapper, 'ignoreCase', { get: function() { return origFlags.indexOf('i') !== -1; }, configurable: true });
            Object.defineProperty(wrapper, 'multiline', { get: function() { return origFlags.indexOf('m') !== -1; }, configurable: true });
            Object.defineProperty(wrapper, 'dotAll', { get: function() { return origFlags.indexOf('s') !== -1; }, configurable: true });
            Object.defineProperty(wrapper, 'unicode', { get: function() { return wantUnicode; }, configurable: true });
            Object.defineProperty(wrapper, 'sticky', { get: function() { return wantSticky; }, configurable: true });
            Object.defineProperty(wrapper, 'hasIndices', { get: function() { return wantIndices; }, configurable: true });
            wrapper.toString = function() { return '/' + patStr + '/' + origFlags; };

            wrapper.exec = runExec;
            wrapper.test = function(input) { return runExec(input) !== null; };

            wrapper[Symbol.match] = function(input) {
                var str = String(input);
                if (!wantGlobal) return runExec(str);
                wrapper.lastIndex = 0;
                var results = [];
                while (true) {
                    var m = runExec(str);
                    if (!m) break;
                    results.push(m[0]);
                    if (m[0] === '') wrapper.lastIndex = stepCursor(str, wrapper.lastIndex);
                }
                return results.length > 0 ? results : null;
            };

            wrapper[Symbol.matchAll] = function(input) {
                var str = String(input);
                var clone = buildWrappedRegExp(patStr, origFlags);
                clone.lastIndex = wrapper.lastIndex;
                return (function*() {
                    while (true) {
                        var m = clone.exec(str);
                        if (!m) break;
                        yield m;
                        if (!wantGlobal) break;
                        if (m[0] === '') clone.lastIndex = stepCursor(str, clone.lastIndex);
                    }
                })();
            };

            wrapper[Symbol.search] = function(input) {
                var prev = wrapper.lastIndex;
                var clone = buildWrappedRegExp(patStr, origFlags.replace(/g/g, ''));
                var m = clone.exec(String(input));
                wrapper.lastIndex = prev;
                return m ? m.index : -1;
            };

            wrapper[Symbol.replace] = function(input, replaceValue) {
                var str = String(input);
                var functional = typeof replaceValue === 'function';
                var repStr = functional ? '' : String(replaceValue);
                var matches = [];
                if (wantGlobal) {
                    wrapper.lastIndex = 0;
                    while (true) {
                        var m = runExec(str);
                        if (!m) break;
                        matches.push(m);
                        if (m[0] === '') wrapper.lastIndex = stepCursor(str, wrapper.lastIndex);
                    }
                } else {
                    var single = runExec(str);
                    if (single) matches.push(single);
                }
                if (matches.length === 0) return str;
                var result = '';
                var nextPos = 0;
                for (var i = 0; i < matches.length; i++) {
                    var mt = matches[i];
                    if (mt.index < nextPos) continue;
                    result += str.slice(nextPos, mt.index);
                    if (functional) {
                        var args = [mt[0]];
                        for (var a = 1; a < mt.length; a++) args.push(mt[a]);
                        args.push(mt.index, str);
                        if (mt.groups !== undefined) args.push(mt.groups);
                        result += String(replaceValue.apply(undefined, args));
                    } else {
                        result += repStr.replace(/\$(?:\$|&|`|'|(\d\d?)|<([^>]+)>)/g, function(tok, numStr, gName) {
                            if (tok === '$$') return '$';
                            if (tok === '$&') return mt[0];
                            if (tok === '$`') return str.slice(0, mt.index);
                            if (tok === "$'") return str.slice(mt.index + mt[0].length);
                            if (gName) return (mt.groups && mt.groups[gName] !== undefined) ? mt.groups[gName] : '';
                            if (numStr) {
                                var n = parseInt(numStr, 10);
                                if (n >= 1 && n < mt.length) return mt[n] === undefined ? '' : mt[n];
                            }
                            return tok;
                        });
                    }
                    nextPos = mt.index + mt[0].length;
                }
                result += str.slice(nextPos);
                return result;
            };

            wrapper[Symbol.split] = function(input, limit) {
                var str = String(input);
                var lim = limit === undefined ? 0xFFFFFFFF : (limit >>> 0);
                if (lim === 0) return [];
                var splitter = buildWrappedRegExp(patStr, origFlags.replace(/y/g, '') + (wantGlobal ? '' : 'g'));
                if (str.length === 0) {
                    var zm = splitter.exec(str);
                    return zm ? [] : [''];
                }
                var out = [];
                var p = 0;
                var q = 0;
                while (q < str.length) {
                    splitter.lastIndex = q;
                    var m = splitter.exec(str);
                    if (!m) break;
                    var e = m.index + m[0].length;
                    if (e === p && m[0].length === 0) {
                        q = stepCursor(str, q);
                        continue;
                    }
                    out.push(str.slice(p, m.index));
                    if (out.length === lim) return out;
                    for (var c = 1; c < m.length; c++) {
                        out.push(m[c]);
                        if (out.length === lim) return out;
                    }
                    p = e;
                    q = e;
                }
                out.push(str.slice(p));
                return out;
            };

            return wrapper;
        }

        globalThis.__claudeRX = buildWrappedRegExp;

        var PatchedRegExp = function(pattern, flags) {
            if (pattern instanceof OrigRegExp) {
                var f = flags !== undefined ? flags : pattern.flags;
                return buildWrappedRegExp(pattern.source, f);
            }
            var p = pattern === undefined ? '' : String(pattern);
            var fl = flags === undefined ? '' : String(flags);
            if (p.indexOf('(?<=') !== -1 || p.indexOf('(?<!') !== -1) {
                return buildWrappedRegExp(p, fl);
            }
            return new OrigRegExp(pattern, flags);
        };
        PatchedRegExp.prototype = OrigRegExp.prototype;
        try { Object.setPrototypeOf(PatchedRegExp, OrigRegExp); } catch (_) {}
        globalThis.RegExp = PatchedRegExp;
    })();
    """#

    static let modernWebKitPolyfillsJS = #"""
    'use strict';
    function safeRun(fn) {
        try { fn(); } catch (_) {}
    }

    // 0. Capture runtime JS errors, unhandled rejections, and resource/CSP errors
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
                var u = e.target.src || e.target.href || '';
                if (u.indexOf('assets-proxy.anthropic.com') !== -1 && /\.(m?js)(\?|$)/i.test(u)) return;
                reportErr('ResourceError <' + e.target.tagName + '>: ' + (u || 'inline'));
            } else if (e) {
                reportErr('JSError: ' + e.message + ' @ ' + (e.filename || '') + ':' + (e.lineno || 0) + ':' + (e.colno || 0));
            }
        }, true);
        window.addEventListener('unhandledrejection', function(e) {
            var r = e && e.reason ? (e.reason.stack || e.reason.message || String(e.reason)) : 'unknown';
            reportErr('UnhandledRejection: ' + r);
        });
        document.addEventListener('securitypolicyviolation', function(e) {
            reportErr('CSPViolation: ' + e.violatedDirective + ' blocked ' + (e.blockedURI || 'inline'));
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
        if (typeof CSSStyleSheet !== 'undefined') {
            var constructibleSheetWorks = false;
            try { new CSSStyleSheet(); constructibleSheetWorks = true; } catch (_) {}
            if (!constructibleSheetWorks) {
                var OrigCSSStyleSheet = CSSStyleSheet;
                var PatchedCSSStyleSheet = function() {
                    var styleEl = document.createElement('style');
                    styleEl.setAttribute('data-cl16-sheet', '1');
                    var host = document.head || document.documentElement;
                    if (host) host.appendChild(styleEl);
                    var sheet = styleEl.sheet;
                    if (sheet) {
                        sheet.replaceSync = function(text) {
                            styleEl.textContent = String(text || '');
                        };
                        sheet.replace = function(text) {
                            styleEl.textContent = String(text || '');
                            return Promise.resolve(sheet);
                        };
                        return sheet;
                    }
                    var fallbackRules = [];
                    return {
                        cssRules: fallbackRules,
                        rules: fallbackRules,
                        insertRule: function(rule, idx) {
                            var pos = typeof idx === 'number' ? Math.max(0, Math.min(idx, fallbackRules.length)) : 0;
                            fallbackRules.splice(pos, 0, { cssText: String(rule) });
                            styleEl.textContent = fallbackRules.map(function(r) { return r.cssText; }).join('\n');
                            return pos;
                        },
                        deleteRule: function(idx) {
                            if (idx >= 0 && idx < fallbackRules.length) fallbackRules.splice(idx, 1);
                            styleEl.textContent = fallbackRules.map(function(r) { return r.cssText; }).join('\n');
                        },
                        replaceSync: function(text) { styleEl.textContent = String(text || ''); },
                        replace: function(text) { styleEl.textContent = String(text || ''); return Promise.resolve(this); }
                    };
                };
                PatchedCSSStyleSheet.prototype = OrigCSSStyleSheet.prototype;
                globalThis.CSSStyleSheet = PatchedCSSStyleSheet;
            }
            if (!CSSStyleSheet.prototype.replaceSync) {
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
        }
        var attachAdoptedPolyfill = function(proto) {
            if (!proto || ('adoptedStyleSheets' in proto)) return;
            var store = new WeakMap();
            Object.defineProperty(proto, 'adoptedStyleSheets', {
                get: function() {
                    var arr = store.get(this);
                    if (!arr) { arr = []; store.set(this, arr); }
                    return arr;
                },
                set: function(list) {
                    var arr = Array.isArray(list) ? list.slice() : [];
                    store.set(this, arr);
                },
                configurable: true
            });
        };
        if (typeof Document !== 'undefined') attachAdoptedPolyfill(Document.prototype);
        if (typeof ShadowRoot !== 'undefined') attachAdoptedPolyfill(ShadowRoot.prototype);
        if (typeof navigator !== 'undefined' && !navigator.userActivation) {
            try {
                var uaState = { isActive: false, hasBeenActive: false };
                var markActive = function() { uaState.isActive = true; uaState.hasBeenActive = true; };
                if (typeof window !== 'undefined' && window.addEventListener) {
                    ['pointerdown', 'touchstart', 'keydown', 'mousedown'].forEach(function(ev) {
                        window.addEventListener(ev, markActive, true);
                    });
                }
                Object.defineProperty(navigator, 'userActivation', {
                    value: uaState,
                    configurable: true
                });
            } catch (_) {}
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
                var delay = (opts && typeof opts.timeout === 'number' && opts.timeout > 0)
                    ? Math.max(40, Math.min(opts.timeout, 250))
                    : 120;
                return setTimeout(function() {
                    cb({ didTimeout: false, timeRemaining: function() { return Math.max(0, 50 - (Date.now() - start)); } });
                }, delay);
            };
            window.cancelIdleCallback = function(id) { clearTimeout(id); };
        }
        if (typeof globalThis !== 'undefined' && !globalThis.scheduler) {
            globalThis.scheduler = {
                yield: function() { return new Promise(function(res) { setTimeout(res, 0); }); },
                postTask: function(fn, opts) {
                    var delay = (opts && typeof opts.delay === 'number' && opts.delay > 0) ? Math.min(opts.delay, 5000) : 0;
                    if (delay > 0) {
                        return new Promise(function(res, rej) {
                            setTimeout(function() {
                                try { res(fn()); } catch (err) { rej(err); }
                            }, delay);
                        });
                    }
                    return Promise.resolve().then(fn);
                }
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

    // 11. Guard iOS 16.0 WebKit against module Workers & capture Worker/IDB crash breadcrumbs
    safeRun(function() {
        if (typeof globalThis.Worker === 'function') {
            var OrigWorker = globalThis.Worker;
            var PatchedWorker = function(scriptURL, options) {
                var u = String(scriptURL || '');
                var isMod = options && options.type === 'module';
                var wname = options && options.name ? String(options.name) : '';
                try {
                    if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.claudeEvent) {
                        window.webkit.messageHandlers.claudeEvent.postMessage('Worker:' + (isMod ? 'mod:' : '') + (wname || u.slice(0, 80)));
                    }
                } catch (_) {}
                if (isMod) {
                    throw new TypeError('Module Worker skipped on iOS 16: ' + (wname || u.slice(0, 60)));
                }
                return options !== undefined ? new OrigWorker(scriptURL, options) : new OrigWorker(scriptURL);
            };
            PatchedWorker.prototype = OrigWorker.prototype;
            try { Object.setPrototypeOf(PatchedWorker, OrigWorker); } catch (_) {}
            globalThis.Worker = PatchedWorker;
        }
        if (typeof indexedDB !== 'undefined' && typeof indexedDB.open === 'function') {
            var origIDBOpen = indexedDB.open.bind(indexedDB);
            indexedDB.open = function(name) {
                try {
                    if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.claudeEvent) {
                        window.webkit.messageHandlers.claudeEvent.postMessage('IDB.open:' + String(name || ''));
                    }
                } catch (_) {}
                return origIDBOpen.apply(this, arguments);
            };
        }
    });
    """#

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate, WKScriptMessageHandler {
        let controller: ClaudeWebController
        var lastAppliedPreset: WebUserAgentPreset?
        var lastAppliedCompatMode: WebCompatMode?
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
            if message.name == "claudeDiag", let msg = message.body as? String {
                MainActor.assumeIsolated {
                    if !controller.capturedJSErrors.contains(msg) {
                        controller.capturedJSErrors.append(msg)
                    }
                }
                return
            }

            if message.name == "claudeEvent", let ev = message.body as? String {
                MainActor.assumeIsolated {
                    if message.webView === controller.mainWebView {
                        controller.recentScriptEvents.append(ev)
                        if controller.recentScriptEvents.count > 12 {
                            controller.recentScriptEvents.removeFirst(controller.recentScriptEvents.count - 12)
                        }
                    }
                }
                return
            }

            if message.name == "claudeLoader",
               let body = message.body as? [String: Any],
               let type = body["type"] as? String {
                let urlStr = body["url"] as? String ?? ""
                let importMap = body["importMap"] as? [String: String] ?? [:]
                let callId = body["callId"] as? Int ?? 0
                MainActor.assumeIsolated {
                    guard let wv = message.webView ?? controller.mainWebView else { return }
                    let ua = wv.customUserAgent ?? controller.currentPreset.userAgentString
                    let epoch = controller.moduleLoader.navigationEpoch(for: wv)
                    if type == "updateImportMap" {
                        controller.moduleLoader.updateImportMap(importMap, for: wv)
                    } else if type == "bootEntry" && !urlStr.isEmpty {
                        controller.moduleLoader.handleBootEntry(
                            entryURL: urlStr,
                            importMap: importMap,
                            userAgent: ua,
                            webView: wv,
                            controller: controller,
                            epoch: epoch
                        )
                    } else if type == "inlineModule", let code = body["code"] as? String {
                        let inlineId = body["inlineId"] as? String ?? "0"
                        controller.moduleLoader.handleInlineModule(
                            code: code,
                            baseURL: urlStr.isEmpty ? (wv.url?.absoluteString ?? "https://claude.ai/") : urlStr,
                            inlineId: inlineId,
                            importMap: importMap,
                            userAgent: ua,
                            webView: wv,
                            controller: controller,
                            epoch: epoch
                        )
                    } else if type == "dynamicImport" && !urlStr.isEmpty {
                        controller.moduleLoader.handleDynamicImport(
                            targetURL: urlStr,
                            callId: callId,
                            importMap: importMap,
                            userAgent: ua,
                            webView: wv,
                            controller: controller,
                            epoch: epoch
                        )
                    }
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
            MainActor.assumeIsolated {
                controller.moduleLoader.resetForNewNavigation(webView: webView)
                if webView === controller.mainWebView {
                    controller.currentURL = webView.url
                    controller.transpiledModulesCount = 0
                    controller.inFlightModules = []
                    controller.recentModules = []
                    controller.recentFrames = []
                    controller.recentScriptEvents = []
                    controller.loaderDiagnostics = [:]
                    controller.isLoading = true
                    controller.loadError = nil
                    controller.outOfDateNoticeDetected = false
                }
            }
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            MainActor.assumeIsolated {
                if webView === controller.mainWebView {
                    controller.currentURL = webView.url
                }
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            MainActor.assumeIsolated {
                if webView === controller.mainWebView {
                    controller.currentURL = webView.url
                    controller.isLoading = false
                    controller.captureDOMSnapshot()
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                Task { @MainActor in
                    self?.controller.captureDOMSnapshot()
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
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

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            MainActor.assumeIsolated {
                controller.moduleLoader.resetForNewNavigation(webView: webView)
                let last = controller.currentURL?.absoluteString ?? "nil"
                let inflight = controller.inFlightModules.joined(separator: ",")
                let recent = controller.recentModules.suffix(6).joined(separator: ",")
                let frames = controller.recentFrames.suffix(4).joined(separator: ",")
                let events = controller.recentScriptEvents.suffix(5).joined(separator: ",")
                let msg = "WebContent terminated @ \(last) (mods=\(controller.transpiledModulesCount), inFlight=[\(inflight)], recent=[\(recent)], frames=[\(frames)], events=[\(events)])"
                if !controller.capturedJSErrors.contains(msg) {
                    controller.capturedJSErrors.append(msg)
                }
                if webView === controller.mainWebView {
                    controller.isLoading = false
                    let now = Date()
                    if controller.processCrashCount < 1,
                       controller.lastProcessCrashAt.map({ now.timeIntervalSince($0) > 4 }) ?? true {
                        controller.processCrashCount += 1
                        controller.lastProcessCrashAt = now
                        let target = controller.currentURL ?? controller.initialURL
                        var req = URLRequest(url: target, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45)
                        req.setValue(controller.currentPreset.userAgentString, forHTTPHeaderField: "User-Agent")
                        webView.load(req)
                    } else {
                        controller.loadError = "WebKit WebContent process crashed repeatedly on this page."
                    }
                }
            }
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
            if !isMainFrame, webView === controller.mainWebView {
                let frameTag = (url.host ?? scheme) + url.path
                MainActor.assumeIsolated {
                    let shortTag = String(frameTag.prefix(90))
                    controller.recentFrames.append(shortTag)
                    if controller.recentFrames.count > 8 {
                        controller.recentFrames.removeFirst(controller.recentFrames.count - 8)
                    }
                }
            }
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
                for key in ["Server", "Cf-Mitigated", "Content-Type", "CF-RAY", "Location", "Content-Security-Policy", "Content-Security-Policy-Report-Only"] {
                    if let val = http.value(forHTTPHeaderField: key) {
                        interesting[key] = String(val.prefix(240))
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
    let compatMode: WebCompatMode
    @Binding var selectedCompatModeRaw: String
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
                userAgentPreset: userAgentPreset,
                compatMode: compatMode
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
                            Text("Back to Native App")
                                .font(ClaudeFonts.sans(15, weight: .medium))
                                .foregroundColor(ClaudeColors.textPrimary)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 10)
                                .background(ClaudeColors.surface)
                                .overlay(Capsule().stroke(ClaudeColors.border, lineWidth: 1))
                                .clipShape(Capsule())
                        }
                    }

                    HStack(spacing: 10) {
                        if compatMode != .noThirdParty {
                            Button {
                                selectedCompatModeRaw = WebCompatMode.noThirdParty.rawValue
                            } label: {
                                Text("Try No Captcha Mode")
                                    .font(ClaudeFonts.sans(13, weight: .medium))
                                    .foregroundColor(ClaudeColors.textPrimary)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .background(ClaudeColors.surface)
                                    .overlay(Capsule().stroke(ClaudeColors.border, lineWidth: 1))
                                    .clipShape(Capsule())
                            }
                        } else if userAgentPreset.isDesktop {
                            Button {
                                selectedUAPresetRaw = WebUserAgentPreset.safari26.rawValue
                            } label: {
                                Text("Try Mobile Safari")
                                    .font(ClaudeFonts.sans(13, weight: .medium))
                                    .foregroundColor(ClaudeColors.textPrimary)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .background(ClaudeColors.surface)
                                    .overlay(Capsule().stroke(ClaudeColors.border, lineWidth: 1))
                                    .clipShape(Capsule())
                            }
                        }

                        Button {
                            controller.captureDOMSnapshot()
                            controller.showingDiagnostics = true
                        } label: {
                            Text("Page Diagnostics")
                                .font(ClaudeFonts.sans(13, weight: .medium))
                                .foregroundColor(ClaudeColors.textSecondary)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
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

            Menu("Compatibility Mode") {
                ForEach(WebCompatMode.allCases) { mode in
                    Button {
                        selectedCompatModeRaw = mode.rawValue
                    } label: {
                        HStack {
                            Text(mode.label)
                            if compatMode == mode {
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
