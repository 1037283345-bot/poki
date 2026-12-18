import Foundation

/// Supported Alibaba Cloud Model Studio (Bailian) regions for `qwen-audio-3.1-asr-flash-streaming`.
/// Each region has its own workspace endpoint and API key; keys cannot be reused across regions.
enum BailianASRRegion: String, CaseIterable, Identifiable, Hashable, Sendable {
    case beijing = "cn-beijing"
    case singapore = "ap-southeast-1"

    var id: String { rawValue }

    var hostSuffix: String {
        "\(rawValue).maas.aliyuncs.com"
    }

    var displayName: String {
        switch self {
        case .beijing:
            AppLocalization.text(LocalizedStringResource("China (Beijing)"))
        case .singapore:
            AppLocalization.text(LocalizedStringResource("Singapore"))
        }
    }
}

enum BailianASRError: LocalizedError, Equatable, Sendable {
    case missingAPIKey
    case invalidWorkspaceID
    case invalidEndpoint
    case unauthorized(statusCode: Int?)
    case protocolMismatch(String)
    case taskStartTimedOut
    case connectionClosedBeforeStart
    case upstream(code: String?, message: String)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            AppLocalization.text(LocalizedStringResource("Add your Alibaba Cloud Model Studio API key before using Bailian real-time transcription."))
        case .invalidWorkspaceID:
            AppLocalization.text(LocalizedStringResource("Enter a valid Alibaba Cloud Model Studio workspace ID (letters, numbers, and hyphens only)."))
        case .invalidEndpoint:
            AppLocalization.text(LocalizedStringResource("The Alibaba Cloud Model Studio transcription address is invalid."))
        case .unauthorized(let statusCode):
            if let statusCode {
                AppLocalization.text(LocalizedStringResource("Alibaba Cloud Model Studio rejected your API key or workspace (\(String(statusCode))). Check the region, workspace ID, and key."))
            } else {
                AppLocalization.text(LocalizedStringResource("Alibaba Cloud Model Studio rejected your API key or workspace. Check the region, workspace ID, and key."))
            }
        case .protocolMismatch(let detail):
            AppLocalization.text(LocalizedStringResource("Unexpected transcription protocol event from Bailian: \(detail)"))
        case .taskStartTimedOut:
            AppLocalization.text(LocalizedStringResource("Alibaba Cloud Model Studio did not start the transcription task in time."))
        case .connectionClosedBeforeStart:
            AppLocalization.text(LocalizedStringResource("Alibaba Cloud Model Studio closed the connection before starting transcription."))
        case .upstream(let code, let message):
            if let code, !code.isEmpty {
                AppLocalization.text(LocalizedStringResource("Alibaba Cloud Model Studio error (\(code)): \(message)"))
            } else {
                message
            }
        }
    }

    static func redact(_ text: String, secret: String? = nil) -> String {
        var sanitized = text
        if let secret {
            let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                sanitized = sanitized.replacingOccurrences(of: trimmed, with: "[redacted]")
            }
        }
        sanitized = sanitized.replacingOccurrences(
            of: #"(?i)\bBearer\s+\S+"#,
            with: "Bearer [redacted]",
            options: .regularExpression
        )
        sanitized = VoiceDirect.scrubSecrets(sanitized)
        return sanitized
    }
}

/// Strictly constructs and validates official Bailian workspace-scoped WebSocket endpoints so
/// credentials can never be transmitted to an arbitrary or unofficial host.
enum BailianASREndpoint {
    static let inferencePath = "/api-ws/v1/inference"
    private static let reservedNonWebSocketLabels: Set<String> = [
        "trial",
        "token-plan",
        "coding",
    ]

    /// Validates a single DNS label workspace identifier (for example `llm-abc123`).
    /// Rejects dots, slashes, `@`, whitespace, control characters, and reserved non-WS subdomains.
    static func normalizedWorkspaceID(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 63 else { return nil }
        guard let first = trimmed.unicodeScalars.first,
              let last = trimmed.unicodeScalars.last,
              isASCIIAlphanumeric(first),
              isASCIIAlphanumeric(last) else {
            return nil
        }
        for scalar in trimmed.unicodeScalars {
            guard isASCIIAlphanumeric(scalar) || scalar == "-" else { return nil }
        }
        let lowercased = trimmed.lowercased()
        guard !reservedNonWebSocketLabels.contains(lowercased) else { return nil }
        return trimmed
    }

