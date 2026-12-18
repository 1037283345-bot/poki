import Foundation
import PiSwiftAI

/// Local-only diagnostic log recording model request HTTP statuses and scrubbed underlying error
/// text without capturing user messages, screen content, chat context, raw request bodies, or
/// credentials.
///
/// Privacy & isolation guarantees:
/// - Stored strictly in a dedicated local JSONL file (`local-model-error-diagnostics.jsonl`) marked
///   `isExcludedFromBackup = true` and protected on disk.
/// - Never written to `AppLog`, `OSLog`, `UserDefaults`, `SessionStore`, `ChatDebugLog`, or
///   `DebugBundle`, and never transmitted over the network.
enum LocalModelErrorDiagnosticLog {
    static let fileName = "local-model-error-diagnostics.jsonl"
    static let maxStoredEntries = 100
    static let maxErrorTextLength = 600

    private static let fileLock = NSLock()

    struct Entry: Codable, Equatable, Sendable {
        let flow: String
        let provider: String
        let model: String
        let recordedAt: String
        let phase: String
        let httpStatus: Int?
        let errorDomain: String?
        let errorCode: Int?
        let elapsedMs: Int
        let errorText: String
    }

    static func fileURL(in storage: PokiStorage) -> URL {
        storage.pairingFileURL
            .deletingLastPathComponent()
            .appendingPathComponent(fileName)
    }

