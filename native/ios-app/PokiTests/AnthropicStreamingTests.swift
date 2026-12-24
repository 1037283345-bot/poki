import Foundation
import PiSwiftAI
import XCTest
@testable import Poki

@MainActor
final class AnthropicStreamingTests: XCTestCase {
    private struct SSETransport: ProviderHTTPClient {
        let wire: String

        func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
            ProviderHTTPResponse(
                statusCode: 200,
                headers: ["content-type": "text/event-stream"],
                body: AsyncThrowingStream { continuation in
                    for byte in wire.utf8 {
                        continuation.yield(Data([byte]))
                    }
                    continuation.finish()
                }
            )
        }
    }

    func testSplitUTF8PreservesReplyAndToolArguments() async throws {
        let reply = "สวัสดีค่ะ 你好 naïve café 🐻"
        let typed = "พิมพ์ 中文 résumé 🐱"
        let events: [(String, String)] = [
            ("message_start", #"{"type":"message_start","message":{"id":"msg_1","type":"message","role":"assistant","model":"fixture","content":[],"usage":{"input_tokens":1,"output_tokens":0}}}"#),
            ("content_block_start", #"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#),
            ("content_block_delta", #"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"\#(reply)"}}"#),
            ("content_block_stop", #"{"type":"content_block_stop","index":0}"#),
            ("content_block_start", #"{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_1","name":"type","input":{}}}"#),
            ("content_block_delta", #"{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"text\":\""}}"#),
            ("content_block_delta", #"{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"\#(typed)\"}"}}"#),
            ("content_block_stop", #"{"type":"content_block_stop","index":1}"#),
            ("message_delta", #"{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":1}}"#),
            ("message_stop", #"{"type":"message_stop"}"#),
        ]
        let wire = events.map { "event: \($0.0)\ndata: \($0.1)\n\n" }.joined()
        let isolated = try IsolatedTestStorage(prefix: "poki-anthropic-stream")
        defer { try? isolated.tearDown() }
        let model = Model(id: "fixture", name: "Fixture", api: .anthropicMessages,
                          provider: "anthropic", baseUrl: "https://fixture.invalid",
                          reasoning: false, input: [.text],
                          cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
                          contextWindow: 8192, maxTokens: 1024)
        var options = SimpleStreamOptions()
        options.apiKey = "fixture"
        options.httpClient = LocalModelDiagnosticHTTPClient(
            flow: "chat", provider: "anthropic", model: model.id, apiKey: options.apiKey,
            storage: isolated.storage, underlying: SSETransport(wire: wire)
        )
        let messages: [PiSwiftAI.Message] = [.user(UserMessage(content: .text("Test"), timestamp: 0))]
        let stream = try streamSimple(model: model, context: Context(messages: messages), options: options)
        var streamedReply = ""
        for await event in stream {
            if case .textDelta(_, let delta, _) = event { streamedReply += delta }
        }
        let result = await stream.result()
        XCTAssertEqual(result.stopReason, .toolUse, result.errorMessage ?? "")
        XCTAssertEqual(streamedReply, reply)
        XCTAssertEqual(result.content.count, 2)
        guard case .text(let text)? = result.content.first,
              case .toolCall(let call)? = result.content.last else {
            XCTFail("Expected text followed by a tool call")
            return
        }
        XCTAssertEqual(text.text, reply)
        XCTAssertEqual(call.name, "type")
        XCTAssertNil(call.argumentsError)
        XCTAssertEqual(call.arguments["text"]?.value as? String, typed)
    }
}
