import AVFoundation
import Foundation
import Speech

enum FastVoiceTranscriberError: LocalizedError, Equatable {
    case microphonePermissionDenied
    case speechPermissionDenied
    case speechPermissionRestricted
    case speechUnavailable
    case onDeviceRecognitionUnsupported(localeIdentifier: String)
    case finalResultTimedOut
    case invalidEndpoint
    case upstream(code: Int?, message: String)

    var errorDescription: String? {
        switch self {
        case .microphonePermissionDenied:
            SystemOnDeviceSpeechError.microphonePermissionDenied.errorDescription
        case .speechPermissionDenied:
            AppLocalization.text(LocalizedStringResource("Speech recognition permission is required for Fast Voice."))
        case .speechPermissionRestricted:
            SystemOnDeviceSpeechError.speechPermissionRestricted.errorDescription
        case .speechUnavailable:
            AppLocalization.text(LocalizedStringResource("Speech recognition is not available right now."))
        case .onDeviceRecognitionUnsupported(let localeIdentifier):
            SystemOnDeviceSpeechError.onDeviceRecognitionUnsupported(localeIdentifier: localeIdentifier).errorDescription
        case .finalResultTimedOut:
            SystemOnDeviceSpeechError.finalResultTimedOut.errorDescription
        case .invalidEndpoint:
            AppLocalization.text(LocalizedStringResource("The transcription endpoint is invalid."))
        case .upstream(_, let message):
            message
        }
    }

    static func mappingOnDeviceError(_ error: SystemOnDeviceSpeechError) -> FastVoiceTranscriberError {
        switch error {
        case .microphonePermissionDenied:
            .microphonePermissionDenied
        case .speechPermissionDenied:
            .speechPermissionDenied
        case .speechPermissionRestricted:
            .speechPermissionRestricted
        case .recognizerUnavailable:
            .speechUnavailable
        case .onDeviceRecognitionUnsupported(let localeIdentifier):
            .onDeviceRecognitionUnsupported(localeIdentifier: localeIdentifier)
        case .finalResultTimedOut:
            .finalResultTimedOut
        }
    }
}

enum FastVoiceWebSocketMessage: Equatable, Sendable {
    case string(String)
    case data(Data)
}

@MainActor
protocol FastVoiceWebSocketTransport: AnyObject {
    var failureCode: Int? { get }
    func connect(request: URLRequest) async throws
    func sendText(_ text: String) async throws
    func sendData(_ data: Data) async throws
    func receive() async throws -> FastVoiceWebSocketMessage
    func close()
}

extension FastVoiceWebSocketTransport {
    var failureCode: Int? { nil }
}

@MainActor
final class SystemFastVoiceWebSocketTransport: FastVoiceWebSocketTransport {
    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            // Bearer credentials live on the upgrade request; never follow redirects.
            completionHandler(nil)
        }
    }

    var failureCode: Int? {
        if let status = (task?.response as? HTTPURLResponse)?.statusCode, status >= 300 { return status }
        guard let code = task?.closeCode, code != .invalid else { return nil }
        return code.rawValue
    }

    private let redirectDelegate = NoRedirectDelegate()
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?

    func connect(request: URLRequest) async throws {
        close()
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config, delegate: redirectDelegate, delegateQueue: nil)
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

    func receive() async throws -> FastVoiceWebSocketMessage {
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

@MainActor
protocol FastVoiceSystemRecognizerTransport: AnyObject {
    func start(
        locale: Locale,
        onResult: @escaping @MainActor (_ text: String, _ isFinal: Bool) -> Void,
        onError: @escaping @MainActor (Error) -> Void
    ) async throws
    func appendPCM16(_ data: Data, sampleRate: Double)
    func endAudio()
    func cancel()
}

@MainActor
final class AppleFastVoiceSystemRecognizerTransport: FastVoiceSystemRecognizerTransport {
    private let checker: SystemOnDeviceSpeechChecker
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var cachedFormat: AVAudioFormat?

    init(checker: SystemOnDeviceSpeechChecker = .live) {
        self.checker = checker
    }

    func start(
        locale: Locale,
        onResult: @escaping @MainActor (_ text: String, _ isFinal: Bool) -> Void,
        onError: @escaping @MainActor (Error) -> Void
    ) async throws {
        cancel()
        do {
            try await checker.ensureReadyForOnDeviceRecognition(locale: locale)
        } catch let error as SystemOnDeviceSpeechError {
            throw FastVoiceTranscriberError.mappingOnDeviceError(error)
        }
        guard let recognizer = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer(),
              recognizer.isAvailable else {
            throw FastVoiceTranscriberError.speechUnavailable
        }
        guard recognizer.supportsOnDeviceRecognition else {
            throw FastVoiceTranscriberError.onDeviceRecognitionUnsupported(
                localeIdentifier: recognizer.locale.identifier
            )
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        // Strictly enforce on-device recognition; never fall back to cloud upload.
        request.requiresOnDeviceRecognition = true
        self.request = request
        self.recognitionTask = Self.startTask(
            recognizer: recognizer,
            request: request,
            onResult: onResult,
            onError: onError
        )
    }

    func appendPCM16(_ data: Data, sampleRate: Double) {
        guard let request, !data.isEmpty else { return }
        let frameCount = data.count / MemoryLayout<Int16>.size
        guard frameCount > 0 else { return }
        let format: AVAudioFormat
        if let existing = cachedFormat, existing.sampleRate == sampleRate {
            format = existing
        } else if let created = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: true
        ) {
            cachedFormat = created
            format = created
        } else {
            return
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
              let dest = buffer.int16ChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(frameCount)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            memcpy(dest, base, frameCount * MemoryLayout<Int16>.size)
        }
        request.append(buffer)
    }

    func endAudio() {
        request?.endAudio()
    }

    func cancel() {
        request?.endAudio()
        request = nil
        recognitionTask?.cancel()
        recognitionTask = nil
    }

    nonisolated private static func startTask(
        recognizer: SFSpeechRecognizer,
        request: SFSpeechAudioBufferRecognitionRequest,
        onResult: @escaping @MainActor (_ text: String, _ isFinal: Bool) -> Void,
        onError: @escaping @MainActor (Error) -> Void
    ) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            if let result {
                let text = result.bestTranscription.formattedString
                let isFinal = result.isFinal
                Task { @MainActor in onResult(text, isFinal) }
            }
            if let error {
                Task { @MainActor in onError(error) }
            }
        }
    }
}