    static func url(region: BailianASRRegion, workspaceID: String) throws -> URL {
        guard let normalized = normalizedWorkspaceID(workspaceID) else {
            throw BailianASRError.invalidWorkspaceID
        }
        let expectedHost = "\(normalized).\(region.hostSuffix)"
        var components = URLComponents()
        components.scheme = "wss"
        components.host = expectedHost
        components.path = inferencePath

        guard let url = components.url,
              let verified = URLComponents(url: url, resolvingAgainstBaseURL: false),
              verified.scheme == "wss",
              verified.user == nil,
              verified.password == nil,
              verified.port == nil,
              verified.query == nil,
              verified.fragment == nil,
              verified.path == inferencePath,
              verified.host?.lowercased() == expectedHost.lowercased(),
              verified.host?.lowercased().hasSuffix(".\(region.hostSuffix)") == true else {
            throw BailianASRError.invalidEndpoint
        }
        return url
    }

    private static func isASCIIAlphanumeric(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A:
            return true
        default:
            return false
        }
    }
}

struct BailianASRConfiguration: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    static let defaultModel = "qwen-audio-3.1-asr-flash-streaming"
    static let defaultSampleRate: Double = 16_000
    static let defaultVADModel = "near_meeting_16k"
    static let defaultMaxSentenceSilenceMs = 500
    static let minSentenceSilenceMs = 200
    static let maxSentenceSilenceMs = 6_000
    static let maxLanguageHints = 4

    let apiKey: String
    let region: BailianASRRegion
    let workspaceID: String
    let model: String
    let sampleRate: Double
    let vadModel: String
    let maxSentenceSilenceMs: Int
    let heartbeat: Bool
    let languageHints: [String]

    init(
        apiKey: String,
        region: BailianASRRegion = .beijing,
        workspaceID: String,
        model: String = BailianASRConfiguration.defaultModel,
        sampleRate: Double = BailianASRConfiguration.defaultSampleRate,
        vadModel: String = BailianASRConfiguration.defaultVADModel,
        maxSentenceSilenceMs: Int = BailianASRConfiguration.defaultMaxSentenceSilenceMs,
        heartbeat: Bool = true,
        languageHints: [String] = []
    ) {
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.region = region
        self.workspaceID = workspaceID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = trimmedModel.isEmpty ? Self.defaultModel : trimmedModel
        self.sampleRate = sampleRate
        self.vadModel = vadModel.trimmingCharacters(in: .whitespacesAndNewlines)
        self.maxSentenceSilenceMs = min(
            Self.maxSentenceSilenceMs,
            max(Self.minSentenceSilenceMs, maxSentenceSilenceMs)
        )
        self.heartbeat = heartbeat
        var seen = Set<String>()
        self.languageHints = Array(
            languageHints
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty && seen.insert($0).inserted }
                .prefix(Self.maxLanguageHints)
        )
    }

    var description: String {
        "BailianASRConfiguration(region: \(region.rawValue), workspaceID: \(workspaceID), model: \(model), sampleRate: \(Int(sampleRate)), apiKey: [redacted])"
    }

    var debugDescription: String { description }
}

/// Wire-protocol encoder for Alibaba Cloud Model Studio `Qwen-Audio-ASR-Streaming` WebSocket API
/// (`run-task`, binary PCM frames, `finish-task`). Intentionally separate from the incompatible
/// `qwen3-asr-flash-realtime` JSON/Base64 protocol.
enum BailianASRProtocol {
    static let userAgent = "Poki-iOS/FastVoice"

