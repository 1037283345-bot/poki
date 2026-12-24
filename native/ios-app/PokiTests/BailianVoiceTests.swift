import XCTest
@testable import Poki

@MainActor
final class BailianVoiceTests: XCTestCase {
    func testEndpointBuildsWorkspaceAndDefaultURLs() throws {
        let beijingDefault = try BailianVoiceEndpoint.url(region: .beijing, workspaceID: nil, model: "qwen3-omni-flash-realtime")
        XCTAssertEqual(beijingDefault.absoluteString, "wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=qwen3-omni-flash-realtime")

        let singaporeDefault = try BailianVoiceEndpoint.url(region: .singapore, workspaceID: "  ", model: "qwen-omni-turbo-realtime")
        XCTAssertEqual(singaporeDefault.absoluteString, "wss://dashscope-intl.aliyuncs.com/api-ws/v1/realtime?model=qwen-omni-turbo-realtime")

        let beijingWorkspace = try BailianVoiceEndpoint.url(region: .beijing, workspaceID: "llm-abc123", model: "qwen3-omni-flash-realtime")
        XCTAssertEqual(beijingWorkspace.absoluteString, "wss://llm-abc123.cn-beijing.maas.aliyuncs.com/api-ws/v1/realtime?model=qwen3-omni-flash-realtime")

        let singaporeWorkspace = try BailianVoiceEndpoint.url(region: .singapore, workspaceID: "ws-xyz", model: "qwen3-omni-flash-realtime")
        XCTAssertEqual(singaporeWorkspace.absoluteString, "wss://ws-xyz.ap-southeast-1.maas.aliyuncs.com/api-ws/v1/realtime?model=qwen3-omni-flash-realtime")

        XCTAssertThrowsError(try BailianVoiceEndpoint.url(region: .beijing, workspaceID: "bad.host/evil", model: "qwen3-omni-flash-realtime")) { error in
            XCTAssertEqual(error as? BailianVoiceFailure, .invalidWorkspaceID)
        }
    }

    func testMakeRequestSetsAuthorizationAndWorkspaceHeader() throws {
        let adapter = BailianVoiceAdapter(
            model: "qwen3-omni-flash-realtime",
            region: .beijing,
            workspaceID: "llm-abc123",
            voice: .cherry
        )
        let request = try adapter.makeRequest(secret: "sk-bailian-secret-12345")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer sk-bailian-secret-12345")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-DashScope-WorkSpace"), "llm-abc123")
        XCTAssertEqual(request.url?.host, "llm-abc123.cn-beijing.maas.aliyuncs.com")
    }

    func testHandshakeWaitsForSessionCreatedSendsNestedToolsAndWaitsForUpdated() async throws {
        let flatTools: [[String: Any]] = [[
            "type": "function",
            "name": "open_app",
            "description": "Open an app",
            "parameters": ["type": "object", "properties": ["app": ["type": "string"]]],
        ]]
        let adapter = BailianVoiceAdapter(
            model: "qwen3-omni-flash-realtime",
            instructions: "Be concise.",
            tools: flatTools,
            voice: .ethan
        )

        var sent: [String] = []
        var incoming: [[String: Any]] = [
            ["type": "session.created"],
            ["type": "session.updated"],
        ]
        try await adapter.handshake(
            send: { sent.append($0) },
            receive: { incoming.removeFirst() }
        )

        XCTAssertEqual(sent.count, 1)
        let data = try XCTUnwrap(sent[0].data(using: .utf8))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["type"] as? String, "session.update")
        let session = try XCTUnwrap(json["session"] as? [String: Any])
        XCTAssertEqual(session["voice"] as? String, "Ethan")
        XCTAssertEqual(session["instructions"] as? String, "Be concise.")
        XCTAssertNil(session["enable_search"])
        let tools = try XCTUnwrap(session["tools"] as? [[String: Any]])
        let fn = try XCTUnwrap(tools.first?["function"] as? [String: Any])
        XCTAssertEqual(fn["name"] as? String, "open_app")
    }

    func testAudioEncodingPlaybackAndBargeIn() {
        let adapter = BailianVoiceAdapter()
        let pcm = Data([0x01, 0x02, 0x03, 0x04])
        let encoded = adapter.encodeMicrophonePCM(pcm)
        XCTAssertEqual(encoded?["type"] as? String, "input_audio_buffer.append")
        XCTAssertEqual(encoded?["audio"] as? String, pcm.base64EncodedString())

        var played: [Data] = []
        var cleared = 0
        var events: [[String: Any]] = []
        let controls = VoiceSocketControls(
            playPCM16LE: { played.append($0) },
            clearPlayback: { cleared += 1 },
            emitEvent: { events.append($0) }
        )

        adapter.translateServerMessage(["type": "response.audio.delta", "delta": pcm.base64EncodedString()], controls: controls)
        XCTAssertEqual(played, [pcm])

        adapter.translateServerMessage(["type": "input_audio_buffer.speech_started"], controls: controls)
        XCTAssertEqual(cleared, 1)
        XCTAssertEqual(events.last?["type"] as? String, "input_audio_buffer.speech_started")
    }

    func testFunctionCallArgumentsDoneEmitsOnceAndTranscriptDoneOnResponseDone() {
        let adapter = BailianVoiceAdapter()
        var events: [[String: Any]] = []
        let controls = VoiceSocketControls(
            playPCM16LE: { _ in },
            clearPlayback: {},
            emitEvent: { events.append($0) }
        )

        adapter.translateServerMessage(["type": "response.created", "response": ["id": "resp-1"]], controls: controls)
        adapter.translateServerMessage(["type": "response.audio_transcript.delta", "delta": "你好"], controls: controls)
        adapter.translateServerMessage(["type": "response.audio_transcript.delta", "delta": "世界"], controls: controls)
        adapter.translateServerMessage([
            "type": "response.function_call_arguments.done",
            "call_id": "call-1",
            "name": "look",
            "arguments": "{}",
        ], controls: controls)
        adapter.translateServerMessage(["type": "response.done", "response": ["id": "resp-1"]], controls: controls)

        let callEvents = events.filter { $0["type"] as? String == "response.output_item.done" }
        XCTAssertEqual(callEvents.count, 1)
        let transcriptEvents = events.filter { $0["type"] as? String == "response.output_audio_transcript.done" }
        XCTAssertEqual(transcriptEvents.count, 1)
        XCTAssertEqual(transcriptEvents.first?["transcript"] as? String, "你好世界")
    }

    func testErrorRedactionScrubsSecretAndBearerToken() {
        let redacted = BailianVoiceFailure.redact("Failed with Bearer sk-secret-999999 token", secret: "sk-secret-999999")
        XCTAssertFalse(redacted.contains("sk-secret-999999"))
    }
}
