import Foundation
import Network
import XCTest
@testable import Poki

@MainActor
private final class MockBailianWebSocketTransport: BailianWebSocketTransport {
    var lastHTTPStatusCode: Int?
    var connectedRequest: URLRequest?
    var sentTexts: [String] = []
    var sentBinaries: [Data] = []
    var closed = false
    var keepIncomingOpenOnClose = false
    var connectError: Error?

    private let incomingStream: AsyncThrowingStream<BailianWebSocketFrame, Error>
    private var incomingContinuation: AsyncThrowingStream<BailianWebSocketFrame, Error>.Continuation
    private var incomingIterator: AsyncThrowingStream<BailianWebSocketFrame, Error>.AsyncIterator?
    private var isReceiving = false

    init() {
        var cont: AsyncThrowingStream<BailianWebSocketFrame, Error>.Continuation!
        incomingStream = AsyncThrowingStream { cont = $0 }
        incomingContinuation = cont
    }

    func connect(request: URLRequest) async throws {
        connectedRequest = request
        if let connectError {
            throw connectError
        }
    }

    func sendText(_ text: String) async throws {
        sentTexts.append(text)
    }

    func sendData(_ data: Data) async throws {
        sentBinaries.append(data)
    }

    func receive() async throws -> BailianWebSocketFrame {
        precondition(!isReceiving, "Concurrent receive() calls are not supported")
        isReceiving = true
        var iterator = incomingIterator ?? incomingStream.makeAsyncIterator()
        incomingIterator = nil
        defer {
            incomingIterator = iterator
            isReceiving = false
        }
        guard let next = try await iterator.next() else {
            throw URLError(.cancelled)
        }
        return next
    }

    func pushText(_ text: String) {
        incomingContinuation.yield(.string(text))
    }

    func failReceive(_ error: Error) {
        incomingContinuation.finish(throwing: error)
    }

    func close() {
        closed = true
        if !keepIncomingOpenOnClose {
            incomingContinuation.finish()
        }
    }
}

private final class LoopbackHTTPRedirectPair: @unchecked Sendable {
    private let redirectListener: NWListener
    private let targetListener: NWListener
    private let queue = DispatchQueue(label: "poki-test-bailian-redirect")
    private let lock = NSLock()
    private var targetConnections = 0

    var redirectPort: UInt16 { redirectListener.port?.rawValue ?? 0 }
    var targetConnectionCount: Int { lock.withLock { targetConnections } }

    init() throws {
        let targetParams = NWParameters.tcp
        targetParams.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        targetListener = try NWListener(using: targetParams)

        let redirectParams = NWParameters.tcp
        redirectParams.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        redirectListener = try NWListener(using: redirectParams)

        let targetReady = DispatchSemaphore(value: 0)
        targetListener.stateUpdateHandler = { if case .ready = $0 { targetReady.signal() } }
        targetListener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.lock.withLock { self.targetConnections += 1 }
            connection.start(queue: self.queue)
            connection.cancel()
        }
        targetListener.start(queue: queue)
        guard targetReady.wait(timeout: .now() + 5) == .success else {
            throw URLError(.cannotConnectToHost)
        }

        let targetPort = targetListener.port?.rawValue ?? 0
        let redirectReady = DispatchSemaphore(value: 0)
        redirectListener.stateUpdateHandler = { if case .ready = $0 { redirectReady.signal() } }
        redirectListener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                let response = "HTTP/1.1 302 Found\r\nLocation: ws://127.0.0.1:\(targetPort)/api-ws/v1/inference\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
        }
        redirectListener.start(queue: queue)
        guard redirectReady.wait(timeout: .now() + 5) == .success else {
            targetListener.cancel()
            throw URLError(.cannotConnectToHost)
        }
    }

    deinit {
        stop()
    }

    func stop() {
        redirectListener.cancel()
        targetListener.cancel()
    }
}

