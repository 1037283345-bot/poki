import AVFoundation
import Foundation
import Speech
import Synchronization
import XCTest
@testable import Poki

@MainActor
private final class MockFastVoiceWebSocketTransport: FastVoiceWebSocketTransport {
    var connectedRequest: URLRequest?
    var sentTexts: [String] = []
    var sentBinaries: [Data] = []
    var closed = false
    /// When true, `close()` does not finish the incoming stream immediately so tests can
    /// verify that in-flight late frames delivered after cancel/error are discarded by production code.
    var keepIncomingOpenOnClose = false

    private let incomingStream: AsyncThrowingStream<FastVoiceWebSocketMessage, Error>
    private var incomingContinuation: AsyncThrowingStream<FastVoiceWebSocketMessage, Error>.Continuation
    private var incomingIterator: AsyncThrowingStream<FastVoiceWebSocketMessage, Error>.AsyncIterator?
    private var isReceiving = false
    private var connectGate: CheckedContinuation<Void, Never>?
    var suspendConnect = false

    var isConnectSuspended: Bool { connectGate != nil }

    init() {
        var cont: AsyncThrowingStream<FastVoiceWebSocketMessage, Error>.Continuation!
        incomingStream = AsyncThrowingStream { cont = $0 }
        incomingContinuation = cont
    }

    func connect(request: URLRequest) async throws {
        connectedRequest = request
        if suspendConnect {
            await withCheckedContinuation { continuation in
                connectGate = continuation
            }
        }
    }

    func releaseConnect() {
        connectGate?.resume()
        connectGate = nil
    }

    func sendText(_ text: String) async throws {
        sentTexts.append(text)
    }

    func sendData(_ data: Data) async throws {
        sentBinaries.append(data)
    }

    func receive() async throws -> FastVoiceWebSocketMessage {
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

    func push(_ text: String) {
        incomingContinuation.yield(.string(text))
    }

    func failIncoming(_ error: Error) {
        incomingContinuation.finish(throwing: error)
    }

    func close() {
        closed = true
        if !keepIncomingOpenOnClose {
            incomingContinuation.finish()
        }
    }
}

@MainActor
private final class MockFastVoiceSystemRecognizer: FastVoiceSystemRecognizerTransport {
    var startedLocale: Locale?
    var appendedChunks: [(Data, Double)] = []
    var endAudioCount = 0
    var cancelCount = 0

    private var onResult: (@MainActor (String, Bool) -> Void)?
    private var onError: (@MainActor (Error) -> Void)?

    func start(
        locale: Locale,
        onResult: @escaping @MainActor (String, Bool) -> Void,
        onError: @escaping @MainActor (Error) -> Void
    ) async throws {
        startedLocale = locale
        self.onResult = onResult
        self.onError = onError
    }

    func appendPCM16(_ data: Data, sampleRate: Double) {
        appendedChunks.append((data, sampleRate))
    }

    func endAudio() {
        endAudioCount += 1
    }

    func cancel() {
        cancelCount += 1
    }

    func emitResult(_ text: String, isFinal: Bool = false) {
        onResult?(text, isFinal)
    }

