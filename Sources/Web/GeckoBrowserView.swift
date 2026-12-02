import SQLite3
import SwiftUI
import UIKit
import GeckoView

struct GeckoBrowserPopup: Identifiable {
    let id = UUID()
    let session: GeckoSession
}

private final class PendingGeckoPrompt {
    private var continuation: CheckedContinuation<PromptResponse?, Never>?
    weak var alertController: UIAlertController?

    init(_ continuation: CheckedContinuation<PromptResponse?, Never>) {
        self.continuation = continuation
    }

    deinit {
        continuation?.resume(returning: nil)
    }

    func resolve(_ response: PromptResponse?) {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(returning: response)
    }

    @MainActor
    func cancelAndDismiss() {
        if let alert = alertController, alert.presentingViewController != nil {
            alert.dismiss(animated: false)
        }
        resolve(nil)
    }
}

@MainActor
private final class GeckoAddonBridgeDelegate: AddonEmbedderDelegate {
    let cookieExtensionID: String

    init(cookieExtensionID: String) {
        self.cookieExtensionID = cookieExtensionID
    }

    func addonController(
        _ controller: AddonRuntime,
        promptFor prompt: AddonPermissionPrompt
    ) async -> AddonPermissionPromptResponse {
        guard prompt.addon.id == cookieExtensionID else {
            return .deny
        }
        return AddonPermissionPromptResponse(
            allow: true,
            privateBrowsingAllowed: true,
            technicalAndInteractionDataGranted: true
        )
    }
}

@MainActor
private final class WeakGeckoSessionDelegateProxy:
    NavigationDelegate,
    ProgressDelegate,
    ContentDelegate,
    PromptDelegate
{
    weak var owner: GeckoBrowserController?

    init(owner: GeckoBrowserController) {
        self.owner = owner
    }

    private func onMain(_ work: @escaping @MainActor (GeckoBrowserController) -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                guard let owner else { return }
                work(owner)
            }
        } else {
            Task { @MainActor [weak self] in
                guard let owner = self?.owner else { return }
                work(owner)
            }
        }
    }

    // MARK: - NavigationDelegate

    func onLocationChange(session: GeckoSession, url: String?, permissions: [ContentPermission]) {
        onMain { controller in
            controller.handleLocationChange(session: session, url: url)
        }
    }

    func onCanGoBack(session: GeckoSession, canGoBack: Bool) {
        onMain { controller in
            controller.handleCanGoBack(session: session, canGoBack: canGoBack)
        }
    }

    func onCanGoForward(session: GeckoSession, canGoForward: Bool) {
        onMain { controller in
            controller.handleCanGoForward(session: session, canGoForward: canGoForward)
        }
    }

    func onLoadRequest(session: GeckoSession, request: LoadRequest) async -> AllowOrDeny {
        await MainActor.run {
            guard let owner else { return .allow }
            return owner.handleLoadRequest(session: session, request: request)
        }
    }

    func onLoadError(session: GeckoSession, error: WebRequestError) -> String? {
        onMain { controller in
            controller.handleLoadError(session: session, error: error)
        }
        return nil
    }

    func onNewSession(
        session: GeckoSession,
        uri: String,
        windowId: String,
        target: LoadRequestTarget
    ) async -> GeckoSession? {
        await MainActor.run {
            guard let owner else { return nil }
            return owner.handleNewSession(
                parentSession: session,
                uri: uri,
                windowId: windowId,
                target: target
            )
        }
    }

    // MARK: - ProgressDelegate

    func onPageStart(session: GeckoSession, url: String) {
        onMain { controller in
            controller.handlePageStart(session: session, url: url)
        }
    }

    func onPageStop(session: GeckoSession, success: Bool) {
        onMain { controller in
            controller.handlePageStop(session: session, success: success)
        }
    }

    func onProgressChange(session: GeckoSession, progress: Int) {
        onMain { controller in
            controller.handleProgressChange(session: session, progress: progress)
        }
    }

    func onReloadCancelled(session: GeckoSession) {
        onMain { controller in
            controller.handleReloadCancelled(session: session)
        }
    }

    // MARK: - ContentDelegate

    func onTitleChange(session: GeckoSession, title: String) {
        onMain { controller in
            controller.handleTitleChange(session: session, title: title)
        }
    }

    func onCloseRequest(session: GeckoSession) {
        onMain { controller in
            controller.handleCloseRequest(session: session)
        }
    }

    func onCrash(session: GeckoSession) {
        onMain { controller in
            controller.handleSessionCrash(session: session)
        }
    }

    func onKill(session: GeckoSession) {
        onMain { controller in
            controller.handleSessionCrash(session: session)
        }
    }

    // MARK: - PromptDelegate

    @MainActor
    func onPrompt(session: GeckoSession, request: PromptRequest) async -> PromptResponse? {
        guard let owner else { return nil }
        return await owner.handlePrompt(session: session, request: request)
    }

    @MainActor
    func onPromptUpdate(session: GeckoSession, request: PromptRequest) {
        owner?.handlePromptUpdate(session: session, request: request)
    }

    @MainActor
    func onPromptDismiss(session: GeckoSession, promptId: String) {
        owner?.handlePromptDismiss(session: session, promptId: promptId)
    }
}

@MainActor
final class GeckoBrowserController: NSObject, ObservableObject, AddonMessageDelegate {
    @Published var isLoading = true
    @Published var estimatedProgress: Double = 0
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var currentURL: URL?
    @Published var pageTitle: String = ""
    @Published var loadError: String?
    @Published var popupController: GeckoBrowserPopup?
    @Published var isDesktopMode: Bool = false
    @Published var effectiveUserAgent: String
    @Published private(set) var hasCapturedSessionCookie: Bool = false

    let initialURL: URL

    private static let cookieExtensionID = "claude-cookie-bridge@dev.moe.claude16"
    private static let nativeAppName = "claudeCookieBridge"
    private static let inAppSchemes: Set<String> = [
        "http", "https", "about", "blob", "data", "javascript", "moz-extension"
    ]
    private struct BrowserIdentity {
        let userAgent: String
        let platform: String
        let appVersion: String
        let oscpu: String
        let userAgentMode: Int
        let viewportMode: Int
    }

    private static var isAddonInstalled = false
    private static var hasAttemptedAddonInstall = false
    private static var addonInstallTask: Task<Void, Never>?
    private static let addonEmbedderDelegate = GeckoAddonBridgeDelegate(cookieExtensionID: cookieExtensionID)

    private let sessionBox: SessionHolder
    private var hasStartedSession = false
    private var hasTriggeredInitialLoad = false
    private var capturedCookies: [HTTPCookie] = []
    private var capturedUserAgent: String?
    private var pendingPrompts: [String: PendingGeckoPrompt] = [:]
    private lazy var delegateProxy = WeakGeckoSessionDelegateProxy(owner: self)

