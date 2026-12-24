import Foundation

enum BailianVoiceFailure: LocalizedError, Equatable, Sendable {
    case invalidEndpoint
    case invalidWorkspaceID
    case missingAPIKey
    case unauthorized
    case rateLimited
    case serviceError(Int, String)
    case rejected(Int, String)
    case connection

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            AppLocalization.text(LocalizedStringResource("Poki could not connect to Alibaba Cloud Bailian Realtime."))
        case .invalidWorkspaceID:
            BailianASRError.invalidWorkspaceID.errorDescription
        case .missingAPIKey:
            AppLocalization.text(LocalizedStringResource("Add your Alibaba Cloud Bailian API key in Settings › Models before using Bailian Live Voice."))
        case .unauthorized:
            AppLocalization.text(LocalizedStringResource("Alibaba Cloud Bailian rejected your API key or workspace. Check the region, workspace ID, and key."))
        case .rateLimited:
            AppLocalization.text(LocalizedStringResource("Alibaba Cloud Bailian Realtime reached its quota or rate limit (429). Try again in a moment."))
        case .serviceError(let code, _):
            AppLocalization.text(LocalizedStringResource("Alibaba Cloud Bailian Realtime ran into a temporary server error (\(String(code))). Try again in a moment."))
        case .rejected(let code, let detail):
            code > 0
                ? AppLocalization.text(LocalizedStringResource("Bailian answered \(String(code)): \(detail)"))
                : AppLocalization.text(LocalizedStringResource("Bailian answered: \(detail)"))
        case .connection:
            AppLocalization.text(LocalizedStringResource("Poki could not connect to Alibaba Cloud Bailian Realtime."))
        }
    }

    static func redact(_ text: String, secret: String? = nil) -> String {
        var result = text
        if let secret {
            let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count >= 6 {
                result = result.replacingOccurrences(of: trimmed, with: "the API key")
            }
        }
        result = result.replacingOccurrences(
            of: #"(?i)\bBearer\s+\S+"#,
            with: "Bearer [redacted]",
            options: .regularExpression
        )
        return VoiceDirect.scrubSecrets(result)
    }
}

/// Strictly constructs and validates official Alibaba Cloud Bailian Realtime WebSocket endpoints.
enum BailianVoiceEndpoint {
    static let realtimePath = "/api-ws/v1/realtime"

    static func defaultHost(for region: BailianASRRegion) -> String {
        switch region {
        case .beijing: "dashscope.aliyuncs.com"
        case .singapore: "dashscope-intl.aliyuncs.com"
        }
    }

    static func url(region: BailianASRRegion, workspaceID: String?, model: String) throws -> URL {
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty else {
            throw BailianVoiceFailure.invalidEndpoint
        }

        let trimmedWorkspace = workspaceID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let expectedHost: String
        if !trimmedWorkspace.isEmpty {
            guard let normalized = BailianASREndpoint.normalizedWorkspaceID(trimmedWorkspace) else {
                throw BailianVoiceFailure.invalidWorkspaceID
            }
            expectedHost = "\(normalized).\(region.hostSuffix)"
        } else {
            expectedHost = defaultHost(for: region)
        }

        var components = URLComponents()
        components.scheme = "wss"
        components.host = expectedHost
        components.path = realtimePath
        components.queryItems = [URLQueryItem(name: "model", value: trimmedModel)]

        guard let url = components.url,
              let verified = URLComponents(url: url, resolvingAgainstBaseURL: false),
              verified.scheme == "wss",
              verified.user == nil,
              verified.password == nil,
              verified.port == nil,
              verified.fragment == nil,
              verified.path == realtimePath,
              verified.host?.lowercased() == expectedHost.lowercased(),
              verified.queryItems?.first(where: { $0.name == "model" })?.value == trimmedModel else {
            throw BailianVoiceFailure.invalidEndpoint
        }
        return url
    }
}

@MainActor
final class BailianVoiceAdapter: VoiceSocketAdapter {
    nonisolated static let defaultModel = "qwen3-omni-flash-realtime"
    nonisolated static let fallbackModel = "qwen-omni-turbo-realtime"

    private(set) var model: String
    private(set) var region: BailianASRRegion
    private(set) var workspaceID: String?
    private(set) var instructions: String
    private(set) var tools: [[String: Any]]
    private(set) var voice: LiveVoiceOption
    private let endpointOverride: URL?

    private var activeResponseID: String?
    private var outputTranscript = ""
    private var emittedTranscriptForResponse = false
    private var emittedCallIDs: Set<String> = []
    private var nextEventSequence = 0