    static func makeWebSocketRequest(
        configuration: BailianASRConfiguration,
        timeoutInterval: TimeInterval = 15
    ) throws -> URLRequest {
        let key = configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw BailianASRError.missingAPIKey }
        let url = try BailianASREndpoint.url(
            region: configuration.region,
            workspaceID: configuration.workspaceID
        )
        var request = URLRequest(url: url, timeoutInterval: timeoutInterval)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue(userAgent, forHTTPHeaderField: "user-agent")
        return request
    }

    static func makeRunTaskJSON(
        taskID: String,
        configuration: BailianASRConfiguration
    ) throws -> String {
        var parameters: [String: Any] = [
            "format": "pcm",
            "sample_rate": Int(configuration.sampleRate),
            "max_sentence_silence": configuration.maxSentenceSilenceMs,
            "heartbeat": configuration.heartbeat,
        ]
        if !configuration.vadModel.isEmpty {
            parameters["vad_model"] = configuration.vadModel
        }
        if !configuration.languageHints.isEmpty {
            parameters["language_hints"] = configuration.languageHints
        }
        let body: [String: Any] = [
            "header": [
                "action": "run-task",
                "task_id": taskID,
                "streaming": "duplex",
            ],
            "payload": [
                "task_group": "audio",
                "task": "asr",
                "function": "recognition",
                "model": configuration.model,
                "parameters": parameters,
                "input": [String: Any](),
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    static func makeFinishTaskJSON(taskID: String) throws -> String {
        let body: [String: Any] = [
            "header": [
                "action": "finish-task",
                "task_id": taskID,
                "streaming": "duplex",
            ],
            "payload": [
                "input": [String: Any](),
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }
}

/// Pure, deterministic state machine for `Qwen-Audio-ASR-Streaming` server events:
/// `task-started`, `result-generated`, `task-finished`, and `task-failed`.
///
/// Enforces the official contract:
/// - Reads recognition text exclusively from `payload.output.sentence.text` (ignoring `payload.output.text`
///   and the compatibility duplicate `payload.output.output`).
/// - Skips heartbeat packets (`sentence.heartbeat == true`).
/// - Never appends `sentence.stash.text` into the finalized utterance.
/// - Never treats `words[].fixed` as sentence completion; only `sentence.sentence_end == true` finalizes.
/// - Emits at most one non-empty `finalText` per session.
/// - Explicitly rejects `qwen3-asr-flash-realtime` top-level `type` events instead of silently mixing protocols.
struct BailianASRStreamParser: Sendable {
    struct Update: Equatable, Sendable {
        let taskStarted: Bool
        let partial: String?
        let finalText: String?
        let taskFinished: Bool
        let failure: BailianASRError?

        static let empty = Update(
            taskStarted: false,
            partial: nil,
            finalText: nil,
            taskFinished: false,
            failure: nil
        )
    }

    private static let incompatibleRealtimePrefixes = [
        "session.",
        "input_audio_buffer.",
        "conversation.item.",
        "response.",
    ]

    let expectedTaskID: String
    private(set) var hasStarted = false
    private(set) var emittedFinal = false
    private(set) var hasFinished = false
    private var lastPartialText = ""

    init(expectedTaskID: String) {
        self.expectedTaskID = expectedTaskID
    }

    mutating func consume(jsonText: String, secretToRedact: String? = nil) -> Update {
        guard let data = jsonText.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .empty
        }

        // Detect and reject incompatible qwen3-asr-flash-realtime / OpenAI Realtime JSON events.
        guard let header = object["header"] as? [String: Any],
              let event = header["event"] as? String else {
            if let realtimeType = object["type"] as? String,
               Self.isIncompatibleRealtimeEventType(realtimeType) {
                return Update(
                    taskStarted: false,
                    partial: nil,
                    finalText: nil,
                    taskFinished: false,
                    failure: .protocolMismatch(BailianASRError.redact(realtimeType, secret: secretToRedact))
                )
            }
            return .empty
        }

        if let taskID = header["task_id"] as? String,
           !taskID.isEmpty,
           taskID != expectedTaskID {
            return .empty
        }

        switch event {
        case "task-started":
            hasStarted = true
            return Update(
                taskStarted: true,
                partial: nil,
                finalText: nil,
                taskFinished: false,
                failure: nil
            )

        case "result-generated":
            guard !emittedFinal else { return .empty }
            guard let payload = object["payload"] as? [String: Any],
                  let output = payload["output"] as? [String: Any],
                  let sentence = output["sentence"] as? [String: Any] else {
                return .empty
            }
            if sentence["heartbeat"] as? Bool == true {
                return .empty
            }
            let rawText = sentence["text"] as? String ?? ""
            let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            let isSentenceEnd = sentence["sentence_end"] as? Bool ?? false

            if isSentenceEnd {
                guard !trimmed.isEmpty else { return .empty }
                emittedFinal = true
                lastPartialText = trimmed
                return Update(
                    taskStarted: false,
                    partial: nil,
                    finalText: trimmed,
                    taskFinished: false,
                    failure: nil
                )
            }

            guard !trimmed.isEmpty, trimmed != lastPartialText else {
                return .empty
            }
            lastPartialText = trimmed
            return Update(
                taskStarted: false,
                partial: trimmed,
                finalText: nil,
                taskFinished: false,
                failure: nil
            )

        case "task-finished":
            hasFinished = true
            return Update(
                taskStarted: false,
                partial: nil,
                finalText: nil,
                taskFinished: true,
                failure: nil
            )

        case "task-failed":
            let code = (header["error_code"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawMessage = (header["error_message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallback = (code?.isEmpty == false) ? code! : "task-failed"
            let message = BailianASRError.redact(
                (rawMessage?.isEmpty == false) ? rawMessage! : fallback,
                secret: secretToRedact
            )
            return Update(
                taskStarted: false,
                partial: nil,
                finalText: nil,
                taskFinished: false,
                failure: .upstream(code: (code?.isEmpty == false) ? code : nil, message: message)
            )

        case "error":
            let payload = object["payload"] as? [String: Any]
            let rawMessage = (payload?["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let message = BailianASRError.redact(
                (rawMessage?.isEmpty == false) ? rawMessage! : "error",
                secret: secretToRedact
            )
            return Update(
                taskStarted: false,
                partial: nil,
                finalText: nil,
                taskFinished: false,
                failure: .upstream(code: nil, message: message)
            )

        default:
            return .empty
        }
    }

    private static func isIncompatibleRealtimeEventType(_ type: String) -> Bool {
        let lower = type.lowercased()
        if lower == "error" { return true }
        return incompatibleRealtimePrefixes.contains { lower.hasPrefix($0) }
    }
}

enum BailianWebSocketFrame: Equatable, Sendable {
    case string(String)
    case data(Data)
}

@MainActor
protocol BailianWebSocketTransport: AnyObject {
    var lastHTTPStatusCode: Int? { get }
    func connect(request: URLRequest) async throws
    func sendText(_ text: String) async throws
    func sendData(_ data: Data) async throws
    func receive() async throws -> BailianWebSocketFrame
    func close()
}

extension BailianWebSocketTransport {
    var lastHTTPStatusCode: Int? { nil }
}

/// Production WebSocket transport for Bailian ASR.
/// Refuses every HTTP redirect so `Authorization: Bearer` credentials can never be forwarded to a
/// non-official host, and records handshake HTTP status codes (401/403) for actionable error mapping.
@MainActor
final class URLSessionBailianWebSocketTransport: BailianWebSocketTransport {
    private final class Delegate: NSObject, URLSessionTaskDelegate, URLSessionWebSocketDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var storedStatusCode: Int?
        private var storedRedirectRejected = false

        var httpStatusCode: Int? {
            lock.withLock { storedStatusCode }
        }

        var didRejectRedirect: Bool {
            lock.withLock { storedRedirectRejected }
        }

        func reset() {
            lock.withLock {
                storedStatusCode = nil
                storedRedirectRejected = false
            }
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            lock.withLock {
                storedStatusCode = response.statusCode
                storedRedirectRejected = true
            }
            // Credentials ride on the upgrade request; never follow redirects to another host.
            completionHandler(nil)
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didCompleteWithError error: Error?
        ) {
            if let http = task.response as? HTTPURLResponse {
                lock.withLock {
                    storedStatusCode = http.statusCode
                }
            }
        }
    }

    private let delegate = Delegate()
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?

    var lastHTTPStatusCode: Int? {
        if let http = task?.response as? HTTPURLResponse {
            return http.statusCode
        }
        return delegate.httpStatusCode
    }

    var didRejectRedirect: Bool {
        delegate.didRejectRedirect
    }

    func connect(request: URLRequest) async throws {
        close()
        delegate.reset()
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        let task = session.webSocketTask(with: request)
        self.session = session
        self.task = task
        task.resume()
    }

    func sendText(_ text: String) async throws {
        guard let task else { throw URLError(.cancelled) }
        try await task.send(.string(text))
    }

    func sendData(_ data: Data) async throws {
        guard let task else { throw URLError(.cancelled) }
        try await task.send(.data(data))
    }

    func receive() async throws -> BailianWebSocketFrame {
        guard let task else { throw URLError(.cancelled) }
        let message = try await task.receive()
        switch message {
        case .string(let text):
            return .string(text)
        case .data(let data):
            return .data(data)
        @unknown default:
            return .string("")
        }
    }

    func close() {
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        session?.finishTasksAndInvalidate()
        session = nil
    }
}

/// Real-time speech-to-text adapter for Alibaba Cloud Model Studio `qwen-audio-3.1-asr-flash-streaming`.
///
/// Reuses 16 kHz mono Int16LE PCM frames without opening a microphone, buffers audio up to 5 seconds
/// until `task-started` arrives, transmits audio strictly as binary WebSocket frames, emits partial
/// updates for preview only, emits at most one sentence `final`, and discards every late event after
/// cancellation or completion.
@MainActor
final class BailianStreamingTranscriber: FastVoiceTranscriptionSession {
    /// Bounded 5-second PCM buffer while waiting for WebSocket handshake + `task-started`
    /// (16 kHz * 2 bytes/sample * 5 seconds = 160,000 bytes).
    static let maxPreStartBufferedBytes = Int(BailianASRConfiguration.defaultSampleRate) * MemoryLayout<Int16>.size * 5
    static let defaultTaskStartTimeout: Duration = .seconds(10)

    let providerKey: FastVoiceTranscriptionProviderKey = .bailian
    let configuration: BailianASRConfiguration
    let taskID: String

    private let transportFactory: @MainActor () -> BailianWebSocketTransport
    private let taskStartTimeout: Duration
    private let sleep: @Sendable (Duration) async throws -> Void

    private var transport: BailianWebSocketTransport?
    private var parser: BailianASRStreamParser
    private var onPartial: (@MainActor (String) -> Void)?
    private var onFinal: (@MainActor (String) -> Void)?
    private var onError: (@MainActor (Error) -> Void)?

    private enum OutboundItem {
        case pcm(Data)
        case finishTask
    }

    private var started = false
    private var taskStarted = false
    private var finishRequested = false
    private var sentFinishTask = false
    private var emittedFinal = false
    private var terminated = false
    private var cancelled = false

    private var preStartBuffer: [Data] = []
    private var preStartBufferedBytes = 0
    private var outboundContinuation: AsyncStream<OutboundItem>.Continuation?
    private var writerTask: Task<Void, Never>?
    private var readerTask: Task<Void, Never>?
    private var startTimeoutTask: Task<Void, Never>?

    init(
        configuration: BailianASRConfiguration,
        taskID: String = UUID().uuidString.lowercased(),
        taskStartTimeout: Duration = BailianStreamingTranscriber.defaultTaskStartTimeout,
        transportFactory: @escaping @MainActor () -> BailianWebSocketTransport = {
            URLSessionBailianWebSocketTransport()
        },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.configuration = configuration
        self.taskID = taskID
        self.parser = BailianASRStreamParser(expectedTaskID: taskID)
        self.taskStartTimeout = taskStartTimeout
        self.transportFactory = transportFactory
        self.sleep = sleep
    }

    func start(
        onPartial: @escaping @MainActor (String) -> Void,
        onFinal: @escaping @MainActor (String) -> Void,
        onError: @escaping @MainActor (Error) -> Void
    ) async throws {
        guard !started, !cancelled, !terminated else { return }
        started = true
        self.onPartial = onPartial
        self.onFinal = onFinal
        self.onError = onError

        let request = try BailianASRProtocol.makeWebSocketRequest(configuration: configuration)
        let runTaskJSON = try BailianASRProtocol.makeRunTaskJSON(
            taskID: taskID,
            configuration: configuration
        )

        let transport = transportFactory()
        self.transport = transport

        do {
            try await transport.connect(request: request)
            guard !cancelled, !terminated else {
                teardownWithoutCallbacks()
                return
            }
            try await transport.sendText(runTaskJSON)
            guard !cancelled, !terminated else {
                teardownWithoutCallbacks()
                return
            }
        } catch {
            let mapped = mapTransportError(error, transport: transport)
            terminated = true
            teardownWithoutCallbacks()
            throw mapped
        }

        armTaskStartTimeout()
        startReaderLoop(transport: transport)
    }

    func append(_ pcm16LE: Data) {
        guard !cancelled, !terminated, !emittedFinal, !finishRequested, !pcm16LE.isEmpty else { return }
        if taskStarted, let outboundContinuation {
            outboundContinuation.yield(.pcm(pcm16LE))
        } else {
            bufferPreStartPCM(pcm16LE)
        }
    }

    func finish() {
        guard !cancelled, !terminated, !emittedFinal, !finishRequested else { return }
        finishRequested = true
        if taskStarted, let outboundContinuation {
            outboundContinuation.yield(.finishTask)
        }
    }

    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        terminated = true
        teardownWithoutCallbacks()
    }

    // MARK: - Protocol Lifecycle

    private func armTaskStartTimeout() {
        startTimeoutTask?.cancel()
        startTimeoutTask = Task { @MainActor [weak self, sleep, taskStartTimeout] in
            do {
                try await sleep(taskStartTimeout)
            } catch {
                return
            }
            guard let self, !Task.isCancelled, !self.cancelled, !self.taskStarted, !self.emittedFinal else {
                return
            }
            self.failSession(with: BailianASRError.taskStartTimedOut)
        }
    }

    private func startReaderLoop(transport: BailianWebSocketTransport) {
        readerTask = Task { @MainActor [weak self, transport] in
            while let self, !self.cancelled, !self.terminated, !self.emittedFinal {
                do {
                    let frame = try await transport.receive()
                    guard !self.cancelled, !self.terminated, !self.emittedFinal else { break }
                    let text: String
                    switch frame {
                    case .string(let value):
                        text = value
                    case .data(let data):
                        text = String(decoding: data, as: UTF8.self)
                    }
                    self.handleServerMessage(text)
                } catch {
                    guard !self.cancelled, !self.terminated, !self.emittedFinal else { break }
                    if self.parser.hasFinished {
                        self.terminated = true
                        self.teardownWithoutCallbacks()
                        break
                    }
                    let mapped = self.mapTransportError(error, transport: transport)
                    self.failSession(with: mapped)
                    break
                }
            }
        }
    }

    private func beginAudioStreamingIfNeeded() {
        guard !taskStarted, !cancelled, !emittedFinal, let transport else { return }
        taskStarted = true
        startTimeoutTask?.cancel()
        startTimeoutTask = nil

        let (stream, continuation) = AsyncStream<OutboundItem>.makeStream()
        outboundContinuation = continuation

        let buffered = preStartBuffer
        preStartBuffer.removeAll()
        preStartBufferedBytes = 0
        for chunk in buffered {
            continuation.yield(.pcm(chunk))
        }
        if finishRequested {
            continuation.yield(.finishTask)
        }

        let currentTaskID = taskID
        writerTask = Task { @MainActor [weak self, transport] in
            for await item in stream {
                guard let self, !self.cancelled, !self.emittedFinal else { break }
                do {
                    switch item {
                    case .pcm(let data):
                        try await transport.sendData(data)
                    case .finishTask:
                        guard !self.sentFinishTask else { continue }
                        self.sentFinishTask = true
                        let finishJSON = try BailianASRProtocol.makeFinishTaskJSON(taskID: currentTaskID)
                        try await transport.sendText(finishJSON)
                    }
                } catch {
                    guard !self.cancelled, !self.emittedFinal else { break }
                    let mapped = self.mapTransportError(error, transport: transport)
                    self.failSession(with: mapped)
                    break
                }
            }
        }
    }

    private func handleServerMessage(_ jsonText: String) {
        guard !cancelled, !terminated, !emittedFinal else { return }
        let update = parser.consume(jsonText: jsonText, secretToRedact: configuration.apiKey)

        if let failure = update.failure {
            failSession(with: failure)
            return
        }
        if update.taskStarted {
            beginAudioStreamingIfNeeded()
        }
        if let partial = update.partial {
            onPartial?(partial)
        }
        if let finalText = update.finalText {
            emitFinalOnceAndShutdown(finalText)
            return
        }
        if update.taskFinished {
            terminated = true
            teardownWithoutCallbacks()
        }
    }

    private func emitFinalOnceAndShutdown(_ text: String) {
        guard !cancelled, !terminated, !emittedFinal else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        emittedFinal = true
        terminated = true
        let finalCallback = onFinal
        let activeTransport = transport
        let shouldSendFinish = taskStarted && !sentFinishTask
        let currentTaskID = taskID
        sentFinishTask = true

        // Detach callbacks and stop reading immediately so late frames can never fire.
        clearCallbacksAndTasks(closeTransport: false)
        finalCallback?(trimmed)

        if let activeTransport {
            if shouldSendFinish, let finishJSON = try? BailianASRProtocol.makeFinishTaskJSON(taskID: currentTaskID) {
                Task { @MainActor in
                    try? await activeTransport.sendText(finishJSON)
                    activeTransport.close()
                }
            } else {
                activeTransport.close()
            }
        }
    }

    private func failSession(with error: Error) {
        guard !cancelled, !terminated, !emittedFinal else { return }
        terminated = true
        let errorCallback = onError
        teardownWithoutCallbacks()
        errorCallback?(error)
    }

    private func mapTransportError(_ error: Error, transport: BailianWebSocketTransport) -> Error {
        if let bailianError = error as? BailianASRError {
            return bailianError
        }
        if let status = transport.lastHTTPStatusCode, status == 401 || status == 403 {
            return BailianASRError.unauthorized(statusCode: status)
        }
        if !taskStarted,
           let urlError = error as? URLError,
           urlError.code == .cancelled || urlError.code == .networkConnectionLost {
            return BailianASRError.connectionClosedBeforeStart
        }
        let redacted = BailianASRError.redact(error.localizedDescription, secret: configuration.apiKey)
        return BailianASRError.upstream(code: nil, message: redacted)
    }

    private func bufferPreStartPCM(_ pcm: Data) {
        preStartBuffer.append(pcm)
        preStartBufferedBytes += pcm.count
        while preStartBufferedBytes > Self.maxPreStartBufferedBytes, !preStartBuffer.isEmpty {
            let dropped = preStartBuffer.removeFirst()
            preStartBufferedBytes -= dropped.count
        }
    }

    private func teardownWithoutCallbacks() {
        clearCallbacksAndTasks(closeTransport: true)
    }

    private func clearCallbacksAndTasks(closeTransport: Bool) {
        onPartial = nil
        onFinal = nil
        onError = nil
        preStartBuffer.removeAll()
        preStartBufferedBytes = 0
        outboundContinuation?.finish()
        outboundContinuation = nil
        startTimeoutTask?.cancel()
        startTimeoutTask = nil
        writerTask?.cancel()
        writerTask = nil
        readerTask?.cancel()
        readerTask = nil
        if closeTransport {
            transport?.close()
        }
        transport = nil
    }
}
