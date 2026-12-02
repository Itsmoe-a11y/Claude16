import SwiftUI
import UIKit

/// Native sign-in and session connection flow for `claude.ai` accounts (Free / Pro / Max).
struct ClaudeAccountAuthView: View {
    enum AuthMethod: String, CaseIterable, Identifiable {
        case emailCode = "Email Code"
        case cookieImport = "Session Key"
        case browserSheet = "Browser"

        var id: String { rawValue }
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @ObservedObject private var accountStore = ClaudeAccountStore.shared

    @AppStorage("web_ua_preset_v2") private var uaPresetRaw = WebUserAgentPreset.safari26.rawValue

    let onConnected: () async -> Void

    @State private var selectedMethod: AuthMethod = .emailCode
    @State private var emailInput: String = KeychainStore.loadAccountEmail()
    @State private var verificationCodeInput: String = ""
    @State private var codeSent = false
    @State private var sessionInput: String = ""

    @State private var isWorking = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var showChallengeFallback = false
    @State private var showBrowserSheet = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    VStack(spacing: 10) {
                        ClaudeStarburstShape()
                            .fill(ClaudeColors.accent)
                            .frame(width: 42, height: 42)

                        Text("Connect Claude.ai")
                            .font(ClaudeFonts.serif(27, weight: .regular))
                            .foregroundColor(ClaudeColors.textPrimary)

                        Text("Sign in once to chat natively in SwiftUI with synced history, thinking mode, and file uploads.")
                            .font(ClaudeFonts.sans(13.5))
                            .foregroundColor(ClaudeColors.textSecondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.top, 8)

                    Picker("Sign-In Method", selection: $selectedMethod) {
                        ForEach(AuthMethod.allCases) { method in
                            Text(method.rawValue).tag(method)
                        }
                    }
                    .pickerStyle(.segmented)

                    switch selectedMethod {
                    case .emailCode:
                        emailCodeCard
                    case .cookieImport:
                        cookieImportCard
                    case .browserSheet:
                        browserLaunchCard
                    }

                    if let statusMessage {
                        Text(statusMessage)
                            .font(ClaudeFonts.sans(13))
                            .foregroundColor(ClaudeColors.accent)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(ClaudeColors.accent.opacity(0.1))
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }

                    if let errorMessage {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(errorMessage)
                                .font(ClaudeFonts.sans(13))
                                .foregroundColor(.red)

                            if showChallengeFallback {
                                HStack(spacing: 10) {
                                    Button("Browser Sign-In") {
                                        showBrowserSheet = true
                                    }
                                    .font(ClaudeFonts.sans(13, weight: .semibold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(ClaudeColors.accent)
                                    .clipShape(Capsule())

                                    Button("Paste Session Key") {
                                        selectedMethod = .cookieImport
                                    }
                                    .font(ClaudeFonts.sans(13, weight: .medium))
                                    .foregroundColor(ClaudeColors.textPrimary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(ClaudeColors.surface)
                                    .clipShape(Capsule())
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(Color.red.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                }
                .padding(18)
            }
            .background(ClaudeColors.background.ignoresSafeArea())
            .navigationTitle("Claude.ai Account")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") { dismiss() }
                        .foregroundColor(ClaudeColors.textSecondary)
                }
            }
            .sheet(isPresented: $showBrowserSheet) {
                ClaudeBrowserSignInSheet {
                    showBrowserSheet = false
                    Task {
                        await onConnected()
                        dismiss()
                    }
                }
            }
        }
    }

    // MARK: - Email Code Method

    private var emailCodeCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Email Login Code")
                .font(ClaudeFonts.sans(15, weight: .semibold))
                .foregroundColor(ClaudeColors.textPrimary)

            Text("Uses claude.ai's native email verification API without opening a browser.")
                .font(ClaudeFonts.sans(12.5))
                .foregroundColor(ClaudeColors.textSecondary)

            TextField("you@example.com", text: $emailInput)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(ClaudeFonts.sans(15))
                .padding(12)
                .background(ClaudeColors.surface)
                .clipShape(RoundedRectangle(cornerRadius: 11))

            if codeSent {
                TextField("6-digit email code", text: $verificationCodeInput)
                    .keyboardType(.asciiCapable)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(ClaudeFonts.mono(16))
                    .padding(12)
                    .background(ClaudeColors.surface)
                    .clipShape(RoundedRectangle(cornerRadius: 11))
            }

            HStack(spacing: 10) {
                Button {
                    Task { await sendEmailCodeAction() }
                } label: {
                    HStack {
                        if isWorking && !codeSent {
                            ProgressView().tint(.white).scaleEffect(0.85)
                        }
                        Text(codeSent ? "Resend Code" : "Send Login Code")
                            .font(ClaudeFonts.sans(14.5, weight: .semibold))
                    }
                    .frame(maxWidth: codeSent ? nil : .infinity)
                    .foregroundColor(codeSent ? ClaudeColors.textPrimary : .white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 11)
                    .background(codeSent ? ClaudeColors.surface : ClaudeColors.accent)
                    .clipShape(RoundedRectangle(cornerRadius: 11))
                }
                .disabled(isWorking || emailInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if codeSent {
                    Button {
                        Task { await verifyEmailCodeAction() }
                    } label: {
                        HStack {
                            if isWorking {
                                ProgressView().tint(.white).scaleEffect(0.85)
                            }
                            Text("Verify & Connect")
                                .font(ClaudeFonts.sans(14.5, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .background(ClaudeColors.accent)
                        .clipShape(RoundedRectangle(cornerRadius: 11))
                    }
                    .disabled(isWorking || verificationCodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(16)
        .background(ClaudeColors.card)
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(ClaudeColors.border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - Session Cookie / Safari Import Method

    private var cookieImportCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Import Session Key or Cookie Header")
                .font(ClaudeFonts.sans(15, weight: .semibold))
                .foregroundColor(ClaudeColors.textPrimary)

            Text("Sign in to claude.ai in Safari or a desktop browser, then copy your `sessionKey` (`sk-ant-sid01-...`), full `Cookie:` header, or Cookie-Editor JSON.")
                .font(ClaudeFonts.sans(12.5))
                .foregroundColor(ClaudeColors.textSecondary)

            HStack(spacing: 10) {
                Button {
                    if let url = URL(string: "https://claude.ai/login") {
                        openURL(url)
                    }
                } label: {
                    Label("Open claude.ai in Safari", systemImage: "safari")
                        .font(ClaudeFonts.sans(13.5, weight: .medium))
                        .foregroundColor(ClaudeColors.accent)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(ClaudeColors.accent.opacity(0.12))
                        .clipShape(Capsule())
                }

                Button {
                    if let pasted = UIPasteboard.general.string {
                        sessionInput = pasted
                    }
                } label: {
                    Label("Paste", systemImage: "doc.on.clipboard")
                        .font(ClaudeFonts.sans(13.5, weight: .medium))
                        .foregroundColor(ClaudeColors.textPrimary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(ClaudeColors.surface)
                        .clipShape(Capsule())
                }
            }

            TextEditor(text: $sessionInput)
                .font(ClaudeFonts.mono(12))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .frame(minHeight: 88)
                .padding(8)
                .scrollContentBackground(.hidden)
                .background(ClaudeColors.surface)
                .clipShape(RoundedRectangle(cornerRadius: 11))

            Button {
                Task { await connectPastedCookieAction() }
            } label: {
                HStack {
                    if isWorking {
                        ProgressView().tint(.white).scaleEffect(0.85)
                    }
                    Text("Connect Account")
                        .font(ClaudeFonts.sans(15, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .foregroundColor(.white)
                .padding(.vertical, 12)
                .background(ClaudeColors.accent)
                .clipShape(RoundedRectangle(cornerRadius: 11))
            }
            .disabled(isWorking || sessionInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(16)
        .background(ClaudeColors.card)
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(ClaudeColors.border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - Browser Sheet Launch Method

    private var browserLaunchCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("Interactive Browser Sign-In")
                    .font(ClaudeFonts.sans(15, weight: .semibold))
                    .foregroundColor(ClaudeColors.textPrimary)

                Spacer()

                Text("Firefox 161 Gecko")
                    .font(ClaudeFonts.sans(11, weight: .semibold))
                    .foregroundColor(ClaudeColors.accent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(ClaudeColors.accent.opacity(0.14))
                    .clipShape(Capsule())
            }

            Text("Sign in with Google, Apple, SSO, or Cloudflare Turnstile verification inside the built-in Mozilla Firefox 161 (Gecko) browser. Once login finishes, your session cookie is saved securely and the browser closes automatically.")
                .font(ClaudeFonts.sans(12.5))
                .foregroundColor(ClaudeColors.textSecondary)

            Button {
                showBrowserSheet = true
            } label: {
                HStack {
                    ClaudeIconView(asset: "anthropicon_globe", size: 16)
                    Text("Launch Browser Sign-In")
                        .font(ClaudeFonts.sans(15, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .foregroundColor(.white)
                .padding(.vertical, 12)
                .background(ClaudeColors.accent)
                .clipShape(RoundedRectangle(cornerRadius: 11))
            }

            Text("Powered by the embedded Firefox 161 Gecko engine for modern JavaScript, OAuth, and Turnstile compatibility. You can also switch to Email Code or Session Key anytime.")
                .font(ClaudeFonts.sans(12))
                .foregroundColor(ClaudeColors.textSecondary)
        }
        .padding(16)
        .background(ClaudeColors.card)
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(ClaudeColors.border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - Actions

    private func sendEmailCodeAction() async {
        isWorking = true
        errorMessage = nil
        statusMessage = nil
        showChallengeFallback = false
        defer { isWorking = false }

        do {
            try await ClaudeAccountService.shared.sendEmailCode(email: emailInput)
            codeSent = true
            statusMessage = "Check \(emailInput.trimmingCharacters(in: .whitespacesAndNewlines)) for your 6-digit login code."
        } catch ClaudeAccountError.challengeRequired(let msg) {
            errorMessage = msg
            showChallengeFallback = true
        } catch {
            errorMessage = error.localizedDescription
            showChallengeFallback = true
        }
    }

    private func verifyEmailCodeAction() async {
        isWorking = true
        errorMessage = nil
        statusMessage = nil
        showChallengeFallback = false
        defer { isWorking = false }

        do {
            _ = try await ClaudeAccountService.shared.verifyEmailCode(
                email: emailInput,
                code: verificationCodeInput
            )
            let ua = (WebUserAgentPreset(rawValue: uaPresetRaw) ?? .safari26).userAgentString
            ClaudeAccountService.shared.setActiveUserAgent(ua)
            try await accountStore.validateAndLoadAccount()
            await onConnected()
            dismiss()
        } catch ClaudeAccountError.challengeRequired(let msg) {
            errorMessage = msg
            showChallengeFallback = true
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func connectPastedCookieAction() async {
        isWorking = true
        errorMessage = nil
        statusMessage = nil
        showChallengeFallback = false
        defer { isWorking = false }

        do {
            let ua = (WebUserAgentPreset(rawValue: uaPresetRaw) ?? .safari26).userAgentString
            try await accountStore.connectWithSessionInput(sessionInput, userAgent: ua)
            await onConnected()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// Interactive Mozilla Firefox 161 (Gecko) browser modal that captures HttpOnly `sessionKey` cookies once login succeeds.
struct ClaudeBrowserSignInSheet: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var geckoController = GeckoBrowserController(
        initialURL: URL(string: "https://claude.ai/login")!
    )
    @ObservedObject private var accountStore = ClaudeAccountStore.shared

    let onCapturedSession: () -> Void

    @State private var statusBanner = "Sign in on claude.ai. Claude16 will capture your session automatically."
    @State private var capturedOnce = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text("Firefox 161 Gecko")
                        .font(ClaudeFonts.sans(11, weight: .semibold))
                        .foregroundColor(ClaudeColors.accent)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(ClaudeColors.accent.opacity(0.14))
                        .clipShape(Capsule())

                    ProgressView().scaleEffect(0.75)

                    Text(statusBanner)
                        .font(ClaudeFonts.sans(12))
                        .foregroundColor(ClaudeColors.textSecondary)
                        .lineLimit(2)

                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(ClaudeColors.surface)

                GeckoBrowserRepresentable(controller: geckoController)
                    .ignoresSafeArea(edges: .bottom)
            }
            .navigationTitle("Sign in to claude.ai")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Close") { dismiss() }
                        .foregroundColor(ClaudeColors.textSecondary)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Menu {
                        Button("Check Session Now") {
                            Task { await pollCookiesOnce(manual: true) }
                        }
                        Button("Reload Login Page") {
                            geckoController.reload()
                        }
                        Button {
                            geckoController.toggleDesktopMode()
                        } label: {
                            Label(
                                geckoController.isDesktopMode ? "Use Mobile Profile" : "Use Desktop Profile",
                                systemImage: geckoController.isDesktopMode ? "iphone" : "desktopcomputer"
                            )
                        }
                        Divider()
                        Button("Clear Browser Data", role: .destructive) {
                            Task {
                                await geckoController.clearWebsiteData()
                                statusBanner = "Browser data cleared. Sign in on claude.ai."
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .foregroundColor(ClaudeColors.accent)
                    }
                }
            }
            .task {
                while !Task.isCancelled && !capturedOnce {
                    await pollCookiesOnce(manual: false)
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                }
            }
            .sheet(item: $geckoController.popupController) { popup in
                GeckoPopupSheetView(popup: popup) {
                    geckoController.closePopup()
                }
            }
        }
    }

    private func pollCookiesOnce(manual: Bool) async {
        guard !capturedOnce else { return }
        do {
            let extracted = await geckoController.extractClaudeCookies()
            let captured = try await accountStore.captureFromCookies(
                extracted.cookies,
                userAgent: extracted.userAgent ?? geckoController.effectiveUserAgent
            )
            if captured {
                capturedOnce = true
                statusBanner = "Session captured! Loading native workspace..."
                onCapturedSession()
            } else if manual {
                statusBanner = "No sessionKey cookie found yet. Finish signing in first."
            }
        } catch {
            if manual {
                statusBanner = error.localizedDescription
            }
        }
    }
}