    private final class SessionHolder: @unchecked Sendable {
        let session: GeckoSession
        init(session: GeckoSession) {
            self.session = session
        }
    }

    var session: GeckoSession {
        sessionBox.session
    }

    static var geckoMajorVersion: String {
        let raw = GeckoRuntime.version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return "161" }
        return raw.split(whereSeparator: { !$0.isNumber }).first.map(String.init) ?? raw
    }

    private static func browserIdentity(desktop: Bool) -> BrowserIdentity {
        let ver = geckoMajorVersion
        if desktop {
            return BrowserIdentity(
                userAgent: "Mozilla/5.0 (Macintosh; Intel Mac OS X 10.15; rv:\(ver).0) Gecko/20100101 Firefox/\(ver).0",
                platform: "MacIntel",
                appVersion: "5.0 (Macintosh)",
                oscpu: "Intel Mac OS X 10.15",
                userAgentMode: 1,
                viewportMode: 1
            )
        }
        return BrowserIdentity(
            userAgent: "Mozilla/5.0 (Android 15; Mobile; rv:\(ver).0) Gecko/\(ver).0 Firefox/\(ver).0",
            platform: "Linux armv81",
            appVersion: "5.0 (Android 15)",
            oscpu: "Linux armv81",
            userAgentMode: 0,
            viewportMode: 0
        )
    }

    private static func sessionSettings(
        desktop: Bool,
        pageZoom: PageZoomSetting = .default,
        language: LanguageSetting = .default
    ) -> GeckoSessionSettings {
        let identity = browserIdentity(desktop: desktop)
        let websiteMode = WebsiteModeSetting(
            userAgentOverride: identity.userAgent,
            platformOverride: identity.platform,
            appVersionOverride: identity.appVersion,
            oscpuOverride: identity.oscpu,
            buildIDOverride: nil,
            userAgentMode: identity.userAgentMode,
            viewportMode: identity.viewportMode
        )
        return GeckoSessionSettings(
            websiteMode: websiteMode,
            pageZoom: pageZoom,
            language: language
        )
    }

    private static func applyRuntimeBrowserIdentity(desktop: Bool) {
        let identity = browserIdentity(desktop: desktop)
        GeckoRuntime.setDefaultPrefs([
            "general.useragent.override": identity.userAgent,
            "general.platform.override": identity.platform,
            "general.appversion.override": identity.appVersion,
            "general.oscpu.override": identity.oscpu
        ])
    }

    init(initialURL: URL = URL(string: "https://claude.ai")!) {
        self.initialURL = initialURL
        self.effectiveUserAgent = Self.defaultUserAgent(desktop: false)
        self.sessionBox = SessionHolder(session: GeckoSession(settings: Self.sessionSettings(desktop: false)))
        super.init()
        self.currentURL = initialURL
    }

    deinit {
        let holder = sessionBox
        DispatchQueue.main.async {
            holder.session.close()
        }
    }

    // MARK: - Session Lifecycle & Addon Bridge

    func ensureSessionStarted() {
        guard !hasStartedSession else { return }
        hasStartedSession = true

        attachDelegates(to: session)
        if !session.isOpen() {
            session.open()
        }
        session.setActive(true)
        session.setAddonTabActive(true)

        guard !hasTriggeredInitialLoad else { return }
        hasTriggeredInitialLoad = true
        let targetURL = initialURL.absoluteString
        isLoading = true
        loadError = nil

        session.load(targetURL)
        Task { @MainActor [weak self] in
            _ = self
            await Self.ensureCookieBridgeAddonInstalled()
        }
    }

    private func attachDelegates(to targetSession: GeckoSession) {
        targetSession.navigationDelegate = delegateProxy
        targetSession.progressDelegate = delegateProxy
        targetSession.contentDelegate = delegateProxy
        targetSession.promptDelegate = delegateProxy
        targetSession.setAddonMessageDelegate(
            self,
            extensionID: Self.cookieExtensionID,
            nativeApp: Self.nativeAppName
        )
    }

    private static func resolveCookieExtensionXPIURL() -> URL? {
        if let xpiURL = Bundle.main.url(forResource: "ClaudeCookieExtension", withExtension: "xpi"),
           FileManager.default.fileExists(atPath: xpiURL.path) {
            return xpiURL
        }
        if let resourceXPI = Bundle.main.resourceURL?.appendingPathComponent("ClaudeCookieExtension.xpi"),
           FileManager.default.fileExists(atPath: resourceXPI.path) {
            return resourceXPI
        }
        let bundleRootXPI = Bundle.main.bundleURL.appendingPathComponent("ClaudeCookieExtension.xpi")
        if FileManager.default.fileExists(atPath: bundleRootXPI.path) {
            return bundleRootXPI
        }
        return nil
    }

    private static func ensureCookieBridgeAddonInstalled() async {
        if isAddonInstalled || hasAttemptedAddonInstall { return }
        if let existingTask = addonInstallTask {
            await existingTask.value
            return
        }

        let task = Task<Void, Never> { @MainActor in
            defer { addonInstallTask = nil }
            hasAttemptedAddonInstall = true

            if AddonRuntime.shared.delegate == nil {
                AddonRuntime.shared.delegate = addonEmbedderDelegate
            }

            if let existing = try? await AddonRuntime.shared.addon(byID: cookieExtensionID) {
                _ = try? await AddonRuntime.shared.enable(existing, source: .app)
                _ = try? await AddonRuntime.shared.setAllowedInPrivateBrowsing(existing, allowed: true)
                isAddonInstalled = true
                return
            }

            guard let xpiURL = resolveCookieExtensionXPIURL() else {
                return
            }

            do {
                let addon = try await AddonRuntime.shared.install(
                    url: xpiURL.absoluteString,
                    installMethod: .manager
                )
                _ = try? await AddonRuntime.shared.enable(addon, source: .app)
                _ = try? await AddonRuntime.shared.setAllowedInPrivateBrowsing(addon, allowed: true)
                isAddonInstalled = true
            } catch {
                NSLog("[ClaudeGecko] Cookie bridge extension install failed: %@", error.localizedDescription)
                if (try? await AddonRuntime.shared.addon(byID: cookieExtensionID)) != nil {
                    isAddonInstalled = true
                }
            }
        }

        addonInstallTask = task
        await task.value
    }

    // MARK: - Controls

    func reload() {
        ensureSessionStarted()
        loadError = nil
        isLoading = true
        if currentURL == nil {
            session.load(initialURL.absoluteString)
        } else {
            session.reload()
        }
    }

    func stop() {
        guard hasStartedSession && session.isOpen() else { return }
        session.stop()
        isLoading = false
    }

    func goBack() {
        guard hasStartedSession && session.isOpen(), canGoBack else { return }
        loadError = nil
        session.goBack()
    }

    func goForward() {
        guard hasStartedSession && session.isOpen(), canGoForward else { return }
        loadError = nil
        session.goForward()
    }

    func loadHome() {
        ensureSessionStarted()
        loadError = nil
        isLoading = true
        session.load(initialURL.absoluteString)
    }

    func toggleDesktopMode() {
        isDesktopMode.toggle()
        Self.applyRuntimeBrowserIdentity(desktop: isDesktopMode)
        let updated = Self.sessionSettings(
            desktop: isDesktopMode,
            pageZoom: session.settings.pageZoom,
            language: session.settings.language
        )
        session.updateSettings(updated)
        if let popup = popupController {
            let popupUpdated = Self.sessionSettings(
                desktop: isDesktopMode,
                pageZoom: popup.session.settings.pageZoom,
                language: popup.session.settings.language
            )
            popup.session.updateSettings(popupUpdated)
        }
        capturedUserAgent = nil
        effectiveUserAgent = Self.defaultUserAgent(desktop: isDesktopMode)

        if hasStartedSession && session.isOpen() {
            loadError = nil
            isLoading = true
            session.reload(flags: GeckoSessionLoadFlags.bypassCache)
        }
    }

    func clearWebsiteData() async {
        capturedCookies = []
        capturedUserAgent = nil
        hasCapturedSessionCookie = false
        loadError = nil

        let flags = GeckoStorageClearFlags.cookies
            | GeckoStorageClearFlags.allCaches
            | GeckoStorageClearFlags.domStorages
            | GeckoStorageClearFlags.authSessions
            | GeckoStorageClearFlags.history

        try? await GeckoStorageController.clearData(flags: flags)

        if hasStartedSession && session.isOpen() {
            isLoading = true
            session.purgeHistory()
            session.load(initialURL.absoluteString, flags: GeckoSessionLoadFlags.bypassCache)
        }
    }

    func closePopup() {
        guard let popup = popupController else { return }
        popupController = nil
        popup.session.close()
    }

    // MARK: - Cookie Extraction (WebExtension Bridge + SQLite WAL-Safe Fallback)

    func extractClaudeCookies() async -> (cookies: [HTTPCookie], userAgent: String?) {
        if Self.hasNonEmptySessionKey(in: capturedCookies) {
            return (capturedCookies, capturedUserAgent ?? effectiveUserAgent)
        }

        let extensionCookies = capturedCookies
        let resolvedUA = capturedUserAgent ?? effectiveUserAgent

        let sqliteCookies = await Task.detached(priority: .userInitiated) {
            Self.readClaudeCookiesFromSQLite()
        }.value

        let merged = Self.mergeCookies(sqliteCookies: sqliteCookies, extensionCookies: extensionCookies)
        return (merged, resolvedUA)
    }

    // MARK: - AddonMessageDelegate

    func addonMessage(
        _ message: Any,
        nativeApp: String,
        sender: AddonMessageSender
    ) async throws -> Any? {
        guard nativeApp == Self.nativeAppName,
              sender.extensionID == Self.cookieExtensionID,
              let payload = message as? [String: Any] else {
            return nil
        }

        if let ua = payload["userAgent"] as? String {
            let trimmed = ua.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                capturedUserAgent = trimmed
                effectiveUserAgent = trimmed
            }
        }

        if let rawCookies = payload["cookies"] as? [[String: Any]] {
            let parsed = rawCookies.compactMap(Self.cookieFromExtensionDictionary)
            if !parsed.isEmpty {
                if Self.hasNonEmptySessionKey(in: parsed) || !Self.hasNonEmptySessionKey(in: capturedCookies) {
                    capturedCookies = parsed
                } else {
                    capturedCookies = Self.mergeCookies(sqliteCookies: capturedCookies, extensionCookies: parsed)
                }
                hasCapturedSessionCookie = Self.hasNonEmptySessionKey(in: capturedCookies)
            }
        }

        return ["ok": true]
    }

    // MARK: - Delegate Routing

    fileprivate func handleLocationChange(session: GeckoSession, url: String?) {
        guard session === self.session else { return }
        if let url, !url.isEmpty, let parsed = URL(string: url) {
            currentURL = parsed
        }
    }

    fileprivate func handleCanGoBack(session: GeckoSession, canGoBack: Bool) {
        guard session === self.session else { return }
        self.canGoBack = canGoBack
    }

    fileprivate func handleCanGoForward(session: GeckoSession, canGoForward: Bool) {
        guard session === self.session else { return }
        self.canGoForward = canGoForward
    }

    fileprivate func handleLoadRequest(session: GeckoSession, request: LoadRequest) -> AllowOrDeny {
        guard let url = URL(string: request.uri),
              let scheme = url.scheme?.lowercased() else {
            return .allow
        }
        if !Self.inAppSchemes.contains(scheme) {
            if UIApplication.shared.canOpenURL(url) {
                UIApplication.shared.open(url)
            }
            return .deny
        }
        return .allow
    }

    fileprivate func handleLoadError(session: GeckoSession, error: WebRequestError) {
        guard session === self.session else { return }
        isLoading = false
        loadError = Self.describeLoadError(error)
    }

    fileprivate func handleNewSession(
        parentSession: GeckoSession,
        uri: String,
        windowId: String,
        target: LoadRequestTarget
    ) -> GeckoSession? {
        if let url = URL(string: uri),
           let scheme = url.scheme?.lowercased(),
           !Self.inAppSchemes.contains(scheme) {
            if UIApplication.shared.canOpenURL(url) {
                UIApplication.shared.open(url)
            }
            return nil
        }

        if let existingPopup = popupController {
            popupController = nil
            existingPopup.session.close()
        }

        let child = GeckoSession(settings: Self.sessionSettings(
            desktop: isDesktopMode,
            pageZoom: parentSession.settings.pageZoom,
            language: parentSession.settings.language
        ))
        attachDelegates(to: child)
        child.open(windowId: windowId)
        child.setActive(true)
        child.setAddonTabActive(true)
        popupController = GeckoBrowserPopup(session: child)
        return child
    }

    fileprivate func handlePageStart(session: GeckoSession, url: String) {
        guard session === self.session else { return }
        isLoading = true
        loadError = nil
        estimatedProgress = max(estimatedProgress, 0.05)
        if let parsed = URL(string: url) {
            currentURL = parsed
        }
    }

    fileprivate func handlePageStop(session: GeckoSession, success: Bool) {
        guard session === self.session else { return }
        isLoading = false
        if success {
            estimatedProgress = 1.0
        }
    }

    fileprivate func handleProgressChange(session: GeckoSession, progress: Int) {
        guard session === self.session else { return }
        estimatedProgress = min(max(Double(progress) / 100.0, 0.0), 1.0)
    }

    fileprivate func handleReloadCancelled(session: GeckoSession) {
        guard session === self.session else { return }
        isLoading = false
    }

    fileprivate func handleTitleChange(session: GeckoSession, title: String) {
        guard session === self.session else { return }
        pageTitle = title
    }

    fileprivate func handleCloseRequest(session: GeckoSession) {
        if let popup = popupController, popup.session === session {
            popupController = nil
            popup.session.close()
        }
    }

    fileprivate func handleSessionCrash(session: GeckoSession) {
        if let popup = popupController, popup.session === session {
            popupController = nil
            popup.session.close()
            return
        }
        guard session === self.session else { return }
        isLoading = false
        loadError = "The browser content process stopped unexpectedly. Tap Retry to reload."
    }

    // MARK: - Prompt Handling

    fileprivate func handlePrompt(session: GeckoSession, request: PromptRequest) async -> PromptResponse? {
        return await withCheckedContinuation { continuation in
            let promptID = request.id
            let pending = PendingGeckoPrompt(continuation)
            if let old = pendingPrompts.removeValue(forKey: promptID) {
                old.cancelAndDismiss()
            }
            pendingPrompts[promptID] = pending

            let finish: (PromptResponse?) -> Void = { [weak self] response in
                self?.pendingPrompts.removeValue(forKey: promptID)
                pending.resolve(response)
            }

            switch request {
            case .alert(let req):
                presentAlertController(
                    pending: pending,
                    title: req.title.isEmpty ? "Claude" : req.title,
                    message: req.message,
                    style: .alert,
                    fallbackResponse: .button(0),
                    finish: finish
                ) { alert in
                    alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
                        finish(.button(0))
                    })
                }

            case .button(let req):
                presentAlertController(
                    pending: pending,
                    title: req.title.isEmpty ? "Claude" : req.title,
                    message: req.message,
                    style: .alert,
                    fallbackResponse: .button(2),
                    finish: finish
                ) { alert in
                    let titles = !req.customButtonTitles.isEmpty ? req.customButtonTitles : req.buttonTitles
                    if titles.count == 2 {
                        let positiveTitle = Self.friendlyPromptButtonTitle(titles[0], fallback: "OK")
                        let negativeTitle = Self.friendlyPromptButtonTitle(titles[1], fallback: "Cancel")
                        alert.addAction(UIAlertAction(title: negativeTitle, style: .cancel) { _ in
                            finish(.button(2))
                        })
                        alert.addAction(UIAlertAction(title: positiveTitle, style: .default) { _ in
                            finish(.button(0))
                        })
                    } else if titles.count >= 3 {
                        let positiveTitle = Self.friendlyPromptButtonTitle(titles[0], fallback: "OK")
                        let neutralTitle = Self.friendlyPromptButtonTitle(titles[1], fallback: "More")
                        let negativeTitle = Self.friendlyPromptButtonTitle(titles[2], fallback: "Cancel")
                        alert.addAction(UIAlertAction(title: negativeTitle, style: .cancel) { _ in
                            finish(.button(2))
                        })
                        alert.addAction(UIAlertAction(title: neutralTitle, style: .default) { _ in
                            finish(.button(1))
                        })
                        alert.addAction(UIAlertAction(title: positiveTitle, style: .default) { _ in
                            finish(.button(0))
                        })
                    } else if titles.count == 1 {
                        let singleTitle = Self.friendlyPromptButtonTitle(titles[0], fallback: "OK")
                        alert.addAction(UIAlertAction(title: singleTitle, style: .default) { _ in
                            finish(.button(0))
                        })
                    } else {
                        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in
                            finish(.button(2))
                        })
                        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
                            finish(.button(0))
                        })
                    }
                }

            case .text(let req):
                presentAlertController(
                    pending: pending,
                    title: req.title.isEmpty ? "Claude" : req.title,
                    message: req.message,
                    style: .alert,
                    fallbackResponse: nil,
                    finish: finish
                ) { alert in
                    alert.addTextField { tf in
                        tf.text = req.value
                    }
                    alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in
                        finish(nil)
                    })
                    alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
                        finish(.text(alert.textFields?.first?.text ?? ""))
                    })
                }

            case .auth(let req):
                presentAlertController(
                    pending: pending,
                    title: req.title.isEmpty ? "Authentication Required" : req.title,
                    message: req.message.isEmpty ? req.uri : req.message,
                    style: .alert,
                    fallbackResponse: nil,
                    finish: finish
                ) { alert in
                    alert.addTextField { tf in
                        tf.placeholder = "Username"
                        tf.text = req.username
                        tf.autocapitalizationType = .none
                        tf.autocorrectionType = .no
                    }
                    alert.addTextField { tf in
                        tf.placeholder = "Password"
                        tf.text = req.password
                        tf.isSecureTextEntry = true
                    }
                    alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in
                        finish(nil)
                    })
                    alert.addAction(UIAlertAction(title: "Sign In", style: .default) { _ in
                        let fields = alert.textFields ?? []
                        let user = fields.first?.text ?? ""
                        let pass = fields.count > 1 ? (fields[1].text ?? "") : ""
                        finish(.auth(username: user, password: pass))
                    })
                }

            case .beforeUnload:
                presentAlertController(
                    pending: pending,
                    title: "Leave Page?",
                    message: "Changes you made may not be saved.",
                    style: .alert,
                    fallbackResponse: .beforeUnload(allowed: false),
                    finish: finish
                ) { alert in
                    alert.addAction(UIAlertAction(title: "Stay", style: .cancel) { _ in
                        finish(.beforeUnload(allowed: false))
                    })
                    alert.addAction(UIAlertAction(title: "Leave", style: .destructive) { _ in
                        finish(.beforeUnload(allowed: true))
                    })
                }

            case .choice(let req):
                let flatChoices = Self.flattenChoices(req.choices)
                if flatChoices.isEmpty {
                    finish(nil)
                    return
                }
                presentAlertController(
                    pending: pending,
                    title: nil,
                    message: nil,
                    style: .actionSheet,
                    fallbackResponse: nil,
                    finish: finish
                ) { alert in
                    for choice in flatChoices {
                        let label = choice.selected ? "✓ \(choice.label)" : choice.label
                        alert.addAction(UIAlertAction(title: label, style: .default) { _ in
                            finish(.choices([choice.id]))
                        })
                    }
                    alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in
                        finish(nil)
                    })
                }

            case .folderUpload:
                finish(.folderUpload(allowed: false))

            case .share:
                finish(.share(.aborted))

            case .color, .dateTime, .file:
                finish(nil)
            }
        }
    }

    fileprivate func handlePromptUpdate(session: GeckoSession, request: PromptRequest) {
        guard let pending = pendingPrompts[request.id], let alert = pending.alertController else {
            return
        }
        switch request {
        case .alert(let req):
            alert.title = req.title.isEmpty ? "Claude" : req.title
            alert.message = req.message
        case .button(let req):
            alert.title = req.title.isEmpty ? "Claude" : req.title
            alert.message = req.message
        case .text(let req):
            alert.title = req.title.isEmpty ? "Claude" : req.title
            alert.message = req.message
        case .auth(let req):
            alert.title = req.title.isEmpty ? "Authentication Required" : req.title
            alert.message = req.message.isEmpty ? req.uri : req.message
        default:
            break
        }
    }

    fileprivate func handlePromptDismiss(session: GeckoSession, promptId: String) {
        if let pending = pendingPrompts.removeValue(forKey: promptId) {
            pending.cancelAndDismiss()
        }
    }

    private func presentAlertController(
        pending: PendingGeckoPrompt,
        title: String?,
        message: String?,
        style: UIAlertController.Style,
        fallbackResponse: PromptResponse?,
        finish: @escaping (PromptResponse?) -> Void,
        configure: (UIAlertController) -> Void
    ) {
        guard let presenter = Self.topViewController(),
              !presenter.isBeingDismissed,
              presenter.view.window != nil else {
            finish(fallbackResponse)
            return
        }

        let alert = UIAlertController(title: title, message: message, preferredStyle: style)
        configure(alert)

        if style == .actionSheet, let popover = alert.popoverPresentationController {
            popover.sourceView = presenter.view
            popover.sourceRect = CGRect(
                x: presenter.view.bounds.midX,
                y: presenter.view.bounds.midY,
                width: 1,
                height: 1
            )
            popover.permittedArrowDirections = []
        }

        pending.alertController = alert
        presenter.present(alert, animated: true)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let windows = activeScene?.windows ?? []
        let keyWindow = windows.first { $0.isKeyWindow } ?? windows.first
        var top = keyWindow?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }

    private static func friendlyPromptButtonTitle(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallback }
        switch trimmed.lowercased() {
        case "ok": return "OK"
        case "cancel": return "Cancel"
        case "yes": return "Yes"
        case "no": return "No"
        default: return trimmed
        }
    }

    private static func flattenChoices(_ choices: [PromptChoice]) -> [PromptChoice] {
        var flat: [PromptChoice] = []
        for choice in choices {
            if let nested = choice.items, !nested.isEmpty {
                flat.append(contentsOf: flattenChoices(nested))
            } else if !choice.separator && !choice.disabled && !choice.id.isEmpty {
                flat.append(choice)
            }
        }
        return flat
    }

    // MARK: - Helpers

    private static func defaultUserAgent(desktop: Bool) -> String {
        browserIdentity(desktop: desktop).userAgent
    }

    private static func describeLoadError(_ error: WebRequestError) -> String {
        switch error.kind {
        case .noInternet, .offline:
            return "No internet connection. Check your network and try again."
        case .netTimeout:
            return "The connection to claude.ai timed out."
        case .unknownHost:
            return "Could not resolve the server hostname."
        case .securitySSL, .securityBadCertificate, .badHSTSCertificate:
            return "Secure connection (TLS) verification failed."
        case .contentCrashed:
            return "The page process crashed while loading."
        default:
            if let uri = error.uri, !uri.isEmpty {
                return "Failed to load \(uri) (\(error.kind.rawValue))."
            }
            return "Failed to load page (\(error.kind.rawValue))."
        }
    }

    private static func hasNonEmptySessionKey(in cookies: [HTTPCookie]) -> Bool {
        cookies.contains { $0.name == "sessionKey" && !$0.value.isEmpty }
    }

    private static func cookieFromExtensionDictionary(_ dict: [String: Any]) -> HTTPCookie? {
        guard let name = dict["name"] as? String, !name.isEmpty,
              let value = dict["value"] as? String else {
            return nil
        }

        let rawDomain = (dict["domain"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let domain = rawDomain.isEmpty ? ".claude.ai" : rawDomain
        let rawPath = (dict["path"] as? String ?? "/").trimmingCharacters(in: .whitespacesAndNewlines)
        let path = rawPath.isEmpty ? "/" : rawPath
        let isSecure = (dict["secure"] as? Bool) ?? ((dict["secure"] as? NSNumber)?.boolValue ?? true)
        let isHttpOnly = (dict["httpOnly"] as? Bool) ?? ((dict["httpOnly"] as? NSNumber)?.boolValue ?? false)
        let expiration = (dict["expirationDate"] as? Double) ?? (dict["expirationDate"] as? NSNumber)?.doubleValue

        return makeHTTPCookie(
            name: name,
            value: value,
            domain: domain,
            path: path,
            isSecure: isSecure,
            isHttpOnly: isHttpOnly,
            expirationSeconds: expiration
        )
    }

    nonisolated private static func makeHTTPCookie(
        name: String,
        value: String,
        domain: String,
        path: String,
        isSecure: Bool,
        isHttpOnly: Bool,
        expirationSeconds: TimeInterval?
    ) -> HTTPCookie? {
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: name,
            .value: value,
            .domain: domain,
            .path: path
        ]
        if isSecure {
            properties[.secure] = "TRUE"
        }
        if isHttpOnly {
            properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE"
        }
        if let expirationSeconds, expirationSeconds > 0 {
            properties[.expires] = Date(timeIntervalSince1970: expirationSeconds)
        }
        return HTTPCookie(properties: properties)
    }

    private static func mergeCookies(
        sqliteCookies: [HTTPCookie],
        extensionCookies: [HTTPCookie]
    ) -> [HTTPCookie] {
        var orderedKeys: [String] = []
        var map: [String: HTTPCookie] = [:]

        func upsert(_ cookie: HTTPCookie, overwrite: Bool) {
            let domainKey = cookie.domain.lowercased()
            let pathKey = cookie.path.isEmpty ? "/" : cookie.path
            let key = "\(domainKey)|\(cookie.name)|\(pathKey)"
            if map[key] == nil {
                orderedKeys.append(key)
                map[key] = cookie
            } else if overwrite && !cookie.value.isEmpty {
                map[key] = cookie
            }
        }

        for cookie in sqliteCookies {
            upsert(cookie, overwrite: false)
        }
        for cookie in extensionCookies {
            upsert(cookie, overwrite: true)
        }

        return orderedKeys.compactMap { map[$0] }
    }

    nonisolated private static func readClaudeCookiesFromSQLite() -> [HTTPCookie] {
        let fm = FileManager.default
        guard let libraryURL = fm.urls(for: .libraryDirectory, in: .userDomainMask).first else {
            return []
        }

        var candidateDBs: [(url: URL, modified: Date)] = []
        if let enumerator = fm.enumerator(
            at: libraryURL,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsPackageDescendants]
        ) {
            for case let fileURL as URL in enumerator {
                guard fileURL.lastPathComponent == "cookies.sqlite" else { continue }
                let values = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
                guard values?.isRegularFile != false else { continue }
                candidateDBs.append((fileURL, values?.contentModificationDate ?? .distantPast))
            }
        }

        candidateDBs.sort { $0.modified > $1.modified }

        var allCookies: [HTTPCookie] = []
        for candidate in candidateDBs {
            let cookies = readCookiesFromDatabaseCopy(at: candidate.url)
            if !cookies.isEmpty {
                allCookies.append(contentsOf: cookies)
                if cookies.contains(where: { $0.name == "sessionKey" && !$0.value.isEmpty }) {
                    break
                }
            }
        }
        return allCookies
    }

    nonisolated private static func readCookiesFromDatabaseCopy(at sourceDBURL: URL) -> [HTTPCookie] {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent(
            "gecko-cookies-\(UUID().uuidString)",
            isDirectory: true
        )

        do {
            try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        } catch {
            return []
        }
        defer {
            try? fm.removeItem(at: tempDir)
        }

        let tempDBURL = tempDir.appendingPathComponent("cookies.sqlite")
        do {
            try fm.copyItem(at: sourceDBURL, to: tempDBURL)
        } catch {
            return []
        }

        for suffix in ["-wal", "-shm"] {
            let companionSource = URL(fileURLWithPath: sourceDBURL.path + suffix)
            if fm.fileExists(atPath: companionSource.path) {
                let companionDest = tempDir.appendingPathComponent("cookies.sqlite" + suffix)
                try? fm.copyItem(at: companionSource, to: companionDest)
            }
        }

        var db: OpaquePointer?
        let openResult = sqlite3_open_v2(tempDBURL.path, &db, SQLITE_OPEN_READONLY, nil)
        defer {
            if let db {
                sqlite3_close_v2(db)
            }
        }
        guard openResult == SQLITE_OK, let db else {
            return []
        }

        let primarySQL = """
        SELECT name, value, host, path, expiry, isSecure, isHttpOnly
        FROM moz_cookies
        WHERE lower(host) LIKE '%claude.ai%'
        ORDER BY (CASE WHEN originAttributes = '' THEN 0 ELSE 1 END) ASC, lastAccessed DESC, id DESC
        """
        let fallbackSQL = """
        SELECT name, value, host, path, expiry, isSecure, isHttpOnly
        FROM moz_cookies
        WHERE lower(host) LIKE '%claude.ai%'
        """

        var stmt: OpaquePointer?
        var prepareResult = sqlite3_prepare_v2(db, primarySQL, -1, &stmt, nil)
        if prepareResult != SQLITE_OK {
            stmt = nil
            prepareResult = sqlite3_prepare_v2(db, fallbackSQL, -1, &stmt, nil)
        }
        guard prepareResult == SQLITE_OK, let stmt else {
            return []
        }
        defer {
            sqlite3_finalize(stmt)
        }

        let now = Date().timeIntervalSince1970
        var cookies: [HTTPCookie] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let name = sqliteColumnString(stmt, index: 0)
            let value = sqliteColumnString(stmt, index: 1)
            let rawHost = sqliteColumnString(stmt, index: 2)
            let rawPath = sqliteColumnString(stmt, index: 3)
            let rawExpiry = sqlite3_column_int64(stmt, 4)
            let isSecure = sqlite3_column_int(stmt, 5) != 0
            let isHttpOnly = sqlite3_column_int(stmt, 6) != 0

            guard !name.isEmpty, !value.isEmpty else { continue }
            let domain = rawHost.isEmpty ? ".claude.ai" : rawHost
            let path = rawPath.isEmpty ? "/" : rawPath

            var expSeconds: TimeInterval?
            if rawExpiry > 0 {
                let normalized = rawExpiry > 10_000_000_000 ? TimeInterval(rawExpiry) / 1000.0 : TimeInterval(rawExpiry)
                if normalized <= now {
                    continue
                }
                expSeconds = normalized
            }

            if let cookie = makeHTTPCookie(
                name: name,
                value: value,
                domain: domain,
                path: path,
                isSecure: isSecure,
                isHttpOnly: isHttpOnly,
                expirationSeconds: expSeconds
            ) {
                cookies.append(cookie)
            }
        }

        return cookies
    }

    nonisolated private static func sqliteColumnString(_ stmt: OpaquePointer, index: Int32) -> String {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let cStr = sqlite3_column_text(stmt, index) else {
            return ""
        }
        return String(cString: cStr)
    }
}

