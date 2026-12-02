import Foundation
import WebKit

/// Errors raised by direct `https://claude.ai/api` communication.
enum ClaudeAccountError: LocalizedError {
    case notSignedIn
    case sessionExpired(String)
    case challengeRequired(String)
    case missingOrganization
    case httpError(statusCode: Int, message: String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .notSignedIn:
            return "Sign in with your claude.ai account to use Claude.ai mode."
        case .sessionExpired(let msg):
            return msg.isEmpty ? "Your claude.ai session expired. Please sign in again." : msg
        case .challengeRequired(let msg):
            return msg
        case .missingOrganization:
            return "No active Claude organization was found on this account."
        case .httpError(let code, let msg):
            return "Claude.ai error (\(code)): \(msg)"
        case .invalidResponse:
            return "Unexpected response from claude.ai."
        }
    }
}

/// Direct HTTP & SSE client for the official `https://claude.ai/api` backend.
final class ClaudeAccountService {
    static let shared = ClaudeAccountService()

    private let baseURL = URL(string: "https://claude.ai")!
    private let rootParentUUID = "00000000-0000-4000-8000-000000000000"
    private let userAgentDefaultsKey = "claude16_cookie_user_agent_v1"

    private let urlSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 600
        return URLSession(configuration: cfg)
    }()

    private init() {}

    // MARK: - Cookie & Credential Normalization

    var activeUserAgent: String {
        UserDefaults.standard.string(forKey: userAgentDefaultsKey)
            ?? WebUserAgentPreset.safari26.userAgentString
    }

    func setActiveUserAgent(_ userAgent: String?) {
        let trimmed = (userAgent ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            UserDefaults.standard.removeObject(forKey: userAgentDefaultsKey)
        } else {
            UserDefaults.standard.set(trimmed, forKey: userAgentDefaultsKey)
        }
    }

    /// Accepts raw `sk-ant-sid...` tokens, `Cookie:` headers, or Cookie-Editor JSON arrays.
    static func normalizeSessionInput(_ raw: String) -> (sessionKey: String, cookieHeader: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", "") }

        if trimmed.hasPrefix("["),
           let data = trimmed.data(using: .utf8),
           let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            var pairs: [(String, String)] = []
            var sessionKey = ""
            for item in list {
                guard let name = item["name"] as? String,
                      let value = item["value"] as? String,
                      !name.isEmpty else { continue }
                if name == "sessionKey" { sessionKey = value }
                pairs.append((name, value))
            }
            let header = pairs.map { "\($0.0)=\($0.1)" }.joined(separator: "; ")
            return (sessionKey, header)
        }

        var cleaned = trimmed
        if cleaned.lowercased().hasPrefix("cookie:") {
            cleaned = String(cleaned.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if !cleaned.contains("=") && !cleaned.contains(";") {
            return (cleaned, "sessionKey=\(cleaned)")
        }

        var orderedNames: [String] = []
        var map: [String: String] = [:]
        for part in cleaned.split(separator: ";") {
            let segment = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let eqIdx = segment.firstIndex(of: "=") else { continue }
            let name = String(segment[..<eqIdx]).trimmingCharacters(in: .whitespaces)
            let value = String(segment[segment.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !value.isEmpty else { continue }
            if map[name] == nil { orderedNames.append(name) }
            map[name] = value
        }

        let sessionKey = map["sessionKey"] ?? ""
        let header = orderedNames.compactMap { name in
            map[name].map { "\(name)=\($0)" }
        }.joined(separator: "; ")
        return (sessionKey, header)
    }

    static func mergeCookieHeader(_ existing: String, with cookies: [HTTPCookie]) -> (sessionKey: String, cookieHeader: String, lastActiveOrg: String?) {
        var orderedNames: [String] = []
        var map: [String: String] = [:]

        for part in existing.split(separator: ";") {
            let segment = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let eqIdx = segment.firstIndex(of: "=") else { continue }
            let name = String(segment[..<eqIdx]).trimmingCharacters(in: .whitespaces)
            let value = String(segment[segment.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !value.isEmpty else { continue }
            if map[name] == nil { orderedNames.append(name) }
            map[name] = value
        }

        for cookie in cookies {
            let domain = cookie.domain.lowercased()
            guard domain.contains("claude.ai") || domain.isEmpty else { continue }
            if map[cookie.name] == nil { orderedNames.append(cookie.name) }
            map[cookie.name] = cookie.value
        }

        let storedKey = KeychainStore.loadSessionKey()
        if (map["sessionKey"] ?? "").isEmpty && !storedKey.isEmpty {
            orderedNames.insert("sessionKey", at: 0)
            map["sessionKey"] = storedKey
        }

        let merged = orderedNames.compactMap { name in
            map[name].map { "\(name)=\($0)" }
        }.joined(separator: "; ")

        return (map["sessionKey"] ?? "", merged, map["lastActiveOrg"])
    }

    // MARK: - Email Code Sign-In

    func sendEmailCode(email: String) async throws {
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedEmail.isEmpty else {
            throw ClaudeAccountError.httpError(statusCode: 400, message: "Please enter a valid email address.")
        }

        let utcOffset = -(TimeZone.current.secondsFromGMT() / 60)
        let payload: [String: Any] = [
            "utc_offset": utcOffset,
            "email_address": trimmedEmail,
            "login_intent": "magic_link",
            "locale": "en-US",
            "source": "claude"
        ]
        let (data, _) = try await performData(
            path: "/api/auth/send_magic_link",
            method: "POST",
            jsonBody: payload,
            refererPath: "/login",
            requiresAuth: false
        )

        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let ssoURL = json["sso_url"] as? String, !ssoURL.isEmpty {
            throw ClaudeAccountError.challengeRequired("This email uses Single Sign-On (SSO). Please use Browser Sign-In or Session Key.")
        }
    }

    func verifyEmailCode(email: String, code: String) async throws -> (sessionKey: String, cookieHeader: String) {
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload: [String: Any] = [
            "credentials": [
                "method": "code",
                "email_address": trimmedEmail,
                "code": cleanedCode
            ],
            "locale": "en-US",
            "source": "claude"
        ]

        let (data, _) = try await performData(
            path: "/api/auth/verify_magic_link",
            method: "POST",
            jsonBody: payload,
            refererPath: "/login",
            requiresAuth: false
        )

        var sessionKey = KeychainStore.loadSessionKey()
        var cookieHeader = KeychainStore.loadCookieHeader()

        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let candidate = (json["session_key"] as? String) ?? (json["sessionKey"] as? String) ?? ""
            if !candidate.isEmpty {
                sessionKey = candidate
                let merged = Self.mergeCookieHeader(
                    cookieHeader,
                    with: [HTTPCookie(properties: [
                        .domain: ".claude.ai",
                        .path: "/",
                        .name: "sessionKey",
                        .value: candidate,
                        .secure: "TRUE"
                    ])].compactMap { $0 }
                )
                cookieHeader = merged.cookieHeader
            }
        }

        guard !sessionKey.isEmpty || cookieHeader.contains("sessionKey=") else {
            throw ClaudeAccountError.challengeRequired(
                "Verification succeeded on claude.ai, but no session cookie was issued directly. Use Browser Sign-In or Safari to complete login."
            )
        }

        KeychainStore.saveSessionKey(sessionKey)
        KeychainStore.saveCookieHeader(cookieHeader)
        return (sessionKey, cookieHeader)
    }

    // MARK: - Organizations, Profile & Models

    func fetchOrganizations() async throws -> [ClaudeOrganization] {
        let (data, _) = try await performData(path: "/api/organizations", method: "GET")
        guard let list = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw ClaudeAccountError.invalidResponse
        }

        var orgs: [ClaudeOrganization] = []
        for item in list {
            guard let uuid = item["uuid"] as? String, !uuid.isEmpty else { continue }
            let name = (item["name"] as? String) ?? "Personal"
            let caps = (item["capabilities"] as? [String]) ?? []
            let rateTier = item["rate_limit_tier"] as? String
            let billing = item["billing_type"] as? String
            orgs.append(ClaudeOrganization(
                uuid: uuid,
                name: name,
                capabilities: caps,
                rateLimitTier: rateTier,
                billingType: billing
            ))
        }
        return orgs
    }

    func fetchAccountEmail() async -> String? {
        guard let (data, _) = try? await performData(path: "/api/account_profile", method: "GET"),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return (json["email_address"] as? String)
            ?? (json["email"] as? String)
            ?? (json["full_name"] as? String)
    }

    func fetchBootstrapModels(orgUUID: String) async -> [ClaudeModelOption] {
        guard let (data, _) = try? await performData(
            path: "/api/bootstrap/\(orgUUID)/app_start?growthbook_format=sdk&include_system_prompts=false",
            method: "GET"
        ),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }

        var results: [ClaudeModelOption] = []
        var seen: Set<String> = []

        func appendModel(id: String, name: String? = nil, tagline: String? = nil) {
            let cleanId = id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard cleanId.hasPrefix("claude-"), seen.insert(cleanId).inserted else { return }
            results.append(ClaudeModelOption(
                id: cleanId,
                displayName: (name?.isEmpty == false) ? name! : ClaudeModelOption.displayName(for: cleanId),
                tagline: tagline ?? "Enabled on your claude.ai account",
                supportsThinking: ClaudeModelOption.modelSupportsThinking(cleanId)
            ))
        }

        if let modelConfigs = json["model_configs"] as? [[String: Any]] {
            for cfg in modelConfigs {
                if let id = (cfg["model"] as? String) ?? (cfg["id"] as? String) {
                    appendModel(
                        id: id,
                        name: (cfg["display_name"] as? String) ?? (cfg["name"] as? String),
                        tagline: cfg["description"] as? String
                    )
                }
            }
        }
        if let account = json["account"] as? [String: Any],
           let settings = account["settings"] as? [String: Any],
           let favored = settings["favored_models"] as? [String] {
            for id in favored { appendModel(id: id) }
        }
        return results
    }

    // MARK: - Conversations CRUD & History Tree

    func listConversations(orgUUID: String, limit: Int = 50, offset: Int = 0) async throws -> [Conversation] {
        let v2Path = "/api/organizations/\(orgUUID)/chat_conversations_v2?limit=\(limit)&offset=\(offset)&archived=false"
        let rawList: [[String: Any]]

        do {
            let (data, _) = try await performData(path: v2Path, method: "GET")
            rawList = try Self.extractConversationArray(from: data)
        } catch ClaudeAccountError.httpError(statusCode: 404, _) {
            let legacyPath = "/api/organizations/\(orgUUID)/chat_conversations"
            let (data, _) = try await performData(path: legacyPath, method: "GET")
            rawList = try Self.extractConversationArray(from: data)
        }

        return rawList.compactMap { item -> Conversation? in
            guard let uuidStr = item["uuid"] as? String, !uuidStr.isEmpty else { return nil }
            if (item["is_archived"] as? Bool) == true { return nil }
            let titleRaw = (item["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let title = titleRaw.isEmpty ? "New chat" : titleRaw
            let createdAt = Self.parseISO8601(item["created_at"] as? String) ?? Date()
            let updatedAt = Self.parseISO8601(item["updated_at"] as? String) ?? createdAt
            let modelId = (item["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let isStarred = (item["is_starred"] as? Bool) ?? false
            let leafUUID = item["current_leaf_message_uuid"] as? String

            return Conversation(
                id: UUID(uuidString: uuidStr) ?? UUID(),
                title: title,
                messages: [],
                modelId: (modelId?.isEmpty == false) ? modelId! : ClaudeModelOption.accountAutoModelId,
                isPinned: isStarred,
                createdAt: createdAt,
                updatedAt: updatedAt,
                remoteUUID: uuidStr.lowercased(),
                parentMessageUUID: leafUUID,
                isCloudSynced: true,
                needsHistoryFetch: true
            )
        }
    }

    func fetchConversation(orgUUID: String, convUUID: String) async throws -> (
        messages: [ChatMessage],
        leafMessageUUID: String?,
        modelId: String?,
        title: String?
    ) {
        let path = "/api/organizations/\(orgUUID)/chat_conversations/\(convUUID)?tree=True&rendering_mode=messages&render_all_tools=true&include_inline_comparison=true&renders_source_card=true"
        let (data, _) = try await performData(path: path, method: "GET", refererPath: "/chat/\(convUUID)")

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ClaudeAccountError.invalidResponse
        }

        let title = (json["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelId = json["model"] as? String
        let leafUUID = json["current_leaf_message_uuid"] as? String
        let rawMessages = (json["chat_messages"] as? [[String: Any]]) ?? []

        let orderedRaw = Self.reconstructBranch(messages: rawMessages, leafUUID: leafUUID)
        let mapped: [ChatMessage] = orderedRaw.compactMap { msgDict in
            let sender = (msgDict["sender"] as? String ?? "").lowercased()
            let role: ChatRole = (sender == "human" || sender == "user") ? .user : .assistant
            let msgUUIDStr = msgDict["uuid"] as? String
            let createdAt = Self.parseISO8601(msgDict["created_at"] as? String) ?? Date()

            let parsed = Self.extractMessageContent(msgDict)
            let summaries = Self.extractAttachmentNames(msgDict)

            if parsed.text.isEmpty && parsed.thinking.isEmpty && summaries.isEmpty {
                return nil
            }

            return ChatMessage(
                id: msgUUIDStr.flatMap(UUID.init(uuidString:)) ?? UUID(),
                role: role,
                text: parsed.text,
                thinkingText: parsed.thinking,
                attachments: [],
                attachmentSummaries: summaries,
                createdAt: createdAt,
                isError: false,
                remoteUUID: msgUUIDStr
            )
        }

        let resolvedLeaf = leafUUID ?? orderedRaw.last?["uuid"] as? String
        return (mapped, resolvedLeaf, modelId, title)
    }

    func createConversation(orgUUID: String, convUUID: String, modelId: String?) async throws {
        var payload: [String: Any] = [
            "uuid": convUUID.lowercased(),
            "name": "",
            "include_conversation_preferences": true
        ]
        if let modelId, !modelId.isEmpty, modelId != ClaudeModelOption.accountAutoModelId {
            payload["model"] = modelId
        }
        _ = try await performData(
            path: "/api/organizations/\(orgUUID)/chat_conversations",
            method: "POST",
            jsonBody: payload
        )
    }

    func renameConversation(orgUUID: String, convUUID: String, title: String) async throws {
        _ = try await performData(
            path: "/api/organizations/\(orgUUID)/chat_conversations/\(convUUID)?rendering_mode=raw",
            method: "PUT",
            jsonBody: ["name": title],
            refererPath: "/chat/\(convUUID)"
        )
    }

    func setStarred(orgUUID: String, convUUID: String, isStarred: Bool) async throws {
        _ = try await performData(
            path: "/api/organizations/\(orgUUID)/chat_conversations/\(convUUID)?rendering_mode=raw",
            method: "PUT",
            jsonBody: ["is_starred": isStarred],
            refererPath: "/chat/\(convUUID)"
        )
    }

    func deleteConversation(orgUUID: String, convUUID: String) async throws {
        _ = try await performData(
            path: "/api/organizations/\(orgUUID)/chat_conversations/\(convUUID)",
            method: "DELETE",
            refererPath: "/chats"
        )
    }

    // MARK: - Uploads & Attachments

    func prepareAttachments(orgUUID: String, attachments: [ChatAttachment]) async throws -> (
        inlineAttachments: [[String: Any]],
        fileUUIDs: [String]
    ) {
        var inlineAttachments: [[String: Any]] = []
        var fileUUIDs: [String] = []

        for att in attachments {
            switch att.kind {
            case .image:
                let uploadedUUID = try await uploadBinaryFile(orgUUID: orgUUID, attachment: att)
                fileUUIDs.append(uploadedUUID)
            case .textFile:
                if let text = String(data: att.data, encoding: .utf8), att.data.count <= 512_000 {
                    inlineAttachments.append([
                        "file_name": att.filename,
                        "file_type": att.mimeType,
                        "file_size": att.data.count,
                        "extracted_content": text
                    ])
                } else if let converted = try? await convertDocument(orgUUID: orgUUID, attachment: att) {
                    inlineAttachments.append(converted)
                } else {
                    let uploadedUUID = try await uploadBinaryFile(orgUUID: orgUUID, attachment: att)
                    fileUUIDs.append(uploadedUUID)
                }
            }
        }
        return (inlineAttachments, fileUUIDs)
    }

    private func uploadBinaryFile(orgUUID: String, attachment: ChatAttachment) async throws -> String {
        let data = try await performMultipart(
            path: "/api/\(orgUUID)/upload",
            fieldName: "file",
            filename: attachment.filename,
            mimeType: attachment.mimeType,
            fileData: attachment.data
        )
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let uuid = json["file_uuid"] as? String,
              !uuid.isEmpty else {
            throw ClaudeAccountError.invalidResponse
        }
        return uuid
    }

    private func convertDocument(orgUUID: String, attachment: ChatAttachment) async throws -> [String: Any] {
        let data = try await performMultipart(
            path: "/api/organizations/\(orgUUID)/convert_document",
            fieldName: "file",
            filename: attachment.filename,
            mimeType: attachment.mimeType,
            fileData: attachment.data
        )
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ClaudeAccountError.invalidResponse
        }
        return json
    }

    // MARK: - Streaming Completion

    func streamCompletion(
        orgUUID: String,
        convUUID: String,
        prompt: String,
        parentMessageUUID: String?,
        modelId: String?,
        enableThinking: Bool,
        attachments: [ChatAttachment],
        onMessageIDs: @escaping @MainActor (String?, String?) -> Void,
        onDelta: @escaping @MainActor (StreamDelta) -> Void
    ) async throws {
        let prepared = try await prepareAttachments(orgUUID: orgUUID, attachments: attachments)

        var payload: [String: Any] = [
            "prompt": prompt,
            "parent_message_uuid": parentMessageUUID ?? rootParentUUID,
            "timezone": TimeZone.current.identifier,
            "locale": "en-US",
            "rendering_mode": "messages",
            "attachments": prepared.inlineAttachments,
            "files": prepared.fileUUIDs
        ]

        if let modelId, !modelId.isEmpty, modelId != ClaudeModelOption.accountAutoModelId {
            payload["model"] = modelId
        }
        if enableThinking {
            payload["paprika_mode"] = "extended"
            payload["thinking_mode"] = "extended"
        }

        var request = try buildRequest(
            path: "/api/organizations/\(orgUUID)/chat_conversations/\(convUUID)/completion",
            method: "POST",
            refererPath: "/chat/\(convUUID)",
            accept: "text/event-stream",
            requiresAuth: true
        )
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (bytes, response) = try await urlSession.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ClaudeAccountError.invalidResponse
        }

        captureSetCookies(from: http)

        if !(200...299).contains(http.statusCode) {
            var errData = Data()
            for try await byte in bytes {
                errData.append(byte)
                if errData.count > 12_288 { break }
            }
            throw mapHTTPError(statusCode: http.statusCode, data: errData)
        }

        var activeBlockType = "text"
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data:") else { continue }
            let rawJSON = String(line.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
            if rawJSON.isEmpty || rawJSON == "[DONE]" { continue }

            guard let data = rawJSON.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }

            if let type = obj["type"] as? String {
                switch type {
                case "message_start":
                    if let msg = obj["message"] as? [String: Any] {
                        let assistantUUID = msg["uuid"] as? String
                        let humanUUID = msg["parent_uuid"] as? String
                        await onMessageIDs(assistantUUID, humanUUID)
                    }
                case "content_block_start":
                    if let block = obj["content_block"] as? [String: Any] {
                        let blockType = (block["type"] as? String) ?? "text"
                        activeBlockType = blockType
                        if blockType == "thinking", let initial = block["thinking"] as? String, !initial.isEmpty {
                            await onDelta(.thinking(initial))
                        } else if blockType == "text", let initial = block["text"] as? String, !initial.isEmpty {
                            await onDelta(.text(initial))
                        }
                    }
                case "content_block_delta":
                    if let delta = obj["delta"] as? [String: Any] {
                        let deltaType = (delta["type"] as? String) ?? ""
                        if deltaType == "thinking_delta" || activeBlockType == "thinking",
                           let thinking = delta["thinking"] as? String, !thinking.isEmpty {
                            await onDelta(.thinking(thinking))
                        } else if let text = delta["text"] as? String, !text.isEmpty {
                            await onDelta(.text(text))
                        }
                    }
                case "completion":
                    if let chunk = obj["completion"] as? String, !chunk.isEmpty {
                        await onDelta(.text(chunk))
                    }
                case "error":
                    let msg = ((obj["error"] as? [String: Any])?["message"] as? String)
                        ?? (obj["message"] as? String)
                        ?? "Claude.ai streaming error."
                    throw ClaudeAccountError.httpError(statusCode: http.statusCode, message: msg)
                default:
                    break
                }
            } else if let chunk = obj["completion"] as? String, !chunk.isEmpty {
                await onDelta(.text(chunk))
            }
        }
    }

    func stopResponse(orgUUID: String, convUUID: String) async {
        _ = try? await performData(
            path: "/api/organizations/\(orgUUID)/chat_conversations/\(convUUID)/stop_response",
            method: "POST",
            jsonBody: [:],
            refererPath: "/chat/\(convUUID)"
        )
    }

    // MARK: - Shared HTTP Helpers

    private func buildRequest(
        path: String,
        method: String,
        refererPath: String = "/chats",
        accept: String = "application/json",
        requiresAuth: Bool = true
    ) throws -> URLRequest {
        guard let url = URL(string: path, relativeTo: baseURL) else {
            throw ClaudeAccountError.invalidResponse
        }

        let merged = Self.mergeCookieHeader(KeychainStore.loadCookieHeader(), with: [])
        if requiresAuth && merged.sessionKey.isEmpty && !merged.cookieHeader.contains("sessionKey=") {
            throw ClaudeAccountError.notSignedIn
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("https://claude.ai", forHTTPHeaderField: "Origin")
        request.setValue("https://claude.ai\(refererPath)", forHTTPHeaderField: "Referer")
        request.setValue("web_claude_ai", forHTTPHeaderField: "anthropic-client-platform")
        request.setValue(activeUserAgent, forHTTPHeaderField: "User-Agent")

        if !merged.cookieHeader.isEmpty {
            request.setValue(merged.cookieHeader, forHTTPHeaderField: "Cookie")
        }
        return request
    }

    private func performData(
        path: String,
        method: String,
        jsonBody: Any? = nil,
        refererPath: String = "/chats",
        requiresAuth: Bool = true
    ) async throws -> (Data, HTTPURLResponse) {
        var request = try buildRequest(
            path: path,
            method: method,
            refererPath: refererPath,
            accept: "application/json",
            requiresAuth: requiresAuth
        )
        if let jsonBody {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: jsonBody)
        }

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ClaudeAccountError.invalidResponse
        }
        captureSetCookies(from: http)

        guard (200...299).contains(http.statusCode) else {
            throw mapHTTPError(statusCode: http.statusCode, data: data)
        }
        return (data, http)
    }

    private func performMultipart(
        path: String,
        fieldName: String,
        filename: String,
        mimeType: String,
        fileData: Data
    ) async throws -> Data {
        var request = try buildRequest(path: path, method: "POST", refererPath: "/chats", accept: "application/json")
        let boundary = "Claude16-\(UUID().uuidString)"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"\(fieldName)\"; filename=\"\(filename)\"\r\n".utf8))
        body.append(Data("Content-Type: \(mimeType)\r\n\r\n".utf8))
        body.append(fileData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        request.httpBody = body

        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ClaudeAccountError.invalidResponse
        }
        captureSetCookies(from: http)

        guard (200...299).contains(http.statusCode) else {
            throw mapHTTPError(statusCode: http.statusCode, data: data)
        }
        return data
    }

    private func captureSetCookies(from response: HTTPURLResponse) {
        guard let url = response.url,
              let headerFields = response.allHeaderFields as? [String: String] else {
            return
        }
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: headerFields, for: url)
        guard !cookies.isEmpty else { return }
        let merged = Self.mergeCookieHeader(KeychainStore.loadCookieHeader(), with: cookies)
        if !merged.cookieHeader.isEmpty {
            KeychainStore.saveCookieHeader(merged.cookieHeader)
        }
        if !merged.sessionKey.isEmpty {
            KeychainStore.saveSessionKey(merged.sessionKey)
        }
    }

    private func mapHTTPError(statusCode: Int, data: Data) -> ClaudeAccountError {
        let rawText = String(data: data, encoding: .utf8) ?? ""
        let lower = rawText.lowercased()

        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let errObj = json["error"] as? [String: Any]
            let errType = (errObj?["type"] as? String ?? json["type"] as? String ?? "").lowercased()
            let errCode = (errObj?["error_code"] as? String ?? json["error_code"] as? String ?? "").lowercased()

            var detailText: String?
            if let dStr = json["detail"] as? String {
                detailText = dStr
            } else if let dList = json["detail"] as? [[String: Any]] {
                let parts = dList.compactMap { $0["msg"] as? String }
                if !parts.isEmpty { detailText = parts.joined(separator: "; ") }
            }

            let message = (errObj?["message"] as? String)
                ?? (json["message"] as? String)
                ?? detailText
                ?? rawText

            if errType.contains("hcaptcha")
                || errCode.contains("attestation")
                || lower.contains("hcaptcha")
                || lower.contains("captcha")
                || lower.contains("client_attestation") {
                return .challengeRequired("Claude.ai requires interactive verification for this sign-in. Use Browser Sign-In or paste your Session Key.")
            }
            if statusCode == 401 || errType.contains("permission") || errType.contains("authentication") {
                return .sessionExpired(message)
            }
            return .httpError(statusCode: statusCode, message: message.isEmpty ? "HTTP \(statusCode)" : message)
        }

        if statusCode == 403 && (lower.contains("cloudflare") || lower.contains("just a moment") || lower.contains("cf-")) {
            return .challengeRequired("Cloudflare requested a quick browser check. Use Browser Sign-In to refresh your session cookie.")
        }
        if statusCode == 401 || statusCode == 403 {
            return .sessionExpired(rawText.isEmpty ? "Session unauthorized (\(statusCode)). Please sign in again." : String(rawText.prefix(240)))
        }
        return .httpError(statusCode: statusCode, message: rawText.isEmpty ? "HTTP \(statusCode)" : String(rawText.prefix(240)))
    }

    // MARK: - Parsing Helpers

    private static func extractConversationArray(from data: Data) throws -> [[String: Any]] {
        let obj = try JSONSerialization.jsonObject(with: data)
        if let arr = obj as? [[String: Any]] {
            return arr
        }
        if let dict = obj as? [String: Any], let arr = dict["data"] as? [[String: Any]] {
            return arr
        }
        throw ClaudeAccountError.invalidResponse
    }

    private static func reconstructBranch(messages: [[String: Any]], leafUUID: String?) -> [[String: Any]] {
        guard !messages.isEmpty else { return [] }

        if let leafUUID, !leafUUID.isEmpty {
            var byUUID: [String: [String: Any]] = [:]
            for msg in messages {
                if let uuid = msg["uuid"] as? String {
                    byUUID[uuid] = msg
                }
            }
            if byUUID[leafUUID] != nil {
                var chain: [[String: Any]] = []
                var visited: Set<String> = []
                var cursor: String? = leafUUID
                while let curr = cursor, let node = byUUID[curr], visited.insert(curr).inserted {
                    chain.append(node)
                    cursor = node["parent_message_uuid"] as? String
                }
                return chain.reversed()
            }
        }

        return messages.sorted { lhs, rhs in
            let li = (lhs["index"] as? Int) ?? 0
            let ri = (rhs["index"] as? Int) ?? 0
            if li != ri { return li < ri }
            let ld = parseISO8601(lhs["created_at"] as? String) ?? .distantPast
            let rd = parseISO8601(rhs["created_at"] as? String) ?? .distantPast
            return ld < rd
        }
    }

    private static func extractMessageContent(_ msgDict: [String: Any]) -> (text: String, thinking: String) {
        if let blocks = msgDict["content"] as? [[String: Any]], !blocks.isEmpty {
            var textParts: [String] = []
            var thinkingParts: [String] = []
            for block in blocks {
                let type = (block["type"] as? String ?? "").lowercased()
                if type == "thinking", let t = block["thinking"] as? String, !t.isEmpty {
                    thinkingParts.append(t)
                } else if type == "text", let t = block["text"] as? String, !t.isEmpty {
                    textParts.append(t)
                } else if type == "tool_use", let name = block["name"] as? String, textParts.isEmpty {
                    textParts.append("[\(name)]")
                }
            }
            let joinedText = textParts.joined(separator: "\n")
            let joinedThinking = thinkingParts.joined(separator: "\n")
            if !joinedText.isEmpty || !joinedThinking.isEmpty {
                return (joinedText, joinedThinking)
            }
        }
        return ((msgDict["text"] as? String) ?? "", "")
    }

    private static func extractAttachmentNames(_ msgDict: [String: Any]) -> [String] {
        var names: [String] = []
        for key in ["attachments", "files_v2", "files"] {
            guard let items = msgDict[key] as? [[String: Any]] else { continue }
            for item in items {
                if let name = item["file_name"] as? String, !name.isEmpty, !names.contains(name) {
                    names.append(name)
                }
            }
        }
        return names
    }

    private static func parseISO8601(_ str: String?) -> Date? {
        guard let str, !str.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = fractional.date(from: str) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: str)
    }
}