/// Pure parser for Soniox `stt-rt-v6` real-time WebSocket frames.
struct SonioxStreamParser: Sendable {
    struct Update: Equatable, Sendable {
        let partial: String?
        let finalText: String?
        let errorCode: Int?
        let errorMessage: String?
    }

    struct Timing: Equatable, Sendable {
        var firstTokenMs: Int?
        var longestGapMs: Int?
        var lastWordToFinalMs: Int?
        var processedTailMs: Int?
    }

    private(set) var timing = Timing()
    private(set) var receivedFrame = false
    private(set) var finished = false
    private var committedText = ""
    private var lastWordEndMs: Int?
    private var orderedWordEnds = true
    private(set) var nextUtteranceStartMs: Int?
    private var lastCombined = ""
    private var hasUnconfirmedWords = false
    private(set) var emittedFinal = false

    mutating func consume(jsonText: String, secretToRedact: String? = nil, audioPositionMs: Int? = nil) -> Update {
        guard !finished, let data = jsonText.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return Update(partial: nil, finalText: nil, errorCode: nil, errorMessage: nil)
        }

        receivedFrame = true
        if let errorMessage = object["error_message"] as? String {
            let code = object["error_code"] as? Int
            let scrubbed = Self.redact(errorMessage, secret: secretToRedact)
            return Update(partial: nil, finalText: nil, errorCode: code, errorMessage: scrubbed)
        }
        if let code = object["error_code"] as? Int {
            let type = object["error_type"] as? String ?? "transcription error"
            let scrubbed = Self.redact("\(type) (\(code))", secret: secretToRedact)
            return Update(partial: nil, finalText: nil, errorCode: code, errorMessage: scrubbed)
        }

        var provisional = ""
        var firstStartMs: Int?
        var reachedEndpoint = false
        var hasFollowingTokens = false
        nextUtteranceStartMs = nil

        if let tokens = object["tokens"] as? [[String: Any]] {
            for (index, token) in tokens.enumerated() {
                guard let text = token["text"] as? String else { continue }
                let isFinal = token["is_final"] as? Bool ?? false
                if text == "<end>" || text == "<fin>" {
                    guard isFinal else { break }
                    guard !committedText.isEmpty || hasUnconfirmedWords else { continue }
                    reachedEndpoint = true
                    hasFollowingTokens = index + 1 < tokens.count
                    if text == "<end>", orderedWordEnds, let end = lastWordEndMs, end > 0,
                       let next = tokens.dropFirst(index + 1).first,
                       let word = next["text"] as? String, !word.isEmpty, !word.hasPrefix("<"),
                       let start = Self.timestamp(next["start_ms"]), start > end,
                       next["end_ms"] == nil || (Self.timestamp(next["end_ms"]) ?? 0) >= start {
                        nextUtteranceStartMs = start
                    }
                    break
                }
                guard !text.isEmpty else { continue }
                let start = Self.timestamp(token["start_ms"])
                if lastCombined.isEmpty, committedText.isEmpty, provisional.isEmpty { firstStartMs = start }
                if isFinal {
                    hasUnconfirmedWords = !provisional.isEmpty
                    committedText += text
                    let end = Self.timestamp(token["end_ms"])
                    if let previous = lastWordEndMs, let start, start >= previous {
                        timing.longestGapMs = max(timing.longestGapMs ?? 0, start - previous)
                    }
                    if let end, end >= (lastWordEndMs ?? 0),
                       token["start_ms"] == nil || start.map({ $0 <= end }) == true {
                        lastWordEndMs = end
                    } else {
                        orderedWordEnds = false
                    }
                } else {
                    hasUnconfirmedWords = true
                    provisional += text
                }
            }
        }