// MARK: - UIViewRepresentable

@MainActor
private enum GeckoSessionViewRegistry {
    static let hosts = NSMapTable<GeckoSession, GeckoView>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: [.weakMemory]
    )
}

@MainActor
private func attachGeckoSession(_ session: GeckoSession, to geckoView: GeckoView) {
    guard geckoView.session !== session else { return }
    if let priorHostView = GeckoSessionViewRegistry.hosts.object(forKey: session),
       priorHostView !== geckoView,
       priorHostView.session === session {
        priorHostView.session = nil
    }
    GeckoSessionViewRegistry.hosts.setObject(geckoView, forKey: session)
    geckoView.session = session
}

struct GeckoBrowserRepresentable: UIViewRepresentable {
    @ObservedObject var controller: GeckoBrowserController

    func makeUIView(context: Context) -> GeckoView {
        controller.ensureSessionStarted()
        let geckoView = GeckoView(frame: .zero)
        geckoView.backgroundColor = ClaudeColors.uiBackground
        attachGeckoSession(controller.session, to: geckoView)
        return geckoView
    }

    func updateUIView(_ uiView: GeckoView, context: Context) {
        controller.ensureSessionStarted()
        attachGeckoSession(controller.session, to: uiView)
    }

    static func dismantleUIView(_ uiView: GeckoView, coordinator: ()) {
        if uiView.session != nil {
            uiView.session = nil
        }
    }
}