/// Observable account state managing `claude.ai` sign-in, active organization, and live cookie harvesting.
@MainActor
final class ClaudeAccountStore: ObservableObject {
    static let shared = ClaudeAccountStore()

    @Published private(set) var organizations: [ClaudeOrganization] = []
    @Published var activeOrgUUID: String
    @Published private(set) var accountEmail: String
    @Published private(set) var isValidating = false
    @Published private(set) var lastErrorMessage: String?

    private init() {
        self.activeOrgUUID = KeychainStore.loadOrganizationUUID()
        self.accountEmail = KeychainStore.loadAccountEmail()
    }

    var isSignedIn: Bool {
        let key = KeychainStore.loadSessionKey()
        let header = KeychainStore.loadCookieHeader()
        return !key.isEmpty || header.contains("sessionKey=")
    }

    var activeOrganization: ClaudeOrganization? {
        organizations.first(where: { $0.uuid == activeOrgUUID }) ?? organizations.first
    }

    var activePlanLabel: String {
        activeOrganization?.planBadge ?? (isSignedIn ? "Connected" : "Signed Out")
    }

    func selectOrganization(_ uuid: String) {
        activeOrgUUID = uuid
        KeychainStore.saveOrganizationUUID(uuid)
    }

    func connectWithSessionInput(_ rawInput: String, userAgent: String? = nil) async throws {
        let normalized = ClaudeAccountService.normalizeSessionInput(rawInput)
        guard !normalized.sessionKey.isEmpty else {
            throw ClaudeAccountError.httpError(
                statusCode: 400,
                message: "Could not find a sessionKey (starts with sk-ant-sid...) in the pasted input."
            )
        }

        if let userAgent {
            ClaudeAccountService.shared.setActiveUserAgent(userAgent)
        }
        KeychainStore.saveSessionKey(normalized.sessionKey)
        KeychainStore.saveCookieHeader(normalized.cookieHeader)
        try await validateAndLoadAccount()
    }

