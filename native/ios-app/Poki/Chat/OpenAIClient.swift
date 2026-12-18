import Foundation
import PokiCore

/// OpenAI's Responses API over plain HTTPS with the owner's key. Fast non-reasoning models
/// (`gpt-6.1-terra`, `gpt-6-luna`, `gpt-5-nano`, `gpt-4o-mini`) run with `reasoning.effort = "none"`
/// and omit encrypted reasoning items, while reasoning models keep `effort = "low"`. Nothing is stored
/// at OpenAI (`store: false`), and a stable per-client `prompt_cache_key` enables prefix cache reuse.
@MainActor
final class OpenAIClient: ModelClient {
    struct RequestConfiguration: Equatable {
        let reasoningEffort: String
        let includeEncryptedReasoning: Bool
        let maxOutputTokens: Int
        let imageDetail: String
    }

    let key: String
    let model: String
    let sessionID: String
    private var input: [[String: Any]] = []
    private var historyGrants: [String: UInt64] = [:]

    static let endpoint = URL(string: "https://api.openai.com/v1/responses")!

    nonisolated static func requestConfiguration(for model: String) -> RequestConfiguration {
        if PiLoop.isFastNoThinkingOpenAIModel(model) {
            return RequestConfiguration(
                reasoningEffort: "none",
                includeEncryptedReasoning: false,
                maxOutputTokens: 4096,
                imageDetail: "auto"
            )
        }
        return RequestConfiguration(
            reasoningEffort: "low",
            includeEncryptedReasoning: true,
            maxOutputTokens: 16000,
            imageDetail: "auto"
        )
    }

    init(key: String, model: String, sessionID: String? = nil) {
        self.key = key
        self.model = model
        if let sessionID, !sessionID.isEmpty {
            self.sessionID = sessionID
        } else {
            self.sessionID = "poki-openai-\(UUID().uuidString.prefix(12).lowercased())"
        }
    }

    var signature: String { "openai/\(model)" }

    func say(_ text: String) { input.append(["role": "user", "content": text]) }

    func answer(_ call: ToolCall, _ result: PokiCore.ToolAnswer) {
        if call.name == "screen_history", !result.isError {
            historyGrants[call.id] = HistoryCapture.agentQueryRevision
        }
        var output: [[String: Any]] = [["type": "input_text", "text": result.text]]
        if let jpeg = result.jpeg {
            // One pixel per screen point: "auto" preserves full 1:1 coordinate fidelity on GPT-6.1
            // without forcing legacy high-detail overhead or "low"'s coordinate downscaling.
            let detail = Self.requestConfiguration(for: model).imageDetail
            output.append(["type": "input_image", "image_url": "data:image/jpeg;base64,\(jpeg.base64EncodedString())", "detail": detail])
        }
        input.append(["type": "function_call_output", "call_id": call.id, "output": output])
    }

    func forgetUnansweredQuestion() {
        if input.last?["role"] as? String == "user" { input.removeLast() }
    }

    func requestHeaders() -> [String: String] {
        [
            "authorization": "Bearer \(key)",
            "session-id": sessionID,
        ]
    }

    func requestBody(instructions: String, tools: [ToolSpec]) -> [String: Any] {
        let config = Self.requestConfiguration(for: model)
        var body: [String: Any] = [
            "model": model,
            "instructions": instructions,
            "input": input,
            // do's actions are free-form objects, which strict schemas do not allow.
            "tools": tools.map { ["type": "function", "name": $0.name, "description": $0.description, "parameters": $0.schema, "strict": false] },
            // The phone runs one request at a time.
            "parallel_tool_calls": false,
            "reasoning": ["effort": config.reasoningEffort],
            "max_output_tokens": config.maxOutputTokens,
            "prompt_cache_key": sessionID,
            "store": false,
        ]
        if config.includeEncryptedReasoning {
            body["include"] = ["reasoning.encrypted_content"]
        }
        return body
    }

    func next(instructions: String, tools: [ToolSpec]) async throws -> ModelTurn {
        let revision = HistoryCapture.agentQueryRevision
        input = input.map { entry in
            guard entry["type"] as? String == "function_call_output",
                  let id = entry["call_id"] as? String,
                  let original = historyGrants[id], original != revision else { return entry }
            var safe = entry
            safe["output"] = [["type": "input_text", "text": PokiCore.screenHistoryRevokedMessage]]
            return safe
        }
        let body = requestBody(instructions: instructions, tools: tools)
        let (status, json, data) = try await postJSON(Self.endpoint, headers: requestHeaders(), body: body, key: key, provider: "OpenAI")
        guard (200..<300).contains(status), let json else {
            let text = apiErrorText(json, data, key: key)
            let code = (json?["error"] as? [String: Any])?["code"] as? String
            let words: String = switch status {
            case 401: AppLocalization.text(LocalizedStringResource("OpenAI did not accept the key. Check it in Settings › Models."))
            case 403, 404: AppLocalization.text(LocalizedStringResource("This OpenAI key can’t use \(ModelKeys.selectedModelName)."))
            case 429 where code == "insufficient_quota": AppLocalization.text(LocalizedStringResource("This OpenAI key has no credit left. Check billing at platform.openai.com."))
            case 429: AppLocalization.text(LocalizedStringResource("OpenAI says the key has hit its rate limit. Try again in a minute."))
            default: AppLocalization.text(LocalizedStringResource("OpenAI answered \(status), \(text)"))
            }
            throw ModelFailure(errorDescription: words)
        }
        if json["status"] as? String == "failed" {
            let text = ((json["error"] as? [String: Any])?["message"] as? String) ?? ""
            throw ModelFailure(errorDescription: AppLocalization.text(LocalizedStringResource("OpenAI answered \(status), \(text)")))
        }
        let output = json["output"] as? [[String: Any]] ?? []
        input.append(contentsOf: output)
        var texts: [String] = []
        var refused = false
        for item in output where item["type"] as? String == "message" {
            for part in item["content"] as? [[String: Any]] ?? [] {
                if part["type"] as? String == "refusal" { refused = true }
                if part["type"] as? String == "output_text", let text = (part["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { texts.append(text) }
            }
        }
        let calls = output.filter { $0["type"] as? String == "function_call" }.map {
            ToolCall(id: $0["call_id"] as? String ?? "", name: $0["name"] as? String ?? "", arguments: $0["arguments"] as? String ?? "{}")
        }
        let reason = (json["incomplete_details"] as? [String: Any])?["reason"] as? String
        let ending: ModelTurn.Ending =
            json["status"] as? String == "incomplete" ? (reason == "content_filter" ? .refused : .cutOff)
            : refused ? .refused
            : calls.isEmpty ? .done : .tools
        return ModelTurn(texts: texts, calls: calls, ending: ending)
    }
}
