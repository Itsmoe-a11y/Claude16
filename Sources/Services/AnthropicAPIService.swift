import Foundation

enum AnthropicAPIError: LocalizedError {
    case missingAPIKey
    case invalidURL
    case httpError(statusCode: Int, message: String)
    case malformedStream(String)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "Add your Anthropic API key in Settings to use Native API mode."
        case .invalidURL:
            return "Invalid API endpoint URL."
        case .httpError(let code, let message):
            return "API error (\(code)): \(message)"
        case .malformedStream(let detail):
            return detail
        }
    }
}

enum StreamDelta {
    case thinking(String)
    case text(String)
}

final class AnthropicAPIService {
    static let shared = AnthropicAPIService()
    private init() {}

    func fetchModels(apiKey: String) async throws -> [ClaudeModelOption] {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw AnthropicAPIError.missingAPIKey }
        guard let url = URL(string: "https://api.anthropic.com/v1/models?limit=100") else {
            throw AnthropicAPIError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AnthropicAPIError.malformedStream("Unexpected response type.")
        }
        guard (200...299).contains(http.statusCode) else {
            throw AnthropicAPIError.httpError(
                statusCode: http.statusCode,
                message: Self.extractAPIErrorMessage(from: data)
            )
        }

        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["data"] as? [[String: Any]] else {
            throw AnthropicAPIError.malformedStream("Unable to parse models list.")
        }

        return list.compactMap { item in
            guard let id = item["id"] as? String, !id.isEmpty else { return nil }
            let displayName = (item["display_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return ClaudeModelOption(
                id: id,
                displayName: (displayName?.isEmpty == false ? displayName! : ClaudeModelOption.displayName(for: id)),
                tagline: "Live from Anthropic API",
                supportsThinking: ClaudeModelOption.modelSupportsThinking(id)
            )
        }
    }

    func streamMessage(
        apiKey: String,
        model: String,
        systemPrompt: String,
        messages: [ChatMessage],
        maxTokens: Int = 4096,
        enableThinking: Bool = false,
        onDelta: @escaping @MainActor (StreamDelta) -> Void
    ) async throws {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw AnthropicAPIError.missingAPIKey }
        guard let url = URL(string: "https://api.anthropic.com/v1/messages") else {
            throw AnthropicAPIError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "content-type")

        let formattedMessages = messages.compactMap { msg -> [String: Any]? in
            if msg.isError { return nil }
            var contentBlocks: [[String: Any]] = []

            for att in msg.attachments {
                switch att.kind {
                case .image:
                    contentBlocks.append([
                        "type": "image",
                        "source": [
                            "type": "base64",
                            "media_type": att.mimeType,
                            "data": att.data.base64EncodedString()
                        ]
                    ])
                case .textFile:
                    let textContent = String(data: att.data, encoding: .utf8) ?? "[Binary file: \(att.filename)]"
                    contentBlocks.append([
                        "type": "text",
                        "text": "<file name=\"\(att.filename)\">\n\(textContent)\n</file>"
                    ])
                }
            }

            let bodyText = msg.text.trimmingCharacters(in: .newlines)
            if !bodyText.isEmpty || contentBlocks.isEmpty {
                contentBlocks.append([
                    "type": "text",
                    "text": bodyText.isEmpty ? " " : bodyText
                ])
            }

            return [
                "role": msg.role.rawValue,
                "content": contentBlocks
            ]
        }

        var payload: [String: Any] = [
            "model": model,
            "messages": formattedMessages,
            "stream": true
        ]

        let trimmedSystem = systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSystem.isEmpty {
            payload["system"] = trimmedSystem
        }

        if enableThinking && ClaudeModelOption.modelSupportsThinking(model) {
            let budget = 2048
            payload["max_tokens"] = max(maxTokens, budget + 2048)
            payload["thinking"] = [
                "type": "enabled",
                "budget_tokens": budget
            ]
        } else {
            payload["max_tokens"] = maxTokens
        }

        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AnthropicAPIError.malformedStream("Unexpected response type.")
        }

        if !(200...299).contains(http.statusCode) {
            var errorBody = Data()
            for try await byte in bytes {
                errorBody.append(byte)
                if errorBody.count > 8192 { break }
            }
            let message = Self.extractAPIErrorMessage(from: errorBody)
            throw AnthropicAPIError.httpError(statusCode: http.statusCode, message: message)
        }

        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data: ") else { continue }
            let jsonString = String(line.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
            if jsonString == "[DONE]" || jsonString.isEmpty { continue }
            guard let data = jsonString.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = obj["type"] as? String else {
                continue
            }

            if type == "error", let errObj = obj["error"] as? [String: Any] {
                let msg = errObj["message"] as? String ?? "Unknown streaming error"
                throw AnthropicAPIError.httpError(statusCode: http.statusCode, message: msg)
            }

            if type == "content_block_delta", let delta = obj["delta"] as? [String: Any],
               let deltaType = delta["type"] as? String {
                if deltaType == "text_delta", let text = delta["text"] as? String {
                    await onDelta(.text(text))
                } else if deltaType == "thinking_delta", let thinking = delta["thinking"] as? String {
                    await onDelta(.thinking(thinking))
                }
            }
        }
    }

    private static func extractAPIErrorMessage(from data: Data) -> String {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let err = json["error"] as? [String: Any],
           let msg = err["message"] as? String {
            return msg
        }
        return String(data: data, encoding: .utf8) ?? "Request failed"
    }
}