        finished = object["finished"] as? Bool ?? false
        let combined = (committedText + provisional).trimmingCharacters(in: .whitespacesAndNewlines)

        var partialOut: String?
        if !combined.isEmpty, combined != lastCombined {
            if lastCombined.isEmpty, let start = firstStartMs, let audioPositionMs, audioPositionMs >= start {
                timing.firstTokenMs = audioPositionMs - start
            }
            lastCombined = combined
            partialOut = combined
        }

        var finalOut: String?
        if (reachedEndpoint || finished), !hasUnconfirmedWords, !emittedFinal, !combined.isEmpty {
            emittedFinal = true
            finalOut = combined
            if orderedWordEnds, let end = lastWordEndMs {
                if let audioPositionMs, audioPositionMs >= end {
                    timing.lastWordToFinalMs = audioPositionMs - end
                }
                if !hasFollowingTokens, let processed = Self.timestamp(object["total_audio_proc_ms"]), processed >= end {
                    timing.processedTailMs = processed - end
                }
            }
        }

        if reachedEndpoint, !finished, finalOut == nil {
            // An incomplete segment cannot contribute a prefix or timestamps to the next one.
            self = Self()
            receivedFrame = true
        }
        return Update(partial: partialOut, finalText: finalOut, errorCode: nil, errorMessage: nil)
    }

    private static func timestamp(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let ms = number as? Int, ms >= 0 else { return nil }
        return ms
    }

    static func redact(_ message: String, secret: String?) -> String {
        var sanitized = VoiceDirect.scrubSecrets(message)
        if let secret, !secret.isEmpty {
            sanitized = sanitized.replacingOccurrences(of: secret, with: "[redacted]")
        }
        return sanitized
    }
}

private struct SonioxAudioWindow {
    private static let lifetime: Duration = .milliseconds(1_500)
    private var chunks: [(data: Data, at: ContinuousClock.Instant)] = []
    private var retainedBytes = 0
    var streamBytes = 0
    var submittedBytes = 0

    mutating func append(_ pcm: Data, sampleRate: Double, at time: ContinuousClock.Instant) {
        let limit = Int(sampleRate * (Self.lifetime / .seconds(1))) * MemoryLayout<Int16>.size
        streamBytes += pcm.count
        let data = pcm.count > limit ? Data(pcm.suffix(limit)) : pcm
        chunks.append((data, time))
        retainedBytes += data.count
        while let oldest = chunks.first, retainedBytes > limit || time - oldest.at > Self.lifetime {
            retainedBytes -= chunks.removeFirst().data.count
        }
    }

    func durationMs(sampleRate: Double) -> Int {
        let samples = streamBytes / MemoryLayout<Int16>.size
        return sampleRate > 0 ? Int(Double(samples) * 1_000 / sampleRate) : 0
    }

    // Anchor the audio timeline at the latest PCM callback, including time since capture stopped.
    func positionMs(sampleRate: Double, at time: ContinuousClock.Instant) -> Int? {
        guard let latest = chunks.last else { return nil }
        return durationMs(sampleRate: sampleRate) + Int((time - latest.at) / .milliseconds(1))
    }

    func suffix(from startMs: Int, sampleRate: Double, at time: ContinuousClock.Instant) -> Data? {
        let bytesPerSecond = Int(sampleRate) * MemoryLayout<Int16>.size
        guard bytesPerSecond > 0, startMs < Int.max / bytesPerSecond else { return nil }
        let offset = startMs * Int(sampleRate) / 1_000 * MemoryLayout<Int16>.size
        guard offset < submittedBytes, offset >= streamBytes - retainedBytes else { return nil }
        var skip = retainedBytes - (streamBytes - offset)
        var result = Data()
        for chunk in chunks {
            if skip >= chunk.data.count {
                skip -= chunk.data.count
                continue
            }
            guard time - chunk.at <= Self.lifetime else { return nil }
            result.append(chunk.data.dropFirst(skip))
            skip = 0
        }
        return result
    }
}

/// Real-time speech-to-text stream for Fast Voice.
/// Supports three built-in providers through `FastVoiceTranscriptionRegistry` (Soniox `stt-rt-v6`,
/// Alibaba Cloud Bailian `qwen-audio-3.1-asr-flash-streaming`, and strict on-device dictation)
/// plus any externally registered `FastVoiceTranscriptionSession`, reusing 16 kHz mono Int16LE PCM
/// from `FastVoiceAudio` without opening a second microphone or switching cloud vendors on failure.
@MainActor
final class FastVoiceTranscriber {
    static let sonioxEndpoint = URL(string: "wss://stt-rt.soniox.com/transcribe-websocket")!
    static let sonioxModel = "stt-rt-v6"
    static let defaultMaxEndpointDelayMs = 1400
    static let defaultEndpointLatencyAdjustmentLevel = 0
    static let defaultEndpointSensitivity = -0.25
    /// Common app and feature names biased via Soniox `context.terms` in the initial WebSocket config.
    static let defaultContextTerms: [String] = [
        "Poki",
        "小红书",
        "微信",
        "大众点评",
        "文件传输助手",
        "计算器",
        "相册",
        "照片",
        "ChatGPT",
    ]
    static let defaultSystemSilenceDebounce: Duration = .milliseconds(650)
    nonisolated static let defaultSystemPartialStabilityTimeout: Duration = StrictOnDeviceSpeechSession.defaultPartialStabilityTimeout
    static let defaultSystemFinalResultTimeout: Duration = .seconds(3)
    private static let sonioxHandshakeTimeout: TimeInterval = 15