    init(
        model: String = BailianVoiceAdapter.defaultModel,
        region: BailianASRRegion = .beijing,
        workspaceID: String? = nil,
        instructions: String = "",
        tools: [[String: Any]] = [],
        voice: LiveVoiceOption = .cherry,
        endpointURL: URL? = nil
    ) {
        self.model = model
        self.region = region
        let trimmedWorkspace = workspaceID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.workspaceID = trimmedWorkspace.isEmpty ? nil : trimmedWorkspace
        self.instructions = instructions
        self.tools = tools
        self.voice = VoiceCatalog.resolve(voice.rawValue, for: .bailian)
        self.endpointOverride = endpointURL
    }

    func configure(
        model: String,
        region: BailianASRRegion,
        workspaceID: String?,
        voice: LiveVoiceOption,
        instructions: String,
        tools: [[String: Any]]
    ) {
        self.model = model
        self.region = region
        let trimmedWorkspace = workspaceID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.workspaceID = trimmedWorkspace.isEmpty ? nil : trimmedWorkspace
        self.voice = VoiceCatalog.resolve(voice.rawValue, for: .bailian)
        self.instructions = instructions
        self.tools = tools
    }

    func makeRequest(secret: String) throws -> URLRequest {
        let trimmedSecret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSecret.isEmpty else {
            throw BailianVoiceFailure.missingAPIKey
        }
        let url: URL
        if let endpointOverride {
            url = endpointOverride
        } else {
            url = try BailianVoiceEndpoint.url(region: region, workspaceID: workspaceID, model: model)
        }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("Bearer \(trimmedSecret)", forHTTPHeaderField: "Authorization")
        if let workspaceID, !workspaceID.isEmpty,
           let normalized = BailianASREndpoint.normalizedWorkspaceID(workspaceID) {
            request.setValue(normalized, forHTTPHeaderField: "X-DashScope-WorkSpace")
        }
        return request
    }

    /// Converts OpenAI Realtime flat function tools to Bailian's nested `{type: "function", function: {...}}` shape.
    static func convertTools(_ rawTools: [[String: Any]]) -> [[String: Any]] {
        rawTools.compactMap { tool in
            guard (tool["type"] as? String) == "function" else { return nil }
            if let nested = tool["function"] as? [String: Any],
               let name = nested["name"] as? String, !name.isEmpty {
                return ["type": "function", "function": nested]
            }
            guard let name = tool["name"] as? String, !name.isEmpty else { return nil }
            var function: [String: Any] = ["name": name]
            if let description = tool["description"] as? String {
                function["description"] = description
            }
            if let parameters = tool["parameters"] as? [String: Any] {
                function["parameters"] = parameters
            }
            return ["type": "function", "function": function]
        }
    }

    func sessionUpdatePayload() -> [String: Any] {
        let resolvedVoice = VoiceCatalog.resolve(voice.rawValue, for: .bailian)
        var session: [String: Any] = [
            "modalities": ["text", "audio"],
            "voice": resolvedVoice.apiName,
            "input_audio_format": "pcm",
            "output_audio_format": "pcm",
            "turn_detection": [
                "type": "server_vad",
                "threshold": 0.5,
                "silence_duration_ms": 800,
            ],
        ]
        if !instructions.isEmpty {
            session["instructions"] = instructions
        }
        let convertedTools = Self.convertTools(tools)
        if !convertedTools.isEmpty {
            // Note: Bailian does not allow `tools` and `enable_search` together.
            session["tools"] = convertedTools
        }
        return [
            "event_id": nextEventID(),
            "type": "session.update",
            "session": session,
        ]
    }

    func handshake(send: (String) async throws -> Void,
                   receive: () async throws -> [String: Any]) async throws {
        // 1. Wait for server-initiated session.created
        while true {
            let message = try await receive()
            let type = message["type"] as? String ?? ""
            if type == "session.created" {
                break
            }
            if type == "error" {
                throw Self.classifyServerError(message)
            }
        }

        // 2. Send session.update with voice, instructions, PCM formats, VAD, and nested tools
        let payload = try JSONSerialization.data(withJSONObject: sessionUpdatePayload())
        try await send(String(decoding: payload, as: UTF8.self))

        // 3. Wait for session.updated acknowledgment
        while true {
            let message = try await receive()
            let type = message["type"] as? String ?? ""
            if type == "session.updated" {
                return
            }
            if type == "error" {
                throw Self.classifyServerError(message)
            }
        }
    }

    func encodeMicrophonePCM(_ pcm16LE: Data) -> [String: Any]? {
        [
            "event_id": nextEventID(),
            "type": "input_audio_buffer.append",
            "audio": pcm16LE.base64EncodedString(),
        ]
    }