    static func scrubErrorText(_ raw: String, apiKey: String? = nil) -> String {
        var text = raw
        if let apiKey, apiKey.count >= 6 {
            text = text.replacingOccurrences(of: apiKey, with: "[redacted]")
        }
        text = VoiceDirect.scrubSecrets(text)
        // Redact sensitive URL query values (api_key, key, token, access_token, auth, secret, sig).
        text = text.replacingOccurrences(
            of: #"(?i)([?&](?:api[_-]?key|key|token|access[_-]?token|authorization|auth|secret|sig|signature)=)[^&\s"'<>]+"#,
            with: "$1[redacted]",
            options: .regularExpression
        )
        // Redact sensitive header echoes (Authorization, x-api-key, Cookie).
        text = text.replacingOccurrences(
            of: #"(?i)\b((?:authorization|x-api-key|api-key|cookie)\s*[:=]\s*)[^\s,;\"']+"#,
            with: "$1[redacted]",
            options: .regularExpression
        )
        text = text
            .split(whereSeparator: { $0.isNewline || $0 == "\r" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        if text.count > maxErrorTextLength {
            text = String(text.prefix(maxErrorTextLength)) + "..."
        }
        return text
    }

    static func record(
        storage: PokiStorage,
        flow: String,
        provider: String,
        model: String,
        phase: String,
        httpStatus: Int?,
        errorDomain: String?,
        errorCode: Int?,
        elapsedMs: Int,
        rawErrorText: String,
        apiKey: String?,
        now: Date = Date()
    ) {
        let scrubbed = scrubErrorText(rawErrorText, apiKey: apiKey)
        let entry = Entry(
            flow: flow,
            provider: provider,
            model: model,
            recordedAt: ISO8601DateFormatter().string(from: now),
            phase: phase,
            httpStatus: httpStatus,
            errorDomain: errorDomain,
            errorCode: errorCode,
            elapsedMs: max(0, elapsedMs),
            errorText: scrubbed.isEmpty ? (httpStatus.map { "HTTP \($0)" } ?? "unknown error") : scrubbed
        )
        let url = fileURL(in: storage)
        write(entry: entry, to: url)
    }

    private static func write(entry: Entry, to url: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let encoded = try? encoder.encode(entry),
              let line = String(data: encoded, encoding: .utf8) else {
            return
        }
        fileLock.withLock {
            let fm = FileManager.default
            let dir = url.deletingLastPathComponent()
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

            var lines: [String] = []
            if let existing = try? String(contentsOf: url, encoding: .utf8) {
                lines = existing
                    .split(separator: "\n", omittingEmptySubsequences: true)
                    .map(String.init)
            }
            lines.append(line)
            if lines.count > maxStoredEntries {
                lines.removeFirst(lines.count - maxStoredEntries)
            }
            let payload = Data((lines.joined(separator: "\n") + "\n").utf8)
            do {
                try payload.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            } catch {
                try? payload.write(to: url, options: .atomic)
            }
            var targetURL = url
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? targetURL.setResourceValues(values)
        }
    }
}

/// Transparent `ProviderHTTPClient` wrapper that captures HTTP status codes and scrubbed underlying
/// transport/response errors into `LocalModelErrorDiagnosticLog` without modifying request payloads,
/// timeouts, or retry behavior and without inspecting or storing healthy stream contents.
final class LocalModelDiagnosticHTTPClient: ProviderHTTPClient, @unchecked Sendable {
    private static let maxCapturedErrorBodyBytes = 4096

    private let flow: String
    private let provider: String
    private let model: String
    private let apiKey: String?
    private let storage: PokiStorage
    private let underlying: any ProviderHTTPClient

    private let lock = NSLock()
    private var lastStatus: Int?
    private var requestStartedAt: TimeInterval = ProcessInfo.processInfo.systemUptime
    private var recordedDiagnosticForCurrentRequest = false

    init(
        flow: String,
        provider: String,
        model: String,
        apiKey: String?,
        storage: PokiStorage = .live,
        underlying: any ProviderHTTPClient
    ) {
        self.flow = flow
        self.provider = provider
        self.model = model
        self.apiKey = apiKey
        self.storage = storage
        self.underlying = underlying
    }

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        try await send(request, timeoutPolicy: .request)
    }

    func send(
        _ request: URLRequest,
        timeoutPolicy: ProviderHTTPTimeoutPolicy
    ) async throws -> ProviderHTTPResponse {
        let started = ProcessInfo.processInfo.systemUptime
        lock.withLock {
            requestStartedAt = started
            lastStatus = nil
            recordedDiagnosticForCurrentRequest = false
        }

        let response: ProviderHTTPResponse
        do {
            response = try await underlying.send(request, timeoutPolicy: timeoutPolicy)
        } catch {
            let elapsedMs = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
            let nsError = error as NSError
            let status = (error as? ProviderError)?.providerStatusCode
            recordOnce(
                phase: "connect_or_headers",
                httpStatus: status,
                errorDomain: nsError.domain,
                errorCode: nsError.code,
                elapsedMs: elapsedMs,
                rawErrorText: error.localizedDescription
            )
            throw error
        }

        lock.withLock { lastStatus = response.statusCode }

        if (200..<300).contains(response.statusCode) {
            let statusCode = response.statusCode
            let wrappedBody = AsyncThrowingStream<Data, Error> { continuation in
                let task = Task {
                    do {
                        for try await chunk in response.body {
                            continuation.yield(chunk)
                        }
                        continuation.finish()
                    } catch {
                        let elapsedMs = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                        let nsError = error as NSError
                        self.recordOnce(
                            phase: "stream_body",
                            httpStatus: statusCode,
                            errorDomain: nsError.domain,
                            errorCode: nsError.code,
                            elapsedMs: elapsedMs,
                            rawErrorText: error.localizedDescription
                        )
                        continuation.finish(throwing: error)
                    }
                }
                continuation.onTermination = { _ in task.cancel() }
            }
            return ProviderHTTPResponse(
                statusCode: response.statusCode,
                headers: response.headers,
                body: wrappedBody
            )
        }

        let statusCode = response.statusCode
        let wrappedErrorBody = AsyncThrowingStream<Data, Error> { continuation in
            let task = Task {
                var captured = Data()
                do {
                    for try await chunk in response.body {
                        if captured.count < Self.maxCapturedErrorBodyBytes {
                            let remaining = Self.maxCapturedErrorBodyBytes - captured.count
                            captured.append(chunk.prefix(remaining))
                        }
                        continuation.yield(chunk)
                    }
                    let elapsedMs = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                    let bodyText = String(decoding: captured, as: UTF8.self)
                    self.recordOnce(
                        phase: "response_status",
                        httpStatus: statusCode,
                        errorDomain: nil,
                        errorCode: nil,
                        elapsedMs: elapsedMs,
                        rawErrorText: bodyText.isEmpty ? "HTTP \(statusCode)" : bodyText
                    )
                    continuation.finish()
                } catch {
                    let elapsedMs = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                    let nsError = error as NSError
                    let bodyText = String(decoding: captured, as: UTF8.self)
                    let detail = bodyText.isEmpty ? error.localizedDescription : "\(bodyText) (\(error.localizedDescription))"
                    self.recordOnce(
                        phase: "response_status",
                        httpStatus: statusCode,
                        errorDomain: nsError.domain,
                        errorCode: nsError.code,
                        elapsedMs: elapsedMs,
                        rawErrorText: detail
                    )
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return ProviderHTTPResponse(
            statusCode: response.statusCode,
            headers: response.headers,
            body: wrappedErrorBody
        )
    }

    /// Records a fallback error when a 2xx SSE stream ends with an in-band model error event and no
    /// HTTP/transport error was already logged for the request.
    func recordFallbackModelError(_ message: String) {
        let (started, status) = lock.withLock { (requestStartedAt, lastStatus) }
        let elapsedMs = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
        recordOnce(
            phase: "model_error",
            httpStatus: status,
            errorDomain: nil,
            errorCode: nil,
            elapsedMs: elapsedMs,
            rawErrorText: message
        )
    }

    private func recordOnce(
        phase: String,
        httpStatus: Int?,
        errorDomain: String?,
        errorCode: Int?,
        elapsedMs: Int,
        rawErrorText: String
    ) {
        let shouldWrite = lock.withLock { () -> Bool in
            guard !recordedDiagnosticForCurrentRequest else { return false }
            recordedDiagnosticForCurrentRequest = true
            return true
        }
        guard shouldWrite else { return }
        LocalModelErrorDiagnosticLog.record(
            storage: storage,
            flow: flow,
            provider: provider,
            model: model,
            phase: phase,
            httpStatus: httpStatus,
            errorDomain: errorDomain,
            errorCode: errorCode,
            elapsedMs: elapsedMs,
            rawErrorText: rawErrorText,
            apiKey: apiKey
        )
    }
}