    private var maxPreConnectBufferedBytes: Int {
        let seconds = backend == .soniox ? Self.sonioxHandshakeTimeout : 5
        return Int(sampleRate * seconds) * MemoryLayout<Int16>.size
    }

    enum Backend: Equatable, Sendable {
        case soniox
        case bailian
        case system
        case custom(String)

        init(providerKey: FastVoiceTranscriptionProviderKey) {
            switch providerKey {
            case .soniox:
                self = .soniox
            case .bailian:
                self = .bailian
            case .system:
                self = .system
            default:
                self = .custom(providerKey.rawValue)
            }
        }
    }

    private let delegatedSession: FastVoiceTranscriptionSession?
    private let apiKey: String?
    private let sampleRate: Double
    private let languageHints: [String]
    private let locale: Locale
    private let webSocketFactory: @MainActor () -> FastVoiceWebSocketTransport
    private let systemRecognizerFactory: @MainActor () -> FastVoiceSystemRecognizerTransport
    private let sleep: @Sendable (Duration) async throws -> Void
    private let now: @Sendable () -> ContinuousClock.Instant
    private let systemSilenceDebounce: Duration
    private let systemPartialStabilityTimeout: Duration
    private let systemFinalResultTimeout: Duration

    private var onPartial: (@MainActor (String) -> Void)?
    private var onFinal: (@MainActor (String) -> Void)?
    private var onError: (@MainActor (Error) -> Void)?

    private var webSocket: FastVoiceWebSocketTransport?
    private var systemRecognizer: FastVoiceSystemRecognizerTransport?
    private var sonioxParser = SonioxStreamParser()
    private var nextUtterancePCM: Data?
    private var sonioxAudio = SonioxAudioWindow()
    private var firstResponseTimeout: Task<Void, Never>?
    private var sentAudio = false
    private var voicedBytes = 0

    private enum OutboundItem {
        case pcm(Data)
        case finalize
    }

    private var started = false
    private var connected = false
    private var cancelled = false
    private var terminated = false
    private var emittedFinal = false
    private var pendingOutbound: [OutboundItem] = []
    private var pendingPCMBytes = 0
    private var writerWakeup: AsyncStream<Void>.Continuation?
    private var writerTask: Task<Void, Never>?
    private var readerTask: Task<Void, Never>?

    private var latestSystemPartial = ""
    private var latestSystemPartialStableSince: ContinuousClock.Instant?
    private var systemDebounceTask: Task<Void, Never>?
    private var systemFinalTimeoutTask: Task<Void, Never>?
    private var systemFinishRequested = false

    let backend: Backend

    init(
        apiKey: String?,
        sampleRate: Double = FastVoiceAudio.sampleRate,
        languageHints: [String]? = nil,
        locale: Locale = .current,
        systemSilenceDebounce: Duration = FastVoiceTranscriber.defaultSystemSilenceDebounce,
        systemPartialStabilityTimeout: Duration = FastVoiceTranscriber.defaultSystemPartialStabilityTimeout,
        systemFinalResultTimeout: Duration = FastVoiceTranscriber.defaultSystemFinalResultTimeout,
        webSocketFactory: @escaping @MainActor () -> FastVoiceWebSocketTransport = {
            SystemFastVoiceWebSocketTransport()
        },
        systemRecognizerFactory: @escaping @MainActor () -> FastVoiceSystemRecognizerTransport = {
            AppleFastVoiceSystemRecognizerTransport()
        },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        onPartial: @escaping @MainActor (String) -> Void,
        onFinal: @escaping @MainActor (String) -> Void,
        onError: @escaping @MainActor (Error) -> Void
    ) {
        self.delegatedSession = nil
        let cleaned = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.apiKey = (cleaned?.isEmpty == false) ? cleaned : nil
        self.backend = self.apiKey != nil ? .soniox : .system
        self.sampleRate = sampleRate
        self.languageHints = languageHints ?? Self.defaultLanguageHints()
        self.locale = locale
        self.systemSilenceDebounce = systemSilenceDebounce
        self.systemPartialStabilityTimeout = systemPartialStabilityTimeout
        self.systemFinalResultTimeout = systemFinalResultTimeout
        self.webSocketFactory = webSocketFactory
        self.systemRecognizerFactory = systemRecognizerFactory
        self.sleep = sleep
        self.now = now
        self.onPartial = onPartial
        self.onFinal = onFinal
        self.onError = onError
    }