    func translateClientEvent(_ event: [String: Any], controls: VoiceSocketControls) -> [[String: Any]] {
        guard let type = event["type"] as? String else { return [] }
        switch type {
        case "output_audio_buffer.clear":
            controls.clearPlayback()
            return []

        case "response.cancel":
            controls.clearPlayback()
            resetOutputTurn()
            return [[
                "event_id": nextEventID(),
                "type": "response.cancel",
            ]]

        case "response.create":
            return [withEventID(event)]

        case "session.update":
            var updated = withEventID(event)
            if var session = updated["session"] as? [String: Any] {
                if let rawTools = session["tools"] as? [[String: Any]] {
                    let converted = Self.convertTools(rawTools)
                    if converted.isEmpty {
                        session.removeValue(forKey: "tools")
                    } else {
                        session["tools"] = converted
                        session.removeValue(forKey: "enable_search")
                    }
                }
                updated["session"] = session
            }
            return [updated]

        case "conversation.item.create":
            guard let item = event["item"] as? [String: Any] else { return [] }
            if let imageFrames = extractImageFrames(from: item), !imageFrames.isEmpty {
                var frames = imageFrames.map { base64 -> [String: Any] in
                    [
                        "event_id": nextEventID(),
                        "type": "input_image_buffer.append",
                        "image": base64,
                    ]
                }
                if item["type"] as? String == "function_call_output" {
                    frames.insert(withEventID(event), at: 0)
                }
                return frames
            }
            return [withEventID(event)]

        default:
            return []
        }
    }

    func translateServerMessage(_ message: [String: Any], controls: VoiceSocketControls) {
        guard let type = message["type"] as? String else { return }

        switch type {
        case "session.created", "session.updated":
            return

        case "response.audio.delta", "response.output_audio.delta":
            guard let base64 = message["delta"] as? String,
                  let pcm = Data(base64Encoded: base64),
                  !pcm.isEmpty else { return }
            controls.playPCM16LE(pcm)

        case "input_audio_buffer.speech_started":
            controls.clearPlayback()
            resetOutputTurn()
            controls.emitEvent(["type": "input_audio_buffer.speech_started"])

        case "input_audio_buffer.speech_stopped":
            controls.emitEvent(["type": "input_audio_buffer.speech_stopped"])
            controls.emitEvent(["type": "conversation.item.added", "item": ["role": "user"]])

        case "conversation.item.input_audio_transcription.completed":
            controls.emitEvent(message)

        case "conversation.item.input_audio_transcription.delta",
             "conversation.item.input_audio_transcription.failed":
            controls.emitEvent(message)

        case "response.created":
            let response = message["response"] as? [String: Any] ?? [:]
            activeResponseID = (response["id"] as? String) ?? nextEventID()
            outputTranscript = ""
            emittedTranscriptForResponse = false
            controls.emitEvent([
                "type": "response.created",
                "response": response.isEmpty ? ["id": activeResponseID ?? ""] : response,
            ])

        case "response.audio_transcript.delta",
             "response.output_audio_transcript.delta",
             "response.text.delta":
            if let delta = message["delta"] as? String {
                outputTranscript += delta
            }

        case "response.audio_transcript.done",
             "response.output_audio_transcript.done":
            let transcript = (message["transcript"] as? String) ?? outputTranscript
            emitOutputTranscriptOnce(transcript, controls: controls)

        case "response.function_call_arguments.done":
            guard let callID = message["call_id"] as? String, !callID.isEmpty,
                  let name = message["name"] as? String, !name.isEmpty,
                  emittedCallIDs.insert(callID).inserted else { return }
            let arguments = message["arguments"] as? String ?? "{}"
            controls.emitEvent([
                "type": "response.output_item.done",
                "response_id": activeResponseID ?? (message["response_id"] as? String ?? ""),
                "item": [
                    "type": "function_call",
                    "call_id": callID,
                    "name": name,
                    "arguments": arguments,
                ],
            ])

        case "response.output_item.done":
            guard let item = message["item"] as? [String: Any],
                  item["type"] as? String == "function_call",
                  let callID = item["call_id"] as? String, !callID.isEmpty,
                  emittedCallIDs.insert(callID).inserted else { return }
            var forwarded = message
            if forwarded["response_id"] == nil, let activeResponseID {
                forwarded["response_id"] = activeResponseID
            }
            controls.emitEvent(forwarded)

        case "response.done":
            emitOutputTranscriptOnce(outputTranscript, controls: controls)
            var response = message["response"] as? [String: Any] ?? [:]
            if response["id"] == nil, let activeResponseID {
                response["id"] = activeResponseID
            }
            controls.emitEvent([
                "type": "response.done",
                "response": response,
            ])
            resetOutputTurn()

        case "error":
            let mapped = Self.classifyServerError(message)
            controls.emitEvent([
                "type": "error",
                "error": ["message": mapped.localizedDescription],
            ])

        default:
            return
        }
    }