    func emitError(_ error: Error) {
        onError?(error)
    }
}

final class FastVoiceTranscriberTests: XCTestCase {
    @MainActor
    func testSonioxNeverCarriesAnUnconfirmedPrefixAcrossAnEndpointOrStreamEnd() async throws {
        for boundary in ["<end>", "<fin>", "finished", "none"] {
            let transport = MockFastVoiceWebSocketTransport()
            var finals: [String] = []
            var errors: [Error] = []
            let transcriber = FastVoiceTranscriber(
                apiKey: "test-key", webSocketFactory: { transport },
                onPartial: { _ in }, onFinal: { finals.append($0) }, onError: { errors.append($0) }
            )
            defer { transcriber.cancel() }
            try await transcriber.start()
            transport.push(#"{"tokens":[{"text":"打开","is_final":true},{"text":"照片","is_final":false}]}"#)
            if boundary == "finished" {
                transport.push(#"{"tokens":[],"finished":true}"#)
            } else if boundary != "none" {
                transport.push(#"{"tokens":[{"text":"\#(boundary)","is_final":true}]}"#)
            }
            transport.push(#"{"tokens":[{"text":"相册","is_final":true},{"text":"<end>","is_final":true}]}"#)
            try await waitUntilCondition { transport.closed }
            if boundary == "finished" {
                XCTAssertTrue(finals.isEmpty)
                XCTAssertEqual(errors.count, 1)
            } else {
                XCTAssertEqual(finals, [boundary == "none" ? "打开相册" : "相册"], boundary)
                XCTAssertTrue(errors.isEmpty)
            }
        }
    }

    @MainActor
    func testSonioxRejectsContradictoryWordTimesWithoutLosingConfirmedText() async throws {
        for (words, expected) in [
            (#"{"text":"A","is_final":true,"start_ms":180,"end_ms":90}"#, "A"),
            (#"{"text":"A","is_final":true,"end_ms":240},{"text":"B","is_final":true},{"text":"C","is_final":true,"end_ms":90}"#, "ABC"),
        ] {
            let transport = MockFastVoiceWebSocketTransport()
            var finals: [String] = []
            var transcriber: FastVoiceTranscriber!
            transcriber = FastVoiceTranscriber(
                apiKey: "test-key", webSocketFactory: { transport }, onPartial: { _ in },
                onFinal: { text in
                    finals.append(text)
                    XCTAssertNil(transcriber.takeNextUtterancePCM())
                },
                onError: { _ in XCTFail("Unexpected failure") }
            )
            defer { transcriber.cancel() }
            try await transcriber.start()
            transcriber.append(Data(repeating: 1, count: 9_600))
            try await waitUntilCondition { !transport.sentBinaries.isEmpty }
            transport.push(#"{"tokens":[\#(words),{"text":"<end>","is_final":true},{"text":"D","start_ms":100,"is_final":false}]}"#)
            try await waitUntilCondition { transport.closed }
            XCTAssertEqual(finals, [expected])
        }
    }

    @MainActor
    func testSonioxDrainsSixBuffered100msChunksAndSendsSingleLiveChunksWithoutWaiting() async throws {
        for buffered in [false, true] {
            let transport = MockFastVoiceWebSocketTransport()
            var finals: [String] = []
            let transcriber = FastVoiceTranscriber(
                apiKey: "test-key", webSocketFactory: { transport },
                onPartial: { _ in }, onFinal: { finals.append($0) },
                onError: { _ in XCTFail("Unexpected failure") }
            )
            defer { transcriber.cancel() }
            let chunks = (0..<6).map { Data(repeating: UInt8($0), count: 3_200) }
            if buffered {
                for chunk in chunks { transcriber.append(chunk) }
            }
            try await transcriber.start()
            if buffered {
                try await waitUntilCondition { transport.sentBinaries.reduce(0) { $0 + $1.count } >= 19_200 }
                XCTAssertEqual(transport.sentBinaries.reduce(Data(), +), chunks.reduce(Data(), +))
                XCTAssertEqual(transport.sentBinaries.count, 3)
                XCTAssertTrue(transport.sentBinaries.allSatisfy { $0.count <= 6_400 })
            }
            for live in [Data(repeating: 6, count: 3_200), Data(repeating: 7, count: 640)] {
                transcriber.append(live)
                try await waitUntilCondition { transport.sentBinaries.last == live }
            }
            transport.push(#"{"tokens":[{"text":"返回","is_final":true},{"text":"<end>","is_final":true}]}"#)
            try await waitUntilCondition { transport.closed }
            XCTAssertEqual(finals, ["返回"])
        }
    }

    func testSonioxTimingExcludesStandbyAndTracksFinalWordAcrossFrames() {
        var parser = SonioxStreamParser()
        _ = parser.consume(jsonText: #"{"tokens":[],"total_audio_proc_ms":4800}"#, audioPositionMs: 5_000)
        XCTAssertEqual(parser.timing, .init())
        _ = parser.consume(jsonText: #"""
        {"tokens":[{"text":"打开","is_final":false,"start_ms":5000,"end_ms":5200}]}
        """#, audioPositionMs: 5_300)
        _ = parser.consume(jsonText: #"""
        {"tokens":[{"text":"打开","is_final":true,"start_ms":5000,"end_ms":5250},
                   {"text":"照片","is_final":false,"start_ms":6300,"end_ms":6500}]}
        """#, audioPositionMs: 6_600)
        let words = parser.consume(jsonText: #"""
        {"tokens":[{"text":"相册","is_final":true,"start_ms":6150,"end_ms":6400}]}
        """#, audioPositionMs: 6_800)
        XCTAssertNil(words.finalText)
        let endpoint = parser.consume(jsonText: #"""
        {"tokens":[{"text":"<end>","is_final":true}],"total_audio_proc_ms":7400}
        """#, audioPositionMs: 7_600)
        XCTAssertEqual(endpoint.finalText, "打开相册")
        XCTAssertEqual(parser.timing, .init(
            firstTokenMs: 300, longestGapMs: 900, lastWordToFinalMs: 1_200, processedTailMs: 1_000
        ))
    }

    @MainActor
    func testSonioxRejectsUntrustedOrStaleAudioBoundaries() async throws {
        for (start, end, age) in [
            ("null", 150, 0), ("true", 150, 0), ("140", 150, 0), ("150", 150, 0),
            ("110", 80, 0), ("300", 150, 0), ("200", 150, 1_501),
        ] {
            let transport = MockFastVoiceWebSocketTransport()
            let clock = Mutex(ContinuousClock.now)
            var transcriber: FastVoiceTranscriber!
            transcriber = FastVoiceTranscriber(
                apiKey: "test-key", webSocketFactory: { transport }, now: { clock.withLock { $0 } },
                onPartial: { _ in },
                onFinal: { _ in XCTAssertNil(transcriber.takeNextUtterancePCM(), "start=\(start), end=\(end), age=\(age)") },
                onError: { _ in XCTFail("Unexpected failure") }
            )
            defer { transcriber.cancel() }
            try await transcriber.start()
            transcriber.append(Data(repeating: 1, count: 9_600))
            try await waitUntilCondition { !transport.sentBinaries.isEmpty }
            clock.withLock { $0 += .milliseconds(age) }
            transport.push(#"""
            {"tokens":[
                {"text":"打开","is_final":true,"end_ms":120},
                {"text":"照片","is_final":true,"end_ms":\#(end)},
                {"text":"<end>","is_final":true},
                {"text":"打开","is_final":false,"start_ms":\#(start)}
            ]}
            """#)
            try await waitUntilCondition { transport.closed }
        }
    }

    @MainActor
    func testSonioxHandsOffOnlyNextAudioOnceAcrossThreeTurns() async throws {
        let first = Data(repeating: 1, count: 3_200)
        let second = Data(repeating: 2, count: 3_200)
        let third = Data(repeating: 3, count: 3_200)
        let frames = [
            #"""
            {"tokens":[
                {"text":"打开微信","end_ms":90,"is_final":true},{"text":"<end>","is_final":true},
                {"text":"打开","start_ms":100,"is_final":true},{"text":"相","start_ms":140,"is_final":false}
            ]}
            """#,
            #"""
            {"tokens":[
                {"text":"打开相册","end_ms":90,"is_final":true},{"text":"<end>","is_final":true},
                {"text":"打开","start_ms":100,"is_final":false}
            ]}
            """#,
            #"{"tokens":[{"text":"打开ChatGPT","is_final":true},{"text":"<end>","is_final":true}]}"#,
        ]
        var finals: [String] = []
        var audio: Data? = first + second + third
        for (index, frame) in frames.enumerated() {
            let transport = MockFastVoiceWebSocketTransport()
            transport.keepIncomingOpenOnClose = true
            let session = FastVoiceSonioxSession(apiKey: "test-key", webSocketFactory: { transport })
            var transcriber: FastVoiceTranscriber!
            transcriber = FastVoiceTranscriber(
                session: session, onPartial: { _ in },
                onFinal: { text in
                    finals.append(text)
                    audio = transcriber.takeNextUtterancePCM()
                    XCTAssertNil(transcriber.takeNextUtterancePCM())
                },
                onError: { _ in XCTFail("Unexpected failure") }
            )
            defer { transcriber.cancel() }
            let input = try XCTUnwrap(audio)
            XCTAssertEqual(input, [first + second + third, second + third, third][index])
            transcriber.append(input)
            try await transcriber.start()
            try await waitUntilCondition { transport.sentBinaries == [input] }
            transport.push(frame)
            transport.push(frame)
            try await waitUntilCondition { transport.closed }
            transport.push(frames[0])
            XCTAssertNil(transcriber.takeNextUtterancePCM())
        }
        XCTAssertNil(audio)
        XCTAssertEqual(finals, ["打开微信", "打开相册", "打开ChatGPT"])
    }

    func testSonioxDoesNotFinalizeUnconfirmedWordsOrAnIncompletePrefix() {
        for ending in [
            #",{"text":"<end>","is_final":true}]}"#,
            #",{"text":"<fin>","is_final":true}]}"#,
            #"],"finished":true}"#,
        ] {
            var parser = SonioxStreamParser()
            let prefix = #"{"tokens":[{"text":"打开","is_final":true},{"text":"照片","is_final":false}"#
            let update = parser.consume(jsonText: prefix + ending)
            XCTAssertEqual(update.partial, "打开照片")
            XCTAssertNil(update.finalText)
        }

        var parser = SonioxStreamParser()
        _ = parser.consume(jsonText: #"{"tokens":[{"text":"打开","is_final":true},{"text":"照片","is_final":false}]}"#)
        let closed = parser.consume(jsonText: #"{"tokens":[],"finished":true}"#)
        XCTAssertNil(closed.finalText)
    }

    @MainActor
    func testSonioxOnlyCommitsTheFirstCompleteUtteranceInOneFrame() async throws {
        let transport = MockFastVoiceWebSocketTransport()
        var partials: [String] = []
        var finals: [String] = []
        let transcriber = FastVoiceTranscriber(
            apiKey: "test-key", webSocketFactory: { transport },
            onPartial: { partials.append($0) }, onFinal: { finals.append($0) },
            onError: { _ in XCTFail("Unexpected failure") }
        )
        defer { transcriber.cancel() }
        try await transcriber.start()
        transport.push(#"{"tokens":[{"text":"打开相册","is_final":true},{"text":"找","is_final":false}]}"#)
        try await waitUntilCondition { !partials.isEmpty }
        XCTAssertTrue(finals.isEmpty)
        transport.push(#"""
        {"tokens":[
            {"text":"找昨天的照片","is_final":true},{"text":"<end>","is_final":true},
            {"text":"打开","is_final":true},{"text":"ChatGPT","is_final":false}
        ]}
        """#)
        try await waitUntilCondition { transport.closed }
        XCTAssertEqual(partials, ["打开相册找", "打开相册找昨天的照片"])
        XCTAssertEqual(finals, ["打开相册找昨天的照片"])
    }

    @MainActor
    func testSlowSonioxHandshakePreservesTheFirstUtteranceForTheEntireDeadline() async throws {
        let transport = MockFastVoiceWebSocketTransport()
        transport.suspendConnect = true
        let transcriber = FastVoiceTranscriber(
            apiKey: "test-key", webSocketFactory: { transport },
            onPartial: { _ in }, onFinal: { _ in }, onError: { _ in XCTFail("Unexpected failure") }
        )
        defer { transcriber.cancel() }
        let start = Task { try await transcriber.start() }
        try await waitUntilCondition { transport.isConnectSuspended }
        let request = try XCTUnwrap(transport.connectedRequest)
        XCTAssertEqual(request.timeoutInterval, 15)
        let utterance = Data(repeating: 0x20, count: 32_000)
        transcriber.append(utterance)
        for _ in 1..<15 { transcriber.append(Data(repeating: 0, count: 32_000)) }
        transport.releaseConnect()
        try await start.value
        transcriber.append(Data([1, 0]))
        try await waitUntilCondition { transport.sentBinaries.last?.count == 2 }
        XCTAssertEqual(transport.sentBinaries.count, 16)
        XCTAssertTrue(transport.sentBinaries.first == utterance)
    }

    @MainActor
    func testStalledSonioxHandshakeFailsOnceAndNeverSendsBufferedSpeechAfterTimeout() async throws {
        let transport = MockFastVoiceWebSocketTransport()
        transport.suspendConnect = true
        var errors: [Error] = []
        let transcriber = FastVoiceTranscriber(
            apiKey: "test-key", webSocketFactory: { transport }, sleep: { _ in },
            onPartial: { _ in XCTFail("Unexpected partial") }, onFinal: { _ in XCTFail("Unexpected final") },
            onError: { errors.append($0) }
        )
        defer { transcriber.cancel() }
        transcriber.append(Data([1, 2]))
        let start = Task { try await transcriber.start() }
        try await waitUntilCondition { transport.isConnectSuspended && transport.closed }
        transport.releaseConnect()
        try await start.value
        XCTAssertTrue(transport.sentTexts.isEmpty && transport.sentBinaries.isEmpty)
        XCTAssertEqual(errors.count, 1)
        guard case .upstream(let code, _) = errors.first as? FastVoiceTranscriberError else {
            return XCTFail("Expected a handshake timeout")
        }
        XCTAssertEqual(code, NSURLErrorTimedOut)
    }

    @MainActor
    func testSonioxStandbyKeepsListeningAfterEmptyFrameOrAmbientNoise() async throws {
        for scenario in ["ambient", "spikes", "frameBefore", "frameAfter"] {
            let transport = MockFastVoiceWebSocketTransport()
            var errors: [Error] = []
            var partials: [String] = []
            let transcriber = FastVoiceTranscriber(
                apiKey: "test-key", webSocketFactory: { transport },
                sleep: { _ in try await Task.sleep(for: .milliseconds(120)) },
                onPartial: { partials.append($0) }, onFinal: { _ in }, onError: { errors.append($0) }
            )
            defer { transcriber.cancel() }
            try await transcriber.start()
            let heartbeat = #"{"tokens":[],"total_audio_proc_ms":300}"#
            if scenario == "frameBefore" { transport.push(heartbeat) }
            var chunk = Data(repeating: scenario == "ambient" ? 2 : 0, count: 1024)
            if scenario == "spikes" { chunk[1] = 100 }
            if scenario.hasPrefix("frame") { chunk = Data(repeating: 0x20, count: 1024) }
            for _ in 0..<10 { transcriber.append(chunk) }
            try await waitUntilCondition { transport.sentBinaries.reduce(0) { $0 + $1.count } == 10 * chunk.count }
            if scenario == "frameAfter" { transport.push(heartbeat) }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertTrue(errors.isEmpty, scenario)
            XCTAssertFalse(transport.closed, scenario)
            guard !transport.closed else { continue }
            transport.push(#"{"tokens":[{"text":"下一句","is_final":false}]}"#)
            try await waitUntilCondition { partials == ["下一句"] }
        }
    }

    @MainActor
    func testSonioxNoResponseAfterVoicedAudioAndTransportFailureKeepErrorCodes() async throws {
        for timeout in [false, true] {
            let transport = MockFastVoiceWebSocketTransport()
            var errors: [Error] = []
            let transcriber = FastVoiceTranscriber(
                apiKey: "test-key", webSocketFactory: { transport }, sleep: { _ in },
                onPartial: { _ in }, onFinal: { _ in XCTFail("No transcript was returned") },
                onError: { errors.append($0) }
            )
            defer { transcriber.cancel() }
            try await transcriber.start()
            transcriber.append(Data(repeating: 0, count: 8_000))
            try await waitUntilCondition { !transport.sentBinaries.isEmpty }
            await Task.yield()
            XCTAssertFalse(transport.closed, "Quiet standby must not time out")
            if timeout {
                transcriber.append(Data(repeating: 0x20, count: 16_000))
            } else {
                transport.failIncoming(URLError(.networkConnectionLost))
            }
            try await waitUntilCondition { transport.closed }
            XCTAssertEqual(errors.count, 1)
            guard case .upstream(let code, _) = errors.first as? FastVoiceTranscriberError else {
                XCTFail("Expected a coded connection error")
                continue
            }
            XCTAssertEqual(code, timeout ? NSURLErrorTimedOut : NSURLErrorNetworkConnectionLost)
        }
    }

    @MainActor
    func testSonioxConfigRequestAndPreConnectPCMOrdering() async throws {
        let transport = MockFastVoiceWebSocketTransport()
        transport.suspendConnect = true

        var partials: [String] = []
        var finals: [String] = []
        var errors: [Error] = []

        let secret = "test-soniox-key"
        let transcriber = FastVoiceTranscriber(
            apiKey: secret,
            languageHints: ["zh", "en"],
            webSocketFactory: { transport },
            onPartial: { partials.append($0) },
            onFinal: { finals.append($0) },
            onError: { errors.append($0) }
        )
        XCTAssertEqual(transcriber.backend, .soniox)

        let chunks = (0..<20).map { Data(repeating: UInt8($0), count: 640) }
        let buffered = chunks.reduce(Data(), +)
        let chunk3 = Data([9, 10, 11, 12])

        // Buffer PCM while handshake is deterministically suspended.
        let startTask = Task { @MainActor in
            try await transcriber.start()
        }
        try await waitUntilCondition { transport.isConnectSuspended }
        for chunk in chunks { transcriber.append(chunk) }

        transport.releaseConnect()
        try await startTask.value

        // Verify public endpoint, Bearer auth header, and no api_key in JSON body.
        let request = try XCTUnwrap(transport.connectedRequest)
        XCTAssertEqual(request.url, URL(string: "wss://stt-rt.soniox.com/transcribe-websocket"))
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(secret)")

        let configText = try XCTUnwrap(transport.sentTexts.first)
        XCTAssertFalse(configText.contains(secret), "API key must travel in Authorization header, not JSON config")
        XCTAssertFalse(configText.contains("api_key"))
        let config = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(configText.utf8)) as? [String: Any]
        )
        XCTAssertEqual(config["model"] as? String, "stt-rt-v6")
        XCTAssertEqual(config["audio_format"] as? String, "pcm_s16le")
        XCTAssertEqual(config["sample_rate"] as? Int, 16_000)
        XCTAssertEqual(config["num_channels"] as? Int, 1)
        XCTAssertEqual(config["enable_endpoint_detection"] as? Bool, true)
        XCTAssertEqual(config["max_endpoint_delay_ms"] as? Int, 1400)
        XCTAssertEqual(config["endpoint_latency_adjustment_level"] as? Int, 0)
        XCTAssertEqual(config["endpoint_sensitivity"] as? Double, -0.25)
        XCTAssertEqual(config["language_hints"] as? [String], ["zh", "en"])
        let context = try XCTUnwrap(config["context"] as? [String: Any])
        XCTAssertEqual(
            context["terms"] as? [String],
            ["Poki", "小红书", "微信", "大众点评", "文件传输助手", "计算器", "相册", "照片", "ChatGPT"]
        )

        try await waitUntilCondition { transport.sentBinaries.reduce(0) { $0 + $1.count } >= buffered.count }
        XCTAssertEqual(transport.sentBinaries.reduce(Data(), +), buffered)
        XCTAssertEqual(transport.sentBinaries.count, 2)
        XCTAssertTrue(transport.sentBinaries.allSatisfy { $0.count <= 6_400 })
        transcriber.append(chunk3)
        try await waitUntilCondition { transport.sentBinaries.last == chunk3 }

        // Stream provisional tokens, then final + <end>, plus a duplicate finished frame.
        transport.push(#"{"tokens":[{"text":"打开","is_final":true},{"text":"计算","is_final":false}]}"#)
        transport.push(#"{"tokens":[{"text":"计算器","is_final":true},{"text":"<end>","is_final":true}]}"#)
        transport.push(#"{"tokens":[],"finished":true}"#)
        try await waitUntilCondition { finals.count == 1 && transport.closed }

        XCTAssertEqual(partials, ["打开计算", "打开计算器"])
        XCTAssertEqual(finals, ["打开计算器"], "Endpoint must emit final transcript exactly once")
        XCTAssertTrue(errors.isEmpty)
        XCTAssertTrue(transport.closed)
    }

    @MainActor
    func testSonioxManualFinalizeErrorRedactionAndCancelIsolation() async throws {
        // 1. Manual finalize emits {"type":"finalize"} and settles on <fin>.
        let finalizeTransport = MockFastVoiceWebSocketTransport()
        var finals: [String] = []
        let finalizeTranscriber = FastVoiceTranscriber(
            apiKey: "test-finalize-key",
            webSocketFactory: { finalizeTransport },
            onPartial: { _ in },
            onFinal: { finals.append($0) },
            onError: { XCTFail("Unexpected error: \($0)") }
        )
        try await finalizeTranscriber.start()
        finalizeTranscriber.finish()
        try await waitUntilCondition { finalizeTransport.sentTexts.contains(#"{"type":"finalize"}"#) }
        finalizeTransport.push(#"{"tokens":[{"text":"返回上一页","is_final":true},{"text":"<fin>","is_final":true}]}"#)
        try await waitUntilCondition { finals == ["返回上一页"] }
        XCTAssertEqual(finals, ["返回上一页"])

        // 2. Upstream error echoing the key is redacted and emits onError strictly once,
        //    even if the underlying receive loop subsequently throws on close.
        let secret = "test-redacted-token"
        let errorTransport = MockFastVoiceWebSocketTransport()
        errorTransport.keepIncomingOpenOnClose = true
        var capturedErrors: [Error] = []
        let errorTranscriber = FastVoiceTranscriber(
            apiKey: secret,
            webSocketFactory: { errorTransport },
            onPartial: { _ in },
            onFinal: { _ in },
            onError: { capturedErrors.append($0) }
        )
        try await errorTranscriber.start()
        errorTransport.push(#"{"error_code":401,"error_message":"invalid token test-redacted-token"}"#)
        try await waitUntilCondition { capturedErrors.count == 1 && errorTransport.closed }
        // Push a second error frame and a transport failure after the first error; both must be suppressed.
        errorTransport.push(#"{"error_code":500,"error_message":"duplicate error"}"#)
        errorTransport.failIncoming(URLError(.networkConnectionLost))
        await Task.yield()
        await Task.yield()
        XCTAssertNil(errorTranscriber.takeNextUtterancePCM())
        XCTAssertEqual(capturedErrors.count, 1, "onError must fire at most once per session")
        let message = try XCTUnwrap(capturedErrors.first?.localizedDescription)
        XCTAssertFalse(message.contains(secret), "Error messages must never expose the API key")

        // 3. cancel() suppresses in-flight late frames that still arrive from receive() after close.
        let cancelTransport = MockFastVoiceWebSocketTransport()
        cancelTransport.keepIncomingOpenOnClose = true
        var latePartial = false
        var lateFinal = false
        var lateErrors: [Error] = []
        let cancelTranscriber = FastVoiceTranscriber(
            apiKey: "test-cancel-key",
            webSocketFactory: { cancelTransport },
            onPartial: { _ in latePartial = true },
            onFinal: { _ in lateFinal = true },
            onError: { lateErrors.append($0) }
        )
        try await cancelTranscriber.start()
        await Task.yield()
        cancelTranscriber.cancel()
        XCTAssertNil(cancelTranscriber.takeNextUtterancePCM())
        // Deliver a late frame directly into the in-flight receive() call; production guard must drop it.
        cancelTransport.push(#"{"tokens":[{"text":"晚到的文本","is_final":true},{"text":"<end>","is_final":true}]}"#)
        cancelTransport.failIncoming(URLError(.cancelled))
        await Task.yield()
        await Task.yield()
        XCTAssertFalse(latePartial)
        XCTAssertFalse(lateFinal)
        XCTAssertTrue(lateErrors.isEmpty)
        XCTAssertTrue(cancelTransport.closed)
    }

    @MainActor
    func testSystemFallbackForwardsPCMResetsAutoEndpointOnSpeechAndWaitsForFinalUtterance() async throws {
        let recognizer = MockFastVoiceSystemRecognizer()
        var partials: [String] = []
        var finals: [String] = []
        var errors: [Error] = []

        var scheduledSleeps: [(duration: Duration, continuation: CheckedContinuation<Void, Error>)] = []
        let transcriber = FastVoiceTranscriber(
            apiKey: "   ",
            locale: Locale(identifier: "zh_CN"),
            systemSilenceDebounce: .milliseconds(650),
            systemFinalResultTimeout: .seconds(3),
            systemRecognizerFactory: { recognizer },
            sleep: { duration in
                try await withCheckedThrowingContinuation { continuation in
                    Task { @MainActor in
                        scheduledSleeps.append((duration, continuation))
                    }
                }
            },
            onPartial: { partials.append($0) },
            onFinal: { finals.append($0) },
            onError: { errors.append($0) }
        )
        XCTAssertEqual(transcriber.backend, .system)

        try await transcriber.start()
        XCTAssertEqual(recognizer.startedLocale?.identifier, "zh_CN")

        // Active speech PCM (peak amplitude 1500 >= threshold) is forwarded without opening a second mic.
        let speechPCM = makePCM16Chunk(amplitude: 1_500, sampleCount: 320)
        let silencePCM = makePCM16Chunk(amplitude: 0, sampleCount: 320)
        transcriber.append(speechPCM)
        XCTAssertEqual(recognizer.appendedChunks.count, 1)
        XCTAssertEqual(recognizer.appendedChunks[0].0, speechPCM)
        XCTAssertEqual(recognizer.appendedChunks[0].1, 16_000)

        // Partial "打开" arms silence debounce #1.
        recognizer.emitResult("打开", isFinal: false)
        try await waitUntilCondition { scheduledSleeps.count == 1 }
        XCTAssertEqual(scheduledSleeps[0].duration, .milliseconds(650))

        // Continued active speech audio MUST reset the auto-endpoint timer even without a new partial.
        transcriber.append(speechPCM)
        try await waitUntilCondition { scheduledSleeps.count == 2 }
        XCTAssertEqual(scheduledSleeps[1].duration, .milliseconds(650))

        // Firing the cancelled timer #1 must NOT stop audio or commit a partial.
        scheduledSleeps[0].continuation.resume()
        await Task.yield()
        XCTAssertEqual(recognizer.endAudioCount, 0)
        XCTAssertTrue(finals.isEmpty)

        // Silence PCM does NOT reset the active debounce timer.
        transcriber.append(silencePCM)
        await Task.yield()
        XCTAssertEqual(scheduledSleeps.count, 2)

        // When active silence debounce #2 fires, auto-endpoint stops audio capture (endAudio)
        // and arms the final-result timeout, WITHOUT committing partial "打开" as final.
        scheduledSleeps[1].continuation.resume()
        try await waitUntilCondition { recognizer.endAudioCount == 1 && scheduledSleeps.count == 3 }
        XCTAssertEqual(scheduledSleeps[2].duration, .seconds(3))
        XCTAssertTrue(finals.isEmpty, "Auto-endpoint must wait for authoritative isFinal rather than committing a partial")

        // Authoritative final utterance arrives and commits exactly once.
        recognizer.emitResult("打开设置", isFinal: true)
        XCTAssertEqual(partials, ["打开"])
        XCTAssertEqual(finals, ["打开设置"])
        XCTAssertTrue(errors.isEmpty)

        // Late results after finalization must be ignored.
        recognizer.emitResult("打开设置并继续", isFinal: true)
        XCTAssertEqual(finals, ["打开设置"])
    }

    @MainActor
    func testSystemManualFinishWaitsForFinalUtteranceInsteadOfCommittingPartial() async throws {
        let recognizer = MockFastVoiceSystemRecognizer()
        var partials: [String] = []
        var finals: [String] = []
        var errors: [Error] = []

        var scheduledSleeps: [(duration: Duration, continuation: CheckedContinuation<Void, Error>)] = []
        let transcriber = FastVoiceTranscriber(
            apiKey: nil,
            locale: Locale(identifier: "zh_CN"),
            systemSilenceDebounce: .milliseconds(650),
            systemFinalResultTimeout: .seconds(3),
            systemRecognizerFactory: { recognizer },
            sleep: { duration in
                try await withCheckedThrowingContinuation { continuation in
                    Task { @MainActor in
                        scheduledSleeps.append((duration, continuation))
                    }
                }
            },
            onPartial: { partials.append($0) },
            onFinal: { finals.append($0) },
            onError: { errors.append($0) }
        )

        try await transcriber.start()

        // Step 1: provisional half-sentence "打开" arrives.
        recognizer.emitResult("打开", isFinal: false)
        try await waitUntilCondition { scheduledSleeps.count == 1 }
        XCTAssertEqual(partials, ["打开"])
        XCTAssertTrue(finals.isEmpty)

        // Step 2: user manually stops listening. Must call endAudio() and wait, NEVER commit "打开".
        transcriber.finish()
        try await waitUntilCondition { recognizer.endAudioCount == 1 && scheduledSleeps.count == 2 }
        XCTAssertEqual(scheduledSleeps[1].duration, .seconds(3))
        XCTAssertTrue(finals.isEmpty, "Manual finish must not commit provisional partial '打开'")

        // Step 3: another non-final update after finish() updates preview only, still does not commit.
        recognizer.emitResult("打开设", isFinal: false)
        XCTAssertEqual(partials, ["打开", "打开设"])
        XCTAssertTrue(finals.isEmpty)

        // Step 4: final full utterance "打开设置" arrives and commits once.
        recognizer.emitResult("打开设置", isFinal: true)
        XCTAssertEqual(finals, ["打开设置"])
        XCTAssertTrue(errors.isEmpty)

        // Step 5: late callbacks and late errors after final are discarded.
        recognizer.emitResult("迟到文本", isFinal: true)
        recognizer.emitError(NSError(domain: "test", code: 99))
        scheduledSleeps[1].continuation.resume()
        await Task.yield()
        XCTAssertEqual(finals, ["打开设置"])
        XCTAssertTrue(errors.isEmpty)
    }

    @MainActor
    func testSystemManualFinishTimesOutSafelyAndErrorsOnceWithoutCommittingPartial() async throws {
        // Case A: finish() receives no isFinal before timeout -> fails safely with finalResultTimedOut.
        let timeoutRecognizer = MockFastVoiceSystemRecognizer()
        var timeoutFinals: [String] = []
        var timeoutErrors: [Error] = []
        var timeoutSleeps: [(duration: Duration, continuation: CheckedContinuation<Void, Error>)] = []

        let timeoutTranscriber = FastVoiceTranscriber(
            apiKey: nil,
            locale: Locale(identifier: "zh_CN"),
            systemSilenceDebounce: .milliseconds(650),
            systemFinalResultTimeout: .seconds(3),
            systemRecognizerFactory: { timeoutRecognizer },
            sleep: { duration in
                try await withCheckedThrowingContinuation { continuation in
                    Task { @MainActor in
                        timeoutSleeps.append((duration, continuation))
                    }
                }
            },
            onPartial: { _ in },
            onFinal: { timeoutFinals.append($0) },
            onError: { timeoutErrors.append($0) }
        )

        try await timeoutTranscriber.start()
        timeoutRecognizer.emitResult("打开", isFinal: false)
        try await waitUntilCondition { timeoutSleeps.count == 1 }
        timeoutTranscriber.finish()
        try await waitUntilCondition { timeoutSleeps.count == 2 && timeoutRecognizer.endAudioCount == 1 }

        // Final-result timeout expires without an authoritative isFinal.
        timeoutSleeps[1].continuation.resume()
        try await waitUntilCondition { timeoutErrors.count == 1 }
        XCTAssertTrue(timeoutFinals.isEmpty, "Timeout must never execute provisional partial transcript")
        XCTAssertEqual(timeoutErrors.first as? FastVoiceTranscriberError, .finalResultTimedOut)

        // Late results and errors after timeout must be completely discarded.
        timeoutRecognizer.emitResult("迟到终稿", isFinal: true)
        timeoutRecognizer.emitError(NSError(domain: "test", code: 2))
        XCTAssertTrue(timeoutFinals.isEmpty)
        XCTAssertEqual(timeoutErrors.count, 1)

        // Case B: recognizer error after finish() must NOT promote partial to final and must emit error once.
        let errorRecognizer = MockFastVoiceSystemRecognizer()
        var errorFinals: [String] = []
        var errorList: [Error] = []
        let errorTranscriber = FastVoiceTranscriber(
            apiKey: nil,
            locale: Locale(identifier: "zh_CN"),
            systemRecognizerFactory: { errorRecognizer },
            sleep: { _ in try await Task.sleep(for: .seconds(60)) },
            onPartial: { _ in },
            onFinal: { errorFinals.append($0) },
            onError: { errorList.append($0) }
        )
        try await errorTranscriber.start()
        errorRecognizer.emitResult("打开", isFinal: false)
        errorTranscriber.finish()
        errorRecognizer.emitError(NSError(domain: "test", code: 503))
        errorRecognizer.emitResult("迟到文本", isFinal: true)
        errorRecognizer.emitError(NSError(domain: "test", code: 504))
        XCTAssertTrue(errorFinals.isEmpty)
        XCTAssertEqual(errorList.count, 1)
    }

    private func makePCM16Chunk(amplitude: Int16, sampleCount: Int) -> Data {
        var data = Data(capacity: sampleCount * MemoryLayout<Int16>.size)
        var little = amplitude.littleEndian
        for _ in 0..<sampleCount {
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        return data
    }

    @MainActor
    func testAppleSystemRecognizerRejectsCloudFallbackWhenOnDeviceRecognitionIsUnsupported() async {
        let locale = Locale(identifier: "zh_CN")

        // Regression for e9a955fd: previously AppleFastVoiceSystemRecognizerTransport only set
        // requiresOnDeviceRecognition when supported, silently allowing cloud upload otherwise.
        let unsupportedChecker = SystemOnDeviceSpeechChecker(
            microphonePermission: { .granted },
            requestMicrophonePermission: { true },
            speechAuthorization: { .authorized },
            requestSpeechAuthorization: { .authorized },
            inspectRecognizer: { _ in (isAvailable: true, supportsOnDevice: false, localeIdentifier: locale.identifier) }
        )
        let unsupportedTransport = AppleFastVoiceSystemRecognizerTransport(checker: unsupportedChecker)
        do {
            try await unsupportedTransport.start(
                locale: locale,
                onResult: { _, _ in XCTFail("Must never produce cloud recognition results") },
                onError: { _ in }
            )
            XCTFail("Expected onDeviceRecognitionUnsupported when on-device speech model is unavailable")
        } catch let error as FastVoiceTranscriberError {
            XCTAssertEqual(error, .onDeviceRecognitionUnsupported(localeIdentifier: locale.identifier))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let micDeniedChecker = SystemOnDeviceSpeechChecker(
            microphonePermission: { .denied },
            requestMicrophonePermission: { false },
            speechAuthorization: { .authorized },
            requestSpeechAuthorization: { .authorized },
            inspectRecognizer: { _ in (isAvailable: true, supportsOnDevice: true, localeIdentifier: locale.identifier) }
        )
        let micDeniedTransport = AppleFastVoiceSystemRecognizerTransport(checker: micDeniedChecker)
        do {
            try await micDeniedTransport.start(locale: locale, onResult: { _, _ in }, onError: { _ in })
            XCTFail("Expected microphonePermissionDenied")
        } catch let error as FastVoiceTranscriberError {
            XCTAssertEqual(error, .microphonePermissionDenied)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let restrictedChecker = SystemOnDeviceSpeechChecker(
            microphonePermission: { .granted },
            requestMicrophonePermission: { true },
            speechAuthorization: { .restricted },
            requestSpeechAuthorization: { .restricted },
            inspectRecognizer: { _ in (isAvailable: true, supportsOnDevice: true, localeIdentifier: locale.identifier) }
        )
        let restrictedTransport = AppleFastVoiceSystemRecognizerTransport(checker: restrictedChecker)
        do {
            try await restrictedTransport.start(locale: locale, onResult: { _, _ in }, onError: { _ in })
            XCTFail("Expected speechPermissionRestricted")
        } catch let error as FastVoiceTranscriberError {
            XCTAssertEqual(error, .speechPermissionRestricted)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    @MainActor
    func testFastVoiceTranscriberThreeWayDispatchNeverSwitchesCloudVendorOnFailure() async throws {
        let token = UUID().uuidString
        let suite = "nz.zheha.poki.tests.transcriber.\(token)"
        let service = "nz.zheha.poki.tests.transcriber.kc.\(token)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer {
            Keychain.delete(FastVoiceTranscriptionStore.sonioxKeychainAccount, service: service)
            Keychain.delete(FastVoiceTranscriptionStore.bailianKeychainAccount, service: service)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let storage = PokiStorage(
            defaults: defaults,
            appGroupDefaults: defaults,
            keychainService: service,
            codexService: "\(service).codex",
            codexHome: FileManager.default.temporaryDirectory.appendingPathComponent(token),
            pairingFileURL: FileManager.default.temporaryDirectory.appendingPathComponent("\(token)-p.plist")
        )

        try FastVoiceTranscriptionStore.saveAPIKey("test-soniox-key", for: .soniox, storage: storage)
        try FastVoiceTranscriptionStore.saveAPIKey("test-bailian-key", for: .bailian, storage: storage)
        FastVoiceTranscriptionStore.setBailianRegion(.beijing, in: storage)
        FastVoiceTranscriptionStore.setBailianWorkspaceID("llm-ws01", in: storage)

        // 1. Soniox selected & fails -> reports Soniox error only; Bailian and on-device are never touched.
        var sonioxCount = 0
        var bailianCount = 0
        let sonioxTransport = MockFastVoiceWebSocketTransport()
        let sonioxRegistry = FastVoiceTranscriptionRegistry.makeDefault(
            sonioxWebSocketFactory: {
                sonioxCount += 1
                return sonioxTransport
            },
            bailianTransportFactory: {
                bailianCount += 1
                return LocalStubBailianTransport()
            }
        )
        FastVoiceTranscriptionStore.setSelectedProvider(.soniox, in: storage)
        var sonioxErrors: [Error] = []
        let (sonioxTranscriber, sonioxRes) = try FastVoiceTranscriber.makeConfigured(
            storage: storage,
            registry: sonioxRegistry,
            onPartial: { _ in },
            onFinal: { XCTFail("Failed Soniox session must not emit final: \($0)") },
            onError: { sonioxErrors.append($0) }
        )
        XCTAssertEqual(sonioxRes, .use(.soniox))
        XCTAssertEqual(sonioxTranscriber.backend, .soniox)
        try await sonioxTranscriber.start()
        sonioxTransport.push(#"{"error_code":401,"error_message":"unauthorized"}"#)
        try await waitUntilCondition { sonioxErrors.count == 1 }
        XCTAssertEqual(sonioxCount, 1)
        XCTAssertEqual(bailianCount, 0, "Soniox failure must never switch to Bailian")

        // 2. Bailian selected & fails -> reports Bailian error only; Soniox is never touched.
        sonioxCount = 0
        bailianCount = 0
        let bailianTransport = LocalStubBailianTransport()
        let bailianRegistry = FastVoiceTranscriptionRegistry.makeDefault(
            sonioxWebSocketFactory: {
                sonioxCount += 1
                return MockFastVoiceWebSocketTransport()
            },
            bailianTransportFactory: {
                bailianCount += 1
                return bailianTransport
            }
        )
        FastVoiceTranscriptionStore.setSelectedProvider(.bailian, in: storage)
        var bailianErrors: [Error] = []
        let (bailianTranscriber, bailianRes) = try FastVoiceTranscriber.makeConfigured(
            storage: storage,
            registry: bailianRegistry,
            onPartial: { _ in },
            onFinal: { XCTFail("Failed Bailian session must not emit final: \($0)") },
            onError: { bailianErrors.append($0) }
        )
        XCTAssertEqual(bailianRes, .use(.bailian))
        XCTAssertEqual(bailianTranscriber.backend, .bailian)
        try await bailianTranscriber.start()
        let runTaskID = try XCTUnwrap(bailianTransport.capturedTaskID)
        bailianTransport.push(
            BailianStreamingFixtures.taskFailed(
                taskID: runTaskID,
                errorCode: "Arrearage",
                errorMessage: "account balance insufficient"
            )
        )
        try await waitUntilCondition { bailianErrors.count == 1 }
        XCTAssertEqual(bailianCount, 1)
        XCTAssertEqual(sonioxCount, 0, "Bailian failure must never switch to Soniox")

        // 3. On-device selected & unsupported -> throws explicitly; neither cloud vendor is touched.
        sonioxCount = 0
        bailianCount = 0
        let unsupportedSystemRegistry = FastVoiceTranscriptionRegistry.makeDefault(
            sonioxWebSocketFactory: {
                sonioxCount += 1
                return MockFastVoiceWebSocketTransport()
            },
            bailianTransportFactory: {
                bailianCount += 1
                return LocalStubBailianTransport()
            },
            onDeviceChecker: SystemOnDeviceSpeechChecker(
                microphonePermission: { .granted },
                requestMicrophonePermission: { true },
                speechAuthorization: { .authorized },
                requestSpeechAuthorization: { .authorized },
                inspectRecognizer: { _ in (true, false, "zh_CN") }
            )
        )
        FastVoiceTranscriptionStore.setSelectedProvider(.system, in: storage)
        let (systemTranscriber, systemRes) = try FastVoiceTranscriber.makeConfigured(
            storage: storage,
            registry: unsupportedSystemRegistry,
            locale: Locale(identifier: "zh_CN"),
            onPartial: { _ in },
            onFinal: { _ in },
            onError: { _ in }
        )
        XCTAssertEqual(systemRes, .use(.system))
        XCTAssertEqual(systemTranscriber.backend, .system)
        do {
            try await systemTranscriber.start()
            XCTFail("Expected onDeviceRecognitionUnsupported")
        } catch let error as SystemOnDeviceSpeechError {
            XCTAssertEqual(error, .onDeviceRecognitionUnsupported(localeIdentifier: "zh_CN"))
        }
        XCTAssertEqual(sonioxCount, 0)
        XCTAssertEqual(bailianCount, 0)
    }

    @MainActor
    func testFastVoiceAudioFeedsBailianFastVoiceTranscriberWith16kMonoInt16LE() async throws {
        let token = UUID().uuidString
        let suite = "nz.zheha.poki.tests.audio2bailian.\(token)"
        let service = "nz.zheha.poki.tests.audio2bailian.kc.\(token)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer {
            Keychain.delete(FastVoiceTranscriptionStore.bailianKeychainAccount, service: service)
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        let storage = PokiStorage(
            defaults: defaults,
            appGroupDefaults: defaults,
            keychainService: service,
            codexService: "\(service).codex",
            codexHome: FileManager.default.temporaryDirectory.appendingPathComponent(token),
            pairingFileURL: FileManager.default.temporaryDirectory.appendingPathComponent("\(token)-p.plist")
        )

        try FastVoiceTranscriptionStore.saveAPIKey("test-bailian-audio-key", for: .bailian, storage: storage)
        FastVoiceTranscriptionStore.setBailianRegion(.beijing, in: storage)
        FastVoiceTranscriptionStore.setBailianWorkspaceID("llm-audio01", in: storage)
        FastVoiceTranscriptionStore.setSelectedProvider(.bailian, in: storage)

        let bailianTransport = LocalStubBailianTransport()
        let registry = FastVoiceTranscriptionRegistry.makeDefault(
            bailianTransportFactory: { bailianTransport }
        )

        var partials: [String] = []
        var finals: [String] = []
        var errors: [Error] = []
        let (transcriber, resolution) = try FastVoiceTranscriber.makeConfigured(
            storage: storage,
            registry: registry,
            sampleRate: FastVoiceAudio.sampleRate,
            onPartial: { partials.append($0) },
            onFinal: { finals.append($0) },
            onError: { errors.append($0) }
        )
        XCTAssertEqual(resolution, .use(.bailian))
        XCTAssertEqual(transcriber.backend, .bailian)

        let sessionStub = LocalStubAudioSessionAdapter()
        let engineStub = LocalStubAudioEngineAdapter()
        let audio = FastVoiceAudio(
            sessionAdapter: sessionStub,
            engineAdapter: engineStub,
            zeroInputWatchEnabled: false
        )

        try audio.start(onPCM: { pcm in
            transcriber.append(pcm)
        })
        defer { audio.stop() }
        XCTAssertEqual(engineStub.requestedSampleRates, [16_000])

        try await transcriber.start()
        let taskID = try XCTUnwrap(bailianTransport.capturedTaskID)

        let frame1 = Data([0x01, 0x00, 0x02, 0x00, 0x03, 0x00, 0x04, 0x00])
        engineStub.push(frame1)
        // Before task-started, audio remains buffered.
        XCTAssertTrue(bailianTransport.sentBinaries.isEmpty)

        bailianTransport.push(BailianStreamingFixtures.taskStarted(taskID: taskID))
        try await waitUntilCondition { bailianTransport.sentBinaries == [frame1] }

        bailianTransport.push(BailianStreamingFixtures.partialResult(taskID: taskID, text: "打开相册"))
        bailianTransport.push(BailianStreamingFixtures.finalResult(taskID: taskID, text: "打开相册找昨天的照片"))
        try await waitUntilCondition { finals == ["打开相册找昨天的照片"] && bailianTransport.closed }

        XCTAssertEqual(partials, ["打开相册"])
        XCTAssertEqual(finals, ["打开相册找昨天的照片"])
        XCTAssertTrue(errors.isEmpty)
    }

    @MainActor
    private func waitUntilCondition(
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

@MainActor
private final class LocalStubBailianTransport: BailianWebSocketTransport {
    var lastHTTPStatusCode: Int?
    var sentTexts: [String] = []
    var sentBinaries: [Data] = []
    var closed = false

    private let stream: AsyncThrowingStream<BailianWebSocketFrame, Error>
    private let continuation: AsyncThrowingStream<BailianWebSocketFrame, Error>.Continuation
    private var iterator: AsyncThrowingStream<BailianWebSocketFrame, Error>.AsyncIterator?
    private var isReceiving = false

    init() {
        var cont: AsyncThrowingStream<BailianWebSocketFrame, Error>.Continuation!
        stream = AsyncThrowingStream { cont = $0 }
        continuation = cont
    }

    var capturedTaskID: String? {
        guard let first = sentTexts.first,
              let data = first.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let header = json["header"] as? [String: Any] else {
            return nil
        }
        return header["task_id"] as? String
    }

    func connect(request: URLRequest) async throws {}
    func sendText(_ text: String) async throws { sentTexts.append(text) }
    func sendData(_ data: Data) async throws { sentBinaries.append(data) }
    func receive() async throws -> BailianWebSocketFrame {
        precondition(!isReceiving, "Concurrent receive() calls are not supported")
        isReceiving = true
        var localIterator = iterator ?? stream.makeAsyncIterator()
        iterator = nil
        defer {
            iterator = localIterator
            isReceiving = false
        }
        guard let next = try await localIterator.next() else { throw URLError(.cancelled) }
        return next
    }
    func push(_ text: String) { continuation.yield(.string(text)) }
    func close() {
        closed = true
        continuation.finish()
    }
}

@MainActor
private final class LocalStubAudioSessionAdapter: FastVoiceAudioSessionAdapter {
    func requestRecordingAccess() async -> Bool { true }
    func configureForCapture() throws {}
    func deactivateNotifyingOthers() {}
    func currentSessionState() -> VoiceAudioSessionPolicy.SessionAudioState { .idle }
}

@MainActor
private final class LocalStubAudioEngineAdapter: FastVoiceAudioEngineAdapter {
    var requestedSampleRates: [Double] = []
    private var emitPCM: (@MainActor (Data) -> Void)?

    func start(sampleRate: Double, onFailure: @escaping @MainActor (Error) -> Void, onPCM: @escaping @MainActor (Data) -> Void) throws {
        requestedSampleRates.append(sampleRate)
        emitPCM = onPCM
    }

    func stop() {}
    func push(_ data: Data) { emitPCM?(data) }
}