    init(
        session: FastVoiceTranscriptionSession,
        sampleRate: Double = FastVoiceAudio.sampleRate,
        languageHints: [String]? = nil,
        locale: Locale = .current,
        onPartial: @escaping @MainActor (String) -> Void,
        onFinal: @escaping @MainActor (String) -> Void,
        onError: @escaping @MainActor (Error) -> Void
    ) {
        self.delegatedSession = session
        self.apiKey = nil
        self.backend = Backend(providerKey: session.providerKey)
        self.sampleRate = sampleRate
        self.languageHints = languageHints ?? Self.defaultLanguageHints()
        self.locale = locale
        self.systemSilenceDebounce = Self.defaultSystemSilenceDebounce
        self.systemPartialStabilityTimeout = Self.defaultSystemPartialStabilityTimeout
        self.systemFinalResultTimeout = Self.defaultSystemFinalResultTimeout
        self.webSocketFactory = { SystemFastVoiceWebSocketTransport() }
        self.systemRecognizerFactory = { AppleFastVoiceSystemRecognizerTransport() }
        self.sleep = { try await Task.sleep(for: $0) }
        self.now = { ContinuousClock.now }
        self.onPartial = onPartial
        self.onFinal = onFinal
        self.onError = onError
    }

    static func makeConfigured(
        storage: PokiStorage = .live,
        registry: FastVoiceTranscriptionRegistry? = nil,
        sampleRate: Double = FastVoiceAudio.sampleRate,
        languageHints: [String]? = nil,
        locale: Locale = .current,
        onPartial: @escaping @MainActor (String) -> Void,
        onFinal: @escaping @MainActor (String) -> Void,
        onError: @escaping @MainActor (Error) -> Void
    ) throws -> (transcriber: FastVoiceTranscriber, resolution: FastVoiceTranscriptionResolution) {
        let activeRegistry = registry ?? FastVoiceTranscriptionRegistry.makeDefault()
        let request = FastVoiceTranscriptionRequest(
            sampleRate: sampleRate,
            languageHints: languageHints,
            locale: locale
        )
        let (session, resolution) = try activeRegistry.makeSessionForCurrentSelection(
            request: request,
            storage: storage
        )
        let transcriber = FastVoiceTranscriber(
            session: session,
            sampleRate: sampleRate,
            languageHints: request.languageHints,
            locale: locale,
            onPartial: onPartial,
            onFinal: onFinal,
            onError: onError
        )
        return (transcriber, resolution)
    }

    static func defaultLanguageHints() -> [String] {
        let primary = AppLocalization.language.lowercased()
        var hints: [String] = []
        if primary.hasPrefix("zh") {
            hints.append("zh")
            hints.append("en")
        } else if primary.hasPrefix("en") {
            hints.append("en")
            hints.append("zh")
        } else {
            let code = String(primary.prefix(2))
            if !code.isEmpty { hints.append(code) }
            hints.append(contentsOf: ["en", "zh"])
        }
        var seen = Set<String>()
        return hints.filter { seen.insert($0).inserted }
    }