    func mapConnectionError(_ error: Error, httpStatus: Int, closeCode: Int, closeReason: String, secret: String?) -> Error {
        if let known = error as? BailianVoiceFailure { return known }
        return Self.classifyFailure(
            httpStatus: httpStatus,
            closeCode: closeCode,
            reason: closeReason,
            fallbackError: error,
            secret: secret
        )
    }

    private static func classifyServerError(_ message: [String: Any]) -> Error {
        let error = message["error"] as? [String: Any] ?? [:]
        let code = error["code"] as? Int ?? 0
        let rawCode = (error["code"] as? String)?.lowercased() ?? ""
        let rawMessage = error["message"] as? String ?? "Bailian Realtime error"
        if rawCode.contains("invalid_api_key") || rawCode.contains("unauthorized") {
            return BailianVoiceFailure.unauthorized
        }
        if rawCode.contains("throttl") || rawCode.contains("rate_limit") || rawCode.contains("quota") {
            return BailianVoiceFailure.rateLimited
        }
        return classifyFailure(httpStatus: code, closeCode: 0, reason: rawMessage, fallbackError: nil, secret: nil)
    }

    static func classifyFailure(
        httpStatus: Int,
        closeCode: Int,
        reason: String,
        fallbackError: Error?,
        secret: String?
    ) -> Error {
        let redacted = BailianVoiceFailure.redact(reason, secret: secret)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = redacted.lowercased()

        let quotaKeywords = ["quota", "rate limit", "rate_limit", "throttl", "too many requests"]
        let authKeywords = ["invalid api key", "invalid_api_key", "unauthorized", "authentication", "forbidden", "access denied"]

        if httpStatus == 429 || quotaKeywords.contains(where: lower.contains) {
            return BailianVoiceFailure.rateLimited
        }
        if httpStatus == 401 || httpStatus == 403 || authKeywords.contains(where: lower.contains) {
            return BailianVoiceFailure.unauthorized
        }
        if closeCode == 1011 || (500..<600).contains(httpStatus) {
            let code = closeCode == 1011 ? 1011 : httpStatus
            return BailianVoiceFailure.serviceError(code, redacted)
        }
        if !redacted.isEmpty {
            return BailianVoiceFailure.rejected(closeCode > 0 ? closeCode : httpStatus, redacted)
        }
        if httpStatus >= 400 {
            let fallbackText = fallbackError.map { BailianVoiceFailure.redact($0.localizedDescription, secret: secret) } ?? ""
            return BailianVoiceFailure.rejected(httpStatus, fallbackText)
        }
        return BailianVoiceFailure.connection
    }

    private func emitOutputTranscriptOnce(_ text: String, controls: VoiceSocketControls) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !emittedTranscriptForResponse, !trimmed.isEmpty else { return }
        emittedTranscriptForResponse = true
        controls.emitEvent([
            "type": "response.output_audio_transcript.done",
            "transcript": trimmed,
        ])
    }

    private func resetOutputTurn() {
        activeResponseID = nil
        outputTranscript = ""
        emittedTranscriptForResponse = false
    }

    private func withEventID(_ event: [String: Any]) -> [String: Any] {
        var copy = event
        if copy["event_id"] == nil {
            copy["event_id"] = nextEventID()
        }
        return copy
    }

    private func nextEventID() -> String {
        nextEventSequence += 1
        return "bailian_evt_\(nextEventSequence)"
    }

    private func extractImageFrames(from item: [String: Any]) -> [String]? {
        guard let content = item["content"] as? [[String: Any]] else { return nil }
        let frames: [String] = content.compactMap { part in
            let partType = part["type"] as? String
            guard partType == "input_image" || partType == "image_url" else { return nil }
            let rawURL: String?
            if let str = part["image_url"] as? String {
                rawURL = str
            } else if let obj = part["image_url"] as? [String: Any] {
                rawURL = obj["url"] as? String
            } else {
                rawURL = nil
            }
            guard let rawURL else { return nil }
            if let range = rawURL.range(of: ";base64,") {
                return String(rawURL[range.upperBound...])
            }
            return nil
        }
        return frames.isEmpty ? nil : frames
    }
}