    /// Captures an authenticated `claude.ai` session from harvested cookies and loads the account.
    func captureFromCookies(_ allCookies: [HTTPCookie], userAgent: String?) async throws -> Bool {
        let claudeCookies = allCookies.filter { $0.domain.lowercased().contains("claude.ai") }
        guard let sessionCookie = claudeCookies.first(where: { $0.name == "sessionKey" && !$0.value.isEmpty }) else {
            return false
        }

        if let userAgent, !userAgent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ClaudeAccountService.shared.setActiveUserAgent(userAgent)
        }
        let merged = ClaudeAccountService.mergeCookieHeader("", with: claudeCookies)
        KeychainStore.saveSessionKey(sessionCookie.value)
        KeychainStore.saveCookieHeader(merged.cookieHeader)
        if let preferredOrg = merged.lastActiveOrg, !preferredOrg.isEmpty {
            KeychainStore.saveOrganizationUUID(preferredOrg)
            activeOrgUUID = preferredOrg
        }

        try await validateAndLoadAccount()
        return true
    }

    /// Reads `WKWebsiteDataStore.default().httpCookieStore` (including HttpOnly `sessionKey`) after interactive sign-in.
    func captureFromWKCookieStore(userAgent: String?) async throws -> Bool {
        let allCookies: [HTTPCookie] = await withCheckedContinuation { continuation in
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
                continuation.resume(returning: cookies)
            }
        }
        return try await captureFromCookies(allCookies, userAgent: userAgent)
    }

    func validateAndLoadAccount() async throws {
        isValidating = true
        lastErrorMessage = nil
        defer { isValidating = false }

        do {
            let orgs = try await ClaudeAccountService.shared.fetchOrganizations()
            guard !orgs.isEmpty else {
                throw ClaudeAccountError.missingOrganization
            }
            self.organizations = orgs

            if activeOrgUUID.isEmpty || !orgs.contains(where: { $0.uuid == activeOrgUUID }) {
                let preferred = orgs.first(where: { org in
                    org.capabilities.contains(where: { $0.lowercased().contains("chat") })
                }) ?? orgs[0]
                selectOrganization(preferred.uuid)
            }

            if let email = await ClaudeAccountService.shared.fetchAccountEmail() {
                self.accountEmail = email
                KeychainStore.saveAccountEmail(email)
            }

            let bootstrapModels = await ClaudeAccountService.shared.fetchBootstrapModels(orgUUID: activeOrgUUID)
            ModelCatalogStore.shared.updateAccountModels(bootstrapModels)
        } catch {
            lastErrorMessage = error.localizedDescription
            throw error
        }
    }

    func refreshIfSignedIn() async {
        guard isSignedIn else { return }
        _ = try? await validateAndLoadAccount()
    }

    func signOut() {
        KeychainStore.clearClaudeAccountSession()
        ClaudeAccountService.shared.setActiveUserAgent(nil)
        organizations = []
        activeOrgUUID = ""
        accountEmail = ""
        lastErrorMessage = nil
        ModelCatalogStore.shared.updateAccountModels([])
    }
}
