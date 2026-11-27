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

    weak var mainWebView: WKWebView?
    private var progressObs: NSKeyValueObservation?
    private var canGoBackObs: NSKeyValueObservation?
    private var canGoForwardObs: NSKeyValueObservation?
    private var urlObs: NSKeyValueObservation?

    static let homeURL = URL(string: "https://claude.ai")!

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

    func reload() {
        loadError = nil
        if mainWebView?.url == nil {
            mainWebView?.load(URLRequest(url: Self.homeURL))
        } else {
            mainWebView?.reload()
        }
    }

    func loadHome() {
        loadError = nil
        mainWebView?.load(URLRequest(url: Self.homeURL))
    }

    func goBack() {
        mainWebView?.goBack()
    }

    func goForward() {
        mainWebView?.goForward()
    }

    func applyUserAgent(_ preset: WebUserAgentPreset) {
        mainWebView?.customUserAgent = preset.userAgentString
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
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        let prefs = WKWebpagePreferences()
        prefs.allowsContentJavaScript = true
        config.defaultWebpagePreferences = prefs

        // Prevent white/dark flash on initial load and respect iOS safe-area scrolling
        let polishJS = """
        (function() {
            var style = document.createElement('style');
            style.textContent = 'html, body { -webkit-tap-highlight-color: transparent; }';
            document.documentElement.appendChild(style);
        })();
        """
        let script = WKUserScript(source: polishJS, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        config.userContentController.addUserScript(script)

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = ClaudeColors.uiBackground
        webView.scrollView.backgroundColor = ClaudeColors.uiBackground
        webView.allowsBackForwardNavigationGestures = true
        webView.customUserAgent = userAgentPreset.userAgentString
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator

        controller.configureObservers(for: webView)
        webView.load(URLRequest(url: ClaudeWebController.homeURL))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        if webView.customUserAgent != userAgentPreset.userAgentString {
            webView.customUserAgent = userAgentPreset.userAgentString
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
        let controller: ClaudeWebController
        private var pendingDownloadURL: URL?

        private let inAppHostSuffixes = [
            "claude.ai",
            "anthropic.com",
            "google.com",
            "googleapis.com",
            "gstatic.com",
            "googleusercontent.com",
            "apple.com",
            "icloud.com",
            "cloudflare.com",
            "auth0.com",
            "okta.com",
            "microsoftonline.com",
            "live.com",
            "stripe.com",
            "hcaptcha.com",
            "recaptcha.net"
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
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Task { @MainActor in
                controller.isLoading = false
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

            // External links with target=_blank open in Safari; auth popups open in-app sharing cookies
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
                Label("Reload Page", systemImage: "arrow.clockwise")
            }

            Button {
                controller.loadHome()
            } label: {
                Label("Claude.ai Home", systemImage: "house")
            }

            Divider()

            Button {
                onOpenSettings()
            } label: {
                Label("Settings", systemImage: "gearshape")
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