private struct GeckoPopupRepresentable: UIViewRepresentable {
    let session: GeckoSession

    func makeUIView(context: Context) -> GeckoView {
        let geckoView = GeckoView(frame: .zero)
        geckoView.backgroundColor = ClaudeColors.uiBackground
        attachGeckoSession(session, to: geckoView)
        return geckoView
    }

    func updateUIView(_ uiView: GeckoView, context: Context) {
        attachGeckoSession(session, to: uiView)
    }

    static func dismantleUIView(_ uiView: GeckoView, coordinator: ()) {
        if uiView.session != nil {
            uiView.session = nil
        }
    }
}

struct GeckoPopupSheetView: View {
    let popup: GeckoBrowserPopup
    let onClose: () -> Void

    var body: some View {
        NavigationStack {
            GeckoPopupRepresentable(session: popup.session)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle("Sign in")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button("Close", action: onClose)
                            .foregroundColor(ClaudeColors.accent)
                    }
                }
        }
        .onDisappear(perform: onClose)
    }
}

// MARK: - GeckoWebModeView

struct GeckoWebModeView: View {
    @ObservedObject var controller: GeckoBrowserController
    let showFloatingPill: Bool
    let onOpenSettings: () -> Void
    let onSwitchToNative: () -> Void

    @State private var isMinimalFullScreen = false
    @State private var isImportingSession = false
    @State private var importBannerMessage: String?
    @State private var importBannerIsError = false
    @State private var showClearDataAlert = false