final class BailianStreamingTranscriberTests: XCTestCase {
    func testBailianEndpointBuildsStrictWorkspaceURLAndRejectsUnofficialOrInjectedHosts() throws {
        let beijingURL = try BailianASREndpoint.url(region: .beijing, workspaceID: "llm-abc123")
        XCTAssertEqual(
            beijingURL.absoluteString,
            "wss://llm-abc123.cn-beijing.maas.aliyuncs.com/api-ws/v1/inference"
        )

        let singaporeURL = try BailianASREndpoint.url(region: .singapore, workspaceID: "ws-sg-01")
        XCTAssertEqual(
            singaporeURL.absoluteString,
            "wss://ws-sg-01.ap-southeast-1.maas.aliyuncs.com/api-ws/v1/inference"
        )

        let invalidWorkspaceIDs = [
            "",
            "   ",
            "-leading-dash",
            "trailing-dash-",
            "evil.example.com",
            "llm-123.evil.com",
            "llm-123@evil.com",
            "llm-123/path",
            "llm-123:8443",
            "llm-123?key=leak",
            "llm-123#frag",
            "llm 123",
            "trial",
            "token-plan",
            "coding",
            String(repeating: "a", count: 64),
        ]
        for candidate in invalidWorkspaceIDs {
            XCTAssertThrowsError(
                try BailianASREndpoint.url(region: .beijing, workspaceID: candidate),
                "Expected workspace ID '\(candidate)' to be rejected"
            ) { error in
                XCTAssertEqual(error as? BailianASRError, .invalidWorkspaceID)
            }
        }

        let secret = "test-bailian-token-98765"
        let config = BailianASRConfiguration(
            apiKey: secret,
            region: .beijing,
            workspaceID: "llm-prod01"
        )
        let request = try BailianASRProtocol.makeWebSocketRequest(configuration: config)
        XCTAssertEqual(
            request.url?.absoluteString,
            "wss://llm-prod01.cn-beijing.maas.aliyuncs.com/api-ws/v1/inference"
        )
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(secret)")
        XCTAssertFalse(request.url?.absoluteString.contains(secret) == true)
        XCTAssertFalse(config.description.contains(secret))
        XCTAssertFalse(config.debugDescription.contains(secret))
    }