    static func makeSonioxConfigJSON(
        sampleRate: Double,
        languageHints: [String],
        contextTerms: [String] = defaultContextTerms
    ) throws -> String {
        var config: [String: Any] = [
            "model": sonioxModel,
            "audio_format": "pcm_s16le",
            "sample_rate": Int(sampleRate),
            "num_channels": 1,
            "enable_endpoint_detection": true,
            "max_endpoint_delay_ms": defaultMaxEndpointDelayMs,
            "endpoint_latency_adjustment_level": defaultEndpointLatencyAdjustmentLevel,
            "endpoint_sensitivity": defaultEndpointSensitivity,
        ]
        if !languageHints.isEmpty {
            config["language_hints"] = languageHints
        }
        let cleanedTerms = contextTerms
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !cleanedTerms.isEmpty {
            config["context"] = ["terms": cleanedTerms]
        }
        let data = try JSONSerialization.data(withJSONObject: config, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    func start() async throws {
        guard !started, !cancelled, !terminated else { return }
        started = true
        if let delegatedSession {
            try await delegatedSession.start(
                onPartial: { [weak self] text in
                    guard let self, !self.cancelled, !self.terminated, !self.emittedFinal else { return }
                    self.onPartial?(text)
                },
                onFinal: { [weak self] text in
                    guard let self else { return }
                    self.emitFinalOnce(text)
                },
                onError: { [weak self] error in
                    self?.emitErrorOnce(error)
                }
            )
            return
        }
        switch backend {
        case .soniox:
            try await startSoniox()
        case .system:
            try await startSystem()
        case .bailian, .custom:
            throw FastVoiceTranscriberError.invalidEndpoint
        }
    }

    func append(_ pcm: Data) {
        guard !cancelled, !terminated, !emittedFinal, !pcm.isEmpty else { return }
        if let delegatedSession {
            delegatedSession.append(pcm)
            return
        }
        switch backend {
        case .soniox:
            sonioxAudio.append(pcm, sampleRate: sampleRate, at: now())
            if connected {
                pendingOutbound.append(.pcm(pcm))
                writerWakeup?.yield()
            } else {
                bufferPreConnectPCM(pcm)
            }
        case .system:
            guard !systemFinishRequested else { return }
            if connected {
                systemRecognizer?.appendPCM16(pcm, sampleRate: sampleRate)
                if !latestSystemPartial.isEmpty, PCM16SpeechActivity.containsSpeech(pcm) {
                    scheduleSystemSilenceDebounce()
                }
            } else {
                bufferPreConnectPCM(pcm)
            }
        case .bailian, .custom:
            break
        }
    }

    func finish() {
        guard !cancelled, !terminated, !emittedFinal else { return }
        if let delegatedSession {
            delegatedSession.finish()
            return
        }
        switch backend {
        case .soniox:
            pendingOutbound.append(.finalize)
            writerWakeup?.yield()
        case .system:
            guard !systemFinishRequested else { return }
            systemFinishRequested = true
            systemDebounceTask?.cancel()
            systemDebounceTask = nil
            if connected {
                // Stop feeding audio and wait for the recognizer's authoritative isFinal utterance.
                // Never commit an unfinalized partial transcript as the final command.
                systemRecognizer?.endAudio()
                armSystemFinalResultTimeout()
            } else {
                pendingOutbound.append(.finalize)
            }
        case .bailian, .custom:
            break
        }
    }

    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        terminated = true
        delegatedSession?.cancel()
        teardownWithoutCallbacks()
    }

    // MARK: - Soniox stt-rt-v6

    /// Only the synchronous final callback can transfer audio to the next turn of this session.
    func takeNextUtterancePCM() -> Data? {
        guard emittedFinal, !cancelled else { return nil }
        if let session = delegatedSession as? FastVoiceSonioxSession {
            return session.takeNextUtterancePCM()
        }
        defer { nextUtterancePCM = nil }
        return nextUtterancePCM
    }

    private func startSoniox() async throws {
        guard let apiKey else { throw FastVoiceTranscriberError.invalidEndpoint }
        var request = URLRequest(url: Self.sonioxEndpoint, timeoutInterval: Self.sonioxHandshakeTimeout)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        let transport = webSocketFactory()
        webSocket = transport
        // URLSession resumes the task before the upgrade has completed. Bound the whole
        // handshake, including the first send, even if the transport never reports a failure.
        let deadline = Duration.seconds(request.timeoutInterval)
        let handshakeTimeout = Task { @MainActor [weak self, sleep] in
            do {
                try await sleep(deadline)
            } catch { return }
            guard let self, !Task.isCancelled, !self.connected else { return }
            self.emitErrorOnce(FastVoiceTranscriberError.upstream(
                code: NSURLErrorTimedOut, message: VoiceError.reason(for: URLError(.timedOut))
            ))
        }
        defer { handshakeTimeout.cancel() }

        do {
            try await transport.connect(request: request)
            guard !cancelled, !terminated else {
                transport.close()
                return
            }
            let configJSON = try Self.makeSonioxConfigJSON(
                sampleRate: sampleRate,
                languageHints: languageHints
            )
            try await transport.sendText(configJSON)
            guard !cancelled, !terminated else {
                transport.close()
                return
            }
        } catch {
            guard !cancelled, !terminated else { return }
            let code = transport.failureCode ?? (error as NSError).code
            transport.close()
            webSocket = nil
            throw FastVoiceTranscriberError.upstream(
                code: code,
                message: SonioxStreamParser.redact(error.localizedDescription, secret: apiKey)
            )
        }

        sonioxAudio.streamBytes = pendingPCMBytes
        let bufferedMs = sonioxAudio.durationMs(sampleRate: sampleRate)
        AppLog.shared.add("voice", "fast transcription provider=soniox state=config_sent buffered_audio_ms=\(bufferedMs)")
        let (wakeups, wakeup) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        writerWakeup = wakeup
        connected = true
        pendingPCMBytes = 0
        if !pendingOutbound.isEmpty { wakeup.yield() }

        writerTask = Task { @MainActor [weak self, transport] in
            for await _ in wakeups {
                guard let self, !self.terminated else { break }
                do {
                    try await self.sendQueuedAudio(to: transport)
                } catch {
                    self.handleTransportError(error)
                    break
                }
            }
        }

        readerTask = Task { @MainActor [weak self, transport] in
            while let self, !self.cancelled, !self.terminated, !self.emittedFinal {
                do {
                    let message = try await transport.receive()
                    guard !self.cancelled, !self.terminated, !self.emittedFinal else { break }
                    let text: String
                    switch message {
                    case .string(let value):
                        text = value
                    case .data(let data):
                        text = String(decoding: data, as: UTF8.self)
                    }
                    self.handleSonioxMessage(text)
                } catch {
                    self.handleTransportError(error)
                    break
                }
            }
        }
    }

    private func sendQueuedAudio(to transport: FastVoiceWebSocketTransport) async throws {
        // Combine up to two queued 100 ms callbacks. Never wait for another chunk.
        let batchBytes = Int(sampleRate) * MemoryLayout<Int16>.size / 5
        var queued = pendingOutbound[...]
        pendingOutbound.removeAll()
        while !terminated, let item = queued.popFirst() {
            switch item {
            case .pcm(var data):
                watchForFirstResponse(after: data)
                while case .pcm(let next) = queued.first, data.count + next.count <= batchBytes {
                    watchForFirstResponse(after: next)
                    data.append(next)
                    queued.removeFirst()
                }
                sonioxAudio.submittedBytes += data.count
                try await transport.sendData(data)
                if !sentAudio, !terminated {
                    sentAudio = true
                    AppLog.shared.add("voice", "fast transcription provider=soniox state=audio_sent")
                }
            case .finalize:
                try await transport.sendText(#"{"type":"finalize"}"#)
            }
        }
    }

    private static func hasSustainedEnergy(_ pcm: Data) -> Bool {
        // Require at least one eighth of a chunk above -30 dBFS, not a single peak.
        let count = pcm.count / MemoryLayout<Int16>.size
        guard count > 0 else { return false }
        return pcm.withUnsafeBytes { bytes in
            var above = 0
            for index in 0..<count {
                let sample = bytes.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)
                if abs(Int(Int16(littleEndian: sample))) >= 1_024 {
                    above += 1
                    if above * 8 >= count { return true }
                }
            }
            return false
        }
    }

    private func watchForFirstResponse(after data: Data) {
        guard !sonioxParser.receivedFrame, firstResponseTimeout == nil else { return }
        // This only arms a connection watchdog. Never suppress quiet audio sent for recognition.
        voicedBytes = Self.hasSustainedEnergy(data) ? voicedBytes + data.count : 0
        guard voicedBytes >= Int(sampleRate) * MemoryLayout<Int16>.size / 4 else { return }
        firstResponseTimeout = Task { @MainActor [weak self, sleep] in
            do {
                try await sleep(OpeningVoiceAudio.defaultLiveInputWaitTimeout)
            } catch { return }
            guard let self, !Task.isCancelled, !self.sonioxParser.receivedFrame else { return }
            self.emitErrorOnce(FastVoiceTranscriberError.upstream(
                code: NSURLErrorTimedOut,
                message: AppLocalization.text(LocalizedStringResource("No transcript arrived after speech. Check the connection and try again."))
            ))
        }
    }

    private func handleSonioxMessage(_ jsonText: String) {
        guard !cancelled, !terminated, !emittedFinal else { return }
        let first = !sonioxParser.receivedFrame
        let update = sonioxParser.consume(
            jsonText: jsonText, secretToRedact: apiKey,
            audioPositionMs: sonioxAudio.positionMs(sampleRate: sampleRate, at: now())
        )
        if first, sonioxParser.receivedFrame {
            // A frame with no tokens is a healthy response during continuous standby.
            firstResponseTimeout?.cancel()
            firstResponseTimeout = nil
            AppLog.shared.add("voice", "fast transcription provider=soniox state=first_frame")
        }
        if let message = update.errorMessage {
            let error = FastVoiceTranscriberError.upstream(code: update.errorCode, message: message)
            emitErrorOnce(error)
            return
        }
        if let partial = update.partial {
            onPartial?(partial)
        }
        if let finalText = update.finalText, !terminated {
            let timing = sonioxParser.timing
            let metrics = [
                timing.firstTokenMs.map { "speech_to_first_token_ms=\($0)" },
                timing.longestGapMs.map { "max_word_gap_ms=\($0)" },
                timing.lastWordToFinalMs.map { "last_word_to_final_ms=\($0)" },
                timing.processedTailMs.map { "processed_tail_ms=\($0)" },
            ].compactMap { $0 }
            if !metrics.isEmpty {
                AppLog.shared.add("voice", "fast transcription provider=soniox " + metrics.joined(separator: " "))
            }
            if let start = sonioxParser.nextUtteranceStartMs {
                nextUtterancePCM = sonioxAudio.suffix(from: start, sampleRate: sampleRate, at: now())
            }
            defer { nextUtterancePCM = nil }
            emitFinalOnce(finalText)
        } else if sonioxParser.finished {
            emitErrorOnce(FastVoiceTranscriberError.upstream(
                code: nil,
                message: AppLocalization.text(LocalizedStringResource("No transcript arrived after speech. Check the connection and try again."))
            ))
        }
    }

    private func handleTransportError(_ error: Error) {
        guard !cancelled, !terminated, !emittedFinal else { return }
        let redacted = FastVoiceTranscriberError.upstream(
            code: webSocket?.failureCode ?? (error as NSError).code,
            message: SonioxStreamParser.redact(error.localizedDescription, secret: apiKey)
        )
        emitErrorOnce(redacted)
    }

    // MARK: - System SFSpeechRecognizer Fallback

    private func startSystem() async throws {
        let recognizer = systemRecognizerFactory()
        systemRecognizer = recognizer

        try await recognizer.start(
            locale: locale,
            onResult: { [weak self] text, isFinal in
                self?.handleSystemResult(text: text, isFinal: isFinal)
            },
            onError: { [weak self] error in
                self?.handleSystemError(error)
            }
        )
        guard !cancelled, !terminated else {
            recognizer.cancel()
            systemRecognizer = nil
            return
        }

        connected = true
        let queued = pendingOutbound
        pendingOutbound.removeAll()
        pendingPCMBytes = 0
        var shouldFinalize = systemFinishRequested
        for item in queued {
            switch item {
            case .pcm(let data):
                recognizer.appendPCM16(data, sampleRate: sampleRate)
            case .finalize:
                shouldFinalize = true
            }
        }
        if shouldFinalize {
            systemFinishRequested = true
            recognizer.endAudio()
            armSystemFinalResultTimeout()
        }
    }

    private func handleSystemResult(text: String, isFinal: Bool) {
        guard !cancelled, !terminated, !emittedFinal else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)

        if isFinal {
            systemDebounceTask?.cancel()
            systemDebounceTask = nil
            systemFinalTimeoutTask?.cancel()
            systemFinalTimeoutTask = nil
            if !trimmed.isEmpty {
                if trimmed != latestSystemPartial {
                    latestSystemPartial = trimmed
                }
                emitFinalOnce(trimmed)
            } else {
                emitErrorOnce(FastVoiceTranscriberError.finalResultTimedOut)
            }
            return
        }

        // Partial updates are preview-only and must never be committed as final commands,
        // even after finish() has called endAudio().
        if !trimmed.isEmpty, trimmed != latestSystemPartial {
            latestSystemPartial = trimmed
            latestSystemPartialStableSince = now()
            onPartial?(trimmed)
        }

        guard !systemFinishRequested, !trimmed.isEmpty else { return }
        scheduleSystemSilenceDebounce()
    }