    @State private var pillOffset: CGSize = .zero
    @GestureState private var dragDelta: CGSize = .zero

    init(
        controller: GeckoBrowserController,
        showFloatingPill: Bool,
        onOpenSettings: @escaping () -> Void,
        onSwitchToNative: @escaping () -> Void
    ) {
        self._controller = ObservedObject(wrappedValue: controller)
        self.showFloatingPill = showFloatingPill
        self.onOpenSettings = onOpenSettings
        self.onSwitchToNative = onSwitchToNative
    }

    private var displayHost: String {
        if let host = controller.currentURL?.host, !host.isEmpty {
            return host
        }
        return controller.initialURL.host ?? "claude.ai"
    }

    private var firefoxBadgeLabel: String {
        "Firefox \(GeckoBrowserController.geckoMajorVersion)"
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            ClaudeColors.background.ignoresSafeArea()

            VStack(spacing: 0) {
                if !isMinimalFullScreen {
                    browserToolbar
                }

                if controller.isLoading && controller.estimatedProgress < 0.99 {
                    ProgressView(value: controller.estimatedProgress)
                        .progressViewStyle(.linear)
                        .tint(ClaudeColors.accent)
                }

                if let banner = importBannerMessage {
                    importStatusBanner(message: banner, isError: importBannerIsError)
                }

                ZStack {
                    GeckoBrowserRepresentable(controller: controller)
                        .ignoresSafeArea(edges: .bottom)

                    if let errorMsg = controller.loadError {
                        errorOverlayView(message: errorMsg)
                    }
                }
            }

            if showFloatingPill {
                floatingCapsuleMenu
                    .padding(.trailing, 14)
                    .padding(.bottom, 74)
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
        .onChange(of: showFloatingPill) { enabled in
            if !enabled && isMinimalFullScreen {
                isMinimalFullScreen = false
            }
        }
        .sheet(item: $controller.popupController) { popup in
            GeckoPopupSheetView(popup: popup) {
                controller.closePopup()
            }
        }
        .alert("Clear Browser Data?", isPresented: $showClearDataAlert) {
            Button("Cancel", role: .cancel) {}
            Button("Clear Data", role: .destructive) {
                Task {
                    await controller.clearWebsiteData()
                }
            }
        } message: {
            Text("This clears GeckoView cookies, storage, and caches for claude.ai.")
        }
    }

    private var browserToolbar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 2) {
                    Button {
                        controller.goBack()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 14, weight: .semibold))
                            .frame(width: 30, height: 30)
                    }
                    .disabled(!controller.canGoBack)
                    .foregroundColor(controller.canGoBack ? ClaudeColors.textPrimary : ClaudeColors.textSecondary.opacity(0.4))

                    Button {
                        controller.goForward()
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 14, weight: .semibold))
                            .frame(width: 30, height: 30)
                    }
                    .disabled(!controller.canGoForward)
                    .foregroundColor(controller.canGoForward ? ClaudeColors.textPrimary : ClaudeColors.textSecondary.opacity(0.4))

                    Button {
                        if controller.isLoading {
                            controller.stop()
                        } else {
                            controller.reload()
                        }
                    } label: {
                        Image(systemName: controller.isLoading ? "xmark" : "arrow.clockwise")
                            .font(.system(size: 13.5, weight: .semibold))
                            .frame(width: 30, height: 30)
                    }
                    .foregroundColor(ClaudeColors.textPrimary)
                }

                HStack(spacing: 6) {
                    if controller.currentURL?.scheme == "https" {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(ClaudeColors.textSecondary)
                    }

                    Text(displayHost)
                        .font(ClaudeFonts.sans(13, weight: .medium))
                        .foregroundColor(ClaudeColors.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer(minLength: 2)

                    Text(firefoxBadgeLabel)
                        .font(ClaudeFonts.mono(10))
                        .foregroundColor(ClaudeColors.accent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(ClaudeColors.accent.opacity(0.14))
                        .clipShape(Capsule())
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(ClaudeColors.card)
                .overlay(Capsule().stroke(ClaudeColors.border, lineWidth: 1))
                .clipShape(Capsule())

                Button {
                    controller.toggleDesktopMode()
                } label: {
                    Image(systemName: controller.isDesktopMode ? "desktopcomputer" : "iphone")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(controller.isDesktopMode ? ClaudeColors.accent : ClaudeColors.textPrimary)
                        .frame(width: 32, height: 32)
                        .background(controller.isDesktopMode ? ClaudeColors.accent.opacity(0.14) : ClaudeColors.card)
                        .overlay(Circle().stroke(controller.isDesktopMode ? ClaudeColors.accent.opacity(0.45) : ClaudeColors.border, lineWidth: 1))
                        .clipShape(Circle())
                }
                .accessibilityLabel(controller.isDesktopMode ? "Switch to Mobile User Agent" : "Switch to Desktop User Agent")

                if showFloatingPill {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            isMinimalFullScreen = true
                        }
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundColor(ClaudeColors.textSecondary)
                            .frame(width: 32, height: 32)
                            .background(ClaudeColors.card)
                            .overlay(Circle().stroke(ClaudeColors.border, lineWidth: 1))
                            .clipShape(Circle())
                    }
                    .accessibilityLabel("Full Screen")
                }

                Button(action: onOpenSettings) {
                    ClaudeIconView(asset: "anthropicon_settings", size: 15)
                        .foregroundColor(ClaudeColors.textPrimary)
                        .frame(width: 32, height: 32)
                        .background(ClaudeColors.card)
                        .overlay(Circle().stroke(ClaudeColors.border, lineWidth: 1))
                        .clipShape(Circle())
                }
                .accessibilityLabel("Settings")
            }

            HStack(spacing: 8) {
                Button {
                    Task { await importSessionIntoAccountStore() }
                } label: {
                    HStack(spacing: 6) {
                        if isImportingSession {
                            ProgressView()
                                .scaleEffect(0.72)
                                .tint(.white)
                        } else {
                            Image(systemName: controller.hasCapturedSessionCookie ? "checkmark.circle.fill" : "key.fill")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        Text("Import Session")
                            .font(ClaudeFonts.sans(12.5, weight: .semibold))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(ClaudeColors.accent)
                    .clipShape(Capsule())
                }
                .disabled(isImportingSession)

                if controller.isDesktopMode {
                    Text("Desktop UA")
                        .font(ClaudeFonts.sans(11.5, weight: .medium))
                        .foregroundColor(ClaudeColors.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(ClaudeColors.card)
                        .overlay(Capsule().stroke(ClaudeColors.border, lineWidth: 1))
                        .clipShape(Capsule())
                }

                Spacer()

                Button(action: onSwitchToNative) {
                    HStack(spacing: 5) {
                        ClaudeStarburstShape()
                            .fill(ClaudeColors.accent)
                            .frame(width: 12, height: 12)
                        Text("Native App")
                            .font(ClaudeFonts.sans(12.5, weight: .semibold))
                            .foregroundColor(ClaudeColors.textPrimary)
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(ClaudeColors.card)
                    .overlay(Capsule().stroke(ClaudeColors.border, lineWidth: 1))
                    .clipShape(Capsule())
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(ClaudeColors.surface)
        .overlay(
            Rectangle()
                .fill(ClaudeColors.border)
                .frame(height: 1),
            alignment: .bottom
        )
    }

    private func importStatusBanner(message: String, isError: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.system(size: 13))
                .foregroundColor(isError ? .red : ClaudeColors.accent)

            Text(message)
                .font(ClaudeFonts.sans(12.5))
                .foregroundColor(ClaudeColors.textPrimary)
                .lineLimit(2)

            Spacer()

            if !isError {
                Button("Open Native") {
                    onSwitchToNative()
                }
                .font(ClaudeFonts.sans(12, weight: .semibold))
                .foregroundColor(ClaudeColors.accent)
            }

            Button {
                importBannerMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(ClaudeColors.textSecondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(isError ? Color.red.opacity(0.08) : ClaudeColors.accent.opacity(0.10))
        .overlay(
            Rectangle()
                .fill(ClaudeColors.border)
                .frame(height: 1),
            alignment: .bottom
        )
    }

    private func errorOverlayView(message: String) -> some View {
        VStack(spacing: 16) {
            ClaudeStarburstShape()
                .fill(ClaudeColors.accent)
                .frame(width: 44, height: 44)

            Text("Couldn't reach claude.ai")
                .font(ClaudeFonts.serif(22, weight: .medium))
                .foregroundColor(ClaudeColors.textPrimary)

            Text(message)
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

                Button(action: onSwitchToNative) {
                    Text("Native App")
                        .font(ClaudeFonts.sans(15, weight: .medium))
                        .foregroundColor(ClaudeColors.textPrimary)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .background(ClaudeColors.surface)
                        .overlay(Capsule().stroke(ClaudeColors.border, lineWidth: 1))
                        .clipShape(Capsule())
                }
            }

            Button {
                showClearDataAlert = true
            } label: {
                Text("Clear Browser Data")
                    .font(ClaudeFonts.sans(13, weight: .medium))
                    .foregroundColor(ClaudeColors.textSecondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(ClaudeColors.surface)
                    .overlay(Capsule().stroke(ClaudeColors.border, lineWidth: 1))
                    .clipShape(Capsule())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ClaudeColors.background)
    }

    private var floatingCapsuleMenu: some View {
        Menu {
            Button(action: onSwitchToNative) {
                Label("Switch to Native App", systemImage: "sparkles")
            }

            Button {
                Task { await importSessionIntoAccountStore() }
            } label: {
                Label("Import Session Cookies", systemImage: "key.fill")
            }

            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isMinimalFullScreen.toggle()
                }
            } label: {
                Label(
                    isMinimalFullScreen ? "Show Browser Toolbar" : "Minimal Full Screen",
                    systemImage: isMinimalFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
                )
            }

            Divider()

            if controller.canGoBack {
                Button {
                    controller.goBack()
                } label: {
                    Label("Back", systemImage: "chevron.left")
                }
            }

            if controller.canGoForward {
                Button {
                    controller.goForward()
                } label: {
                    Label("Forward", systemImage: "chevron.right")
                }
            }

            Button {
                if controller.isLoading {
                    controller.stop()
                } else {
                    controller.reload()
                }
            } label: {
                Label(
                    controller.isLoading ? "Stop Loading" : "Reload Page",
                    systemImage: controller.isLoading ? "xmark" : "arrow.clockwise"
                )
            }

            Button {
                controller.loadHome()
            } label: {
                Label("Claude.ai Home", image: "anthropicon_home")
            }

            Button {
                controller.toggleDesktopMode()
            } label: {
                Label(
                    controller.isDesktopMode ? "Use Mobile User-Agent" : "Use Desktop User-Agent",
                    systemImage: controller.isDesktopMode ? "iphone" : "desktopcomputer"
                )
            }

            Divider()

            Button(role: .destructive) {
                showClearDataAlert = true
            } label: {
                Label("Clear Browser Data", systemImage: "trash")
            }

            Button(action: onOpenSettings) {
                Label("Settings", image: "anthropicon_settings")
            }
        } label: {
            HStack(spacing: 6) {
                ClaudeStarburstShape()
                    .fill(ClaudeColors.accent)
                    .frame(width: 16, height: 16)
                if isMinimalFullScreen {
                    Text("FF \(GeckoBrowserController.geckoMajorVersion)")
                        .font(ClaudeFonts.mono(10.5))
                        .foregroundColor(ClaudeColors.textPrimary)
                }
            }
            .padding(.horizontal, isMinimalFullScreen ? 11 : 10)
            .padding(.vertical, 10)
            .background(ClaudeColors.card.opacity(0.94))
            .overlay(Capsule().stroke(ClaudeColors.border, lineWidth: 1))
            .clipShape(Capsule())
            .shadow(color: Color.black.opacity(0.14), radius: 8, x: 0, y: 3)
        }
    }

    private func importSessionIntoAccountStore() async {
        guard !isImportingSession else { return }
        isImportingSession = true
        importBannerMessage = nil
        importBannerIsError = false
        defer { isImportingSession = false }

        let extracted = await controller.extractClaudeCookies()
        guard extracted.cookies.contains(where: { $0.name == "sessionKey" && !$0.value.isEmpty }) else {
            importBannerIsError = true
            importBannerMessage = "No claude.ai sessionKey found yet. Sign in to claude.ai first."
            return
        }

        let merged = ClaudeAccountService.mergeCookieHeader("", with: extracted.cookies)
        guard !merged.sessionKey.isEmpty, !merged.cookieHeader.isEmpty else {
            importBannerIsError = true
            importBannerMessage = "Could not assemble a valid session cookie header."
            return
        }

        if let orgUUID = merged.lastActiveOrg, !orgUUID.isEmpty {
            ClaudeAccountStore.shared.selectOrganization(orgUUID)
        }

        do {
            try await ClaudeAccountStore.shared.connectWithSessionInput(
                merged.cookieHeader,
                userAgent: extracted.userAgent ?? controller.effectiveUserAgent
            )
            let store = ClaudeAccountStore.shared
            let label = store.accountEmail.isEmpty ? store.activePlanLabel : "\(store.accountEmail) (\(store.activePlanLabel))"
            importBannerIsError = false
            importBannerMessage = "Session imported: \(label)"
        } catch {
            importBannerIsError = true
            importBannerMessage = error.localizedDescription
        }
    }
}