    @MainActor
    func testBailianRunTaskPayloadAndPreStartPCMBufferOrdering() async throws {
        let transport = MockBailianWebSocketTransport()
        let taskID = "3756efcf-8388-41c8-832a-9a70bf046f55"
        let config = BailianASRConfiguration(
            apiKey: "test-bailian-key",
            region: .singapore,
            workspaceID: "llm-ws42",
            sampleRate: 16_000,
            maxSentenceSilenceMs: 450,
            heartbeat: true,
            languageHints: ["zh", "en", "ja", "ko", "fr"]
        )
        let transcriber = BailianStreamingTranscriber(
            configuration: config,
            taskID: taskID,
            transportFactory: { transport },
            sleep: { _ in try await Task.sleep(for: .seconds(60)) }
        )

        // Append > 5 s of PCM before start so the pre-start ring drops only the oldest audio.
        let oldestChunk = Data(repeating: 0x01, count: 100_000)
        let keptChunkA = Data(repeating: 0x02, count: 80_000)
        let keptChunkB = Data(repeating: 0x03, count: 80_000)
        transcriber.append(oldestChunk)
        transcriber.append(keptChunkA)
        transcriber.append(keptChunkB)

        var partials: [String] = []
        var finals: [String] = []
        var errors: [Error] = []

        try await transcriber.start(
            onPartial: { partials.append($0) },
            onFinal: { finals.append($0) },
            onError: { errors.append($0) }
        )

        XCTAssertEqual(
            transport.connectedRequest?.url?.absoluteString,
            "wss://llm-ws42.ap-southeast-1.maas.aliyuncs.com/api-ws/v1/inference"
        )
        XCTAssertEqual(transport.sentTexts.count, 1)
        // Strictly no binary PCM frames before task-started arrives.
        XCTAssertTrue(transport.sentBinaries.isEmpty)

        let runTaskData = try XCTUnwrap(transport.sentTexts.first?.data(using: .utf8))
        let runTaskJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: runTaskData) as? [String: Any])
        let header = try XCTUnwrap(runTaskJSON["header"] as? [String: Any])
        let payload = try XCTUnwrap(runTaskJSON["payload"] as? [String: Any])
        let parameters = try XCTUnwrap(payload["parameters"] as? [String: Any])

        XCTAssertEqual(header["action"] as? String, "run-task")
        XCTAssertEqual(header["task_id"] as? String, taskID)
        XCTAssertEqual(header["streaming"] as? String, "duplex")
        XCTAssertEqual(payload["task_group"] as? String, "audio")
        XCTAssertEqual(payload["task"] as? String, "asr")
        XCTAssertEqual(payload["function"] as? String, "recognition")
        XCTAssertEqual(payload["model"] as? String, "qwen-audio-3.1-asr-flash-streaming")
        XCTAssertEqual(parameters["format"] as? String, "pcm")
        XCTAssertEqual(parameters["sample_rate"] as? Int, 16_000)
        XCTAssertEqual(parameters["vad_model"] as? String, "near_meeting_16k")
        XCTAssertEqual(parameters["max_sentence_silence"] as? Int, 450)
        XCTAssertEqual(parameters["heartbeat"] as? Bool, true)
        // Official limit: at most 4 language_hints values.
        XCTAssertEqual(parameters["language_hints"] as? [String], ["zh", "en", "ja", "ko"])
        XCTAssertNotNil(payload["input"] as? [String: Any])

        // Once task-started arrives, buffered PCM flushes strictly as binary WebSocket frames in order.
        transport.pushText(BailianStreamingFixtures.taskStarted(taskID: taskID))
        let liveChunk = Data([0x10, 0x20, 0x30, 0x40])
        try await waitUntil { transport.sentBinaries.count == 2 }
        transcriber.append(liveChunk)
        try await waitUntil { transport.sentBinaries.count == 3 }

        XCTAssertEqual(transport.sentBinaries, [keptChunkA, keptChunkB, liveChunk])
        // Still only the single run-task text frame; audio never goes as Base64 JSON.
        XCTAssertEqual(transport.sentTexts.count, 1)
        XCTAssertTrue(partials.isEmpty)
        XCTAssertTrue(finals.isEmpty)
        XCTAssertTrue(errors.isEmpty)

        transcriber.cancel()
    }

    @MainActor
    func testBailianOfficialEventSequenceSkipsHeartbeatIgnoresStashAndEmitsFinalOnce() async throws {
        let transport = MockBailianWebSocketTransport()
        let taskID = "298e51eb-e65c-4b96-8528-e219bc39828b"
        let config = BailianASRConfiguration(
            apiKey: "test-bailian-key",
            region: .beijing,
            workspaceID: "llm-main"
        )
        let transcriber = BailianStreamingTranscriber(
            configuration: config,
            taskID: taskID,
            transportFactory: { transport },
            sleep: { _ in try await Task.sleep(for: .seconds(60)) }
        )

        var partials: [String] = []
        var finals: [String] = []
        var errors: [Error] = []

        try await transcriber.start(
            onPartial: { partials.append($0) },
            onFinal: { finals.append($0) },
            onError: { errors.append($0) }
        )

        transport.pushText(BailianStreamingFixtures.taskStarted(taskID: taskID))
        transport.pushText(BailianStreamingFixtures.sentenceBeginEmpty(taskID: taskID))
        transport.pushText(BailianStreamingFixtures.heartbeat(taskID: taskID))
        // Wrong task_id must be ignored.
        transport.pushText(BailianStreamingFixtures.partialResult(taskID: "other-task", text: "ignored"))
        // Partial with words.fixed = true must NOT finalize early, and sentence.text must win over output.text.
        transport.pushText(
            BailianStreamingFixtures.partialResult(
                taskID: taskID,
                text: "打开计算",
                outputTextOverride: "WRONG_OUTPUT_TEXT",
                fixedWords: true
            )
        )
        // Duplicate partial text should not spam repeated updates.
        transport.pushText(BailianStreamingFixtures.partialResult(taskID: taskID, text: "打开计算"))
        transport.pushText(BailianStreamingFixtures.partialResult(taskID: taskID, text: "打开计算器"))
        // Final sentence includes non-empty stash for sentence 2; stash must NOT be merged into final.
        transport.pushText(
            BailianStreamingFixtures.finalResult(
                taskID: taskID,
                sentenceID: 1,
                text: "打开计算器算五乘五",
                outputTextOverride: "WRONG_FINAL_OVERRIDE",
                stashText: "下一句预览"
            )
        )
        // Duplicate / late second sentence must be discarded after the single final emission.
        transport.pushText(
            BailianStreamingFixtures.finalResult(
                taskID: taskID,
                sentenceID: 2,
                text: "不该再提交的第二句"
            )
        )

        try await waitUntil { finals.count == 1 && transport.closed }

        XCTAssertEqual(partials, ["打开计算", "打开计算器"])
        XCTAssertEqual(finals, ["打开计算器算五乘五"])
        XCTAssertTrue(errors.isEmpty)
        XCTAssertEqual(transport.sentTexts.count, 2)

        let finishData = try XCTUnwrap(transport.sentTexts.last?.data(using: .utf8))
        let finishJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: finishData) as? [String: Any])
        let finishHeader = try XCTUnwrap(finishJSON["header"] as? [String: Any])
        XCTAssertEqual(finishHeader["action"] as? String, "finish-task")
        XCTAssertEqual(finishHeader["task_id"] as? String, taskID)
        XCTAssertEqual(finishHeader["streaming"] as? String, "duplex")
    }

    @MainActor
    func testBailianFinishTaskWaitsForTrailingFinalSentenceAndNeverExecutesUnfinalizedPartial() async throws {
        // Case A: finish() sends finish-task and receives trailing sentence_end=true before task-finished.
        let transportA = MockBailianWebSocketTransport()
        let taskIDA = "4c80fbba-c6ae-4695-b06e-d1ba97da97ad"
        let config = BailianASRConfiguration(
            apiKey: "test-bailian-key",
            region: .beijing,
            workspaceID: "llm-main"
        )
        let transcriberA = BailianStreamingTranscriber(
            configuration: config,
            taskID: taskIDA,
            transportFactory: { transportA },
            sleep: { _ in try await Task.sleep(for: .seconds(60)) }
        )

        var finalsA: [String] = []
        var errorsA: [Error] = []
        try await transcriberA.start(
            onPartial: { _ in },
            onFinal: { finalsA.append($0) },
            onError: { errorsA.append($0) }
        )
        transportA.pushText(BailianStreamingFixtures.taskStarted(taskID: taskIDA))
        transcriberA.append(Data(repeating: 0x05, count: 3_200))
        transcriberA.finish()

        try await waitUntil { transportA.sentTexts.count == 2 }
        // Server delivers final sentence after finish-task, then task-finished.
        transportA.pushText(BailianStreamingFixtures.finalResult(taskID: taskIDA, text: "打开微信"))
        transportA.pushText(BailianStreamingFixtures.taskFinished(taskID: taskIDA))
        try await waitUntil { finalsA.count == 1 && transportA.closed }

        XCTAssertEqual(finalsA, ["打开微信"])
        XCTAssertTrue(errorsA.isEmpty)

        // Case B: task-finished arrives with only a partial and no sentence_end=true -> no final execution.
        let transportB = MockBailianWebSocketTransport()
        let taskIDB = "d3329aa4-1edf-46f7-8991-7f96b83c94ca"
        let transcriberB = BailianStreamingTranscriber(
            configuration: config,
            taskID: taskIDB,
            transportFactory: { transportB },
            sleep: { _ in try await Task.sleep(for: .seconds(60)) }
        )

        var partialsB: [String] = []
        var finalsB: [String] = []
        var errorsB: [Error] = []
        try await transcriberB.start(
            onPartial: { partialsB.append($0) },
            onFinal: { finalsB.append($0) },
            onError: { errorsB.append($0) }
        )
        transportB.pushText(BailianStreamingFixtures.taskStarted(taskID: taskIDB))
        transportB.pushText(BailianStreamingFixtures.partialResult(taskID: taskIDB, text: "未说完"))
        transcriberB.finish()
        try await waitUntil { transportB.sentTexts.count == 2 }
        transportB.pushText(BailianStreamingFixtures.taskFinished(taskID: taskIDB))
        try await waitUntil { transportB.closed }

        XCTAssertEqual(partialsB, ["未说完"])
        XCTAssertTrue(finalsB.isEmpty)
        XCTAssertTrue(errorsB.isEmpty)
    }

    @MainActor
    func testBailianRejectsIncompatibleQwen3RealtimeEvents() async throws {
        let incompatibleFrames = [
            (BailianStreamingFixtures.incompatibleQwen3RealtimeSessionCreated, "session.created"),
            (BailianStreamingFixtures.incompatibleQwen3RealtimeDelta, "conversation.item.input_audio_transcription.delta"),
            (BailianStreamingFixtures.incompatibleQwen3RealtimeCompleted, "conversation.item.input_audio_transcription.completed"),
        ]

        for (frame, expectedType) in incompatibleFrames {
            let transport = MockBailianWebSocketTransport()
            let config = BailianASRConfiguration(
                apiKey: "test-bailian-key",
                region: .beijing,
                workspaceID: "llm-main"
            )
            let transcriber = BailianStreamingTranscriber(
                configuration: config,
                taskID: "task-mismatch",
                transportFactory: { transport },
                sleep: { _ in try await Task.sleep(for: .seconds(60)) }
            )

            var partials: [String] = []
            var finals: [String] = []
            var errors: [Error] = []
            try await transcriber.start(
                onPartial: { partials.append($0) },
                onFinal: { finals.append($0) },
                onError: { errors.append($0) }
            )

            transport.pushText(frame)
            try await waitUntil { errors.count == 1 && transport.closed }

            XCTAssertTrue(partials.isEmpty)
            XCTAssertTrue(finals.isEmpty)
            XCTAssertEqual(errors.first as? BailianASRError, .protocolMismatch(expectedType))
        }
    }

    @MainActor
    func testBailianCancelDiscardsLatePartialFinalAndFailureEvents() async throws {
        let transport = MockBailianWebSocketTransport()
        transport.keepIncomingOpenOnClose = true
        let taskID = "eac269a3-a31d-417a-979d-51066926d8a6"
        let config = BailianASRConfiguration(
            apiKey: "test-bailian-key",
            region: .beijing,
            workspaceID: "llm-main"
        )
        let transcriber = BailianStreamingTranscriber(
            configuration: config,
            taskID: taskID,
            transportFactory: { transport },
            sleep: { _ in try await Task.sleep(for: .seconds(60)) }
        )

        var partials: [String] = []
        var finals: [String] = []
        var errors: [Error] = []
        try await transcriber.start(
            onPartial: { partials.append($0) },
            onFinal: { finals.append($0) },
            onError: { errors.append($0) }
        )

        transport.pushText(BailianStreamingFixtures.taskStarted(taskID: taskID))
        transport.pushText(BailianStreamingFixtures.partialResult(taskID: taskID, text: "取消前预览"))
        try await waitUntil { partials == ["取消前预览"] }

        transcriber.cancel()
        XCTAssertTrue(transport.closed)

        // Late events arriving after cancel must be completely ignored.
        transport.pushText(BailianStreamingFixtures.partialResult(taskID: taskID, text: "迟到预览"))
        transport.pushText(BailianStreamingFixtures.finalResult(taskID: taskID, text: "迟到整句"))
        transport.pushText(BailianStreamingFixtures.taskFailed(taskID: taskID, errorCode: "ERR", errorMessage: "late failure"))
        transport.failReceive(URLError(.networkConnectionLost))
        await Task.yield()
        await Task.yield()

        XCTAssertEqual(partials, ["取消前预览"])
        XCTAssertTrue(finals.isEmpty)
        XCTAssertTrue(errors.isEmpty)
    }

    @MainActor
    func testBailianTaskFailedTimeoutAndUnauthorizedRedactAPIKey() async throws {
        let secret = "test-bailian-redaction-xyz999"
        let config = BailianASRConfiguration(
            apiKey: secret,
            region: .beijing,
            workspaceID: "llm-main"
        )

        // 1. task-failed must redact any echoed secret or Bearer token and fire onError once.
        let transportFailed = MockBailianWebSocketTransport()
        transportFailed.keepIncomingOpenOnClose = true
        let taskID = "9272a5a2-8df4-4f2d-af0e-e544c17f3e42"
        let transcriberFailed = BailianStreamingTranscriber(
            configuration: config,
            taskID: taskID,
            transportFactory: { transportFailed },
            sleep: { _ in try await Task.sleep(for: .seconds(60)) }
        )
        var failedErrors: [Error] = []
        try await transcriberFailed.start(
            onPartial: { _ in },
            onFinal: { _ in },
            onError: { failedErrors.append($0) }
        )
        transportFailed.pushText(
            BailianStreamingFixtures.taskFailed(
                taskID: taskID,
                errorCode: "UNSUPPORTED_FORMAT",
                errorMessage: "Rejected Bearer \(secret) for key \(secret)"
            )
        )
        try await waitUntil { failedErrors.count == 1 && transportFailed.closed }
        // Subsequent error frames or transport disconnect must never trigger a second onError.
        transportFailed.pushText(
            BailianStreamingFixtures.taskFailed(taskID: taskID, errorCode: "SECOND", errorMessage: "duplicate")
        )
        transportFailed.failReceive(URLError(.networkConnectionLost))
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(failedErrors.count, 1)
        let upstreamError = try XCTUnwrap(failedErrors.first as? BailianASRError)
        if case .upstream(let code, let message) = upstreamError {
            XCTAssertEqual(code, "UNSUPPORTED_FORMAT")
            XCTAssertFalse(message.contains(secret))
            XCTAssertFalse(upstreamError.localizedDescription.contains(secret))
        } else {
            XCTFail("Expected upstream BailianASRError, got \(upstreamError)")
        }

        // 2. Missing task-started triggers deterministic timeout via injected clock without real sleep.
        let transportTimeout = MockBailianWebSocketTransport()
        var triggerTimeout: CheckedContinuation<Void, Error>?
        let transcriberTimeout = BailianStreamingTranscriber(
            configuration: config,
            taskID: "timeout-task",
            taskStartTimeout: .seconds(10),
            transportFactory: { transportTimeout },
            sleep: { _ in
                try await withCheckedThrowingContinuation { continuation in
                    triggerTimeout = continuation
                }
            }
        )
        var timeoutErrors: [Error] = []
        try await transcriberTimeout.start(
            onPartial: { _ in },
            onFinal: { _ in },
            onError: { timeoutErrors.append($0) }
        )
        try await waitUntil { triggerTimeout != nil }
        triggerTimeout?.resume()
        try await waitUntil { timeoutErrors.count == 1 && transportTimeout.closed }
        XCTAssertEqual(timeoutErrors.first as? BailianASRError, .taskStartTimedOut)

        // 3. Handshake HTTP 401 maps to .unauthorized(statusCode: 401) and never leaks secret.
        let transport401 = MockBailianWebSocketTransport()
        transport401.lastHTTPStatusCode = 401
        transport401.connectError = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorBadServerResponse,
            userInfo: [NSLocalizedDescriptionKey: "HTTP 401 with Bearer \(secret)"]
        )
        let transcriber401 = BailianStreamingTranscriber(
            configuration: config,
            taskID: "auth-401",
            transportFactory: { transport401 }
        )
        do {
            try await transcriber401.start(onPartial: { _ in }, onFinal: { _ in }, onError: { _ in })
            XCTFail("Expected unauthorized failure")
        } catch let error as BailianASRError {
            XCTAssertEqual(error, .unauthorized(statusCode: 401))
            XCTAssertFalse(error.localizedDescription.contains(secret))
        }
    }

    @MainActor
    func testURLSessionBailianTransportRefusesHTTPRedirectWithoutLeakingAuthorizationHeader() async throws {
        let pair = try LoopbackHTTPRedirectPair()
        defer { pair.stop() }

        let transport = URLSessionBailianWebSocketTransport()
        defer { transport.close() }

        var request = URLRequest(
            url: try XCTUnwrap(URL(string: "ws://127.0.0.1:\(pair.redirectPort)/api-ws/v1/inference")),
            timeoutInterval: 5
        )
        request.setValue("Bearer test-redirect-guard-token", forHTTPHeaderField: "Authorization")

        try await transport.connect(request: request)
        do {
            _ = try await transport.receive()
            XCTFail("Expected redirected WebSocket handshake to fail without following 302")
        } catch {
            // Expected: redirect refused, handshake fails.
        }

        XCTAssertTrue(transport.didRejectRedirect)
        XCTAssertEqual(transport.lastHTTPStatusCode, 302)
        XCTAssertEqual(pair.targetConnectionCount, 0)
    }

    @MainActor
    private func waitUntil(
        timeout: Duration = .seconds(2),
        condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now >= deadline {
                XCTFail("Timed out waiting for test condition")
                return
            }
            await Task.yield()
        }
    }
}