    private func scheduleSystemSilenceDebounce() {
        let waitDuration: Duration
        if let since = latestSystemPartialStableSince {
            let elapsed = since.duration(to: now())
            let remaining = systemPartialStabilityTimeout - elapsed
            if remaining <= .zero {
                finish()
                return
            }
            waitDuration = min(systemSilenceDebounce, remaining)
        } else {
            latestSystemPartialStableSince = now()
            waitDuration = min(systemSilenceDebounce, systemPartialStabilityTimeout)
        }

        systemDebounceTask?.cancel()
        systemDebounceTask = Task { @MainActor [weak self, sleep, waitDuration] in
            do {
                try await sleep(waitDuration)
            } catch {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  !self.cancelled,
                  !self.terminated,
                  !self.emittedFinal,
                  !self.systemFinishRequested,
                  !self.latestSystemPartial.isEmpty else {
                return
            }
            // Auto-endpoint stops feeding audio and waits for the authoritative isFinal utterance.
            self.finish()
        }
    }

    private func armSystemFinalResultTimeout() {
        systemFinalTimeoutTask?.cancel()
        systemFinalTimeoutTask = Task { @MainActor [weak self, sleep, systemFinalResultTimeout] in
            do {
                try await sleep(systemFinalResultTimeout)
            } catch {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  !self.cancelled,
                  !self.terminated,
                  !self.emittedFinal else {
                return
            }
            self.emitErrorOnce(FastVoiceTranscriberError.finalResultTimedOut)
        }
    }

    private func handleSystemError(_ error: Error) {
        guard !cancelled, !terminated, !emittedFinal else { return }
        emitErrorOnce(error)
    }

    // MARK: - Helpers

    private func bufferPreConnectPCM(_ pcm: Data) {
        pendingOutbound.append(.pcm(pcm))
        pendingPCMBytes += pcm.count
        while pendingPCMBytes > maxPreConnectBufferedBytes, !pendingOutbound.isEmpty {
            if case .pcm(let dropped) = pendingOutbound.first {
                pendingOutbound.removeFirst()
                pendingPCMBytes -= dropped.count
            } else {
                break
            }
        }
    }

    private func emitFinalOnce(_ text: String) {
        guard !cancelled, !terminated, !emittedFinal else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        emittedFinal = true
        terminated = true
        let callback = onFinal
        teardownWithoutCallbacks()
        callback?(trimmed)
    }

    private func emitErrorOnce(_ error: Error) {
        guard !cancelled, !terminated, !emittedFinal else { return }
        terminated = true
        let callback = onError
        teardownWithoutCallbacks()
        callback?(error)
    }

    private func teardownWithoutCallbacks() {
        connected = false
        onPartial = nil
        onFinal = nil
        onError = nil
        pendingOutbound.removeAll()
        pendingPCMBytes = 0
        sonioxAudio = SonioxAudioWindow()
        writerWakeup?.finish()
        writerWakeup = nil
        firstResponseTimeout?.cancel()
        firstResponseTimeout = nil
        writerTask?.cancel()
        writerTask = nil
        readerTask?.cancel()
        readerTask = nil
        webSocket?.close()
        webSocket = nil
        latestSystemPartialStableSince = nil
        systemDebounceTask?.cancel()
        systemDebounceTask = nil
        systemFinalTimeoutTask?.cancel()
        systemFinalTimeoutTask = nil
        systemRecognizer?.cancel()
        systemRecognizer = nil
    }
}
