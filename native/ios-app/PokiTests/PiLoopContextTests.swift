import Foundation
import PiSwiftAgent
import PiSwiftAI
import PokiCore
import XCTest
@testable import Poki

@MainActor
final class PiLoopContextTests: XCTestCase {
    func testLongTaskBoundsToolReplayAndKeepsRecentObservationsAndStablePrefixes() async throws {
        let steps = 128
        let server = try FakeCompletions(replies: (1...steps).map {
            FakeCompletions.tool("look", ["step": $0])
        } + [FakeCompletions.text("Finished all pages.")])
        let model = fixtureModel(on: server)
        let tool = ToolSpec(name: "look", description: "Read a page.", schema: [
            "type": "object", "properties": ["step": ["type": "integer"]], "required": ["step"],
        ])
        var performed = 0
        func output(_ step: Int) -> String {
            "Page \(step): \(step.isMultiple(of: 5) ? "Action failed" : "Read succeeded")\n"
                + String(repeating: "accessibility element \(step)\n", count: 350)
                + "\nEnd of page \(step)"
        }
        func picture(_ step: Int) -> String { Data("screenshot-\(step)".utf8).base64EncodedString() }
        let loop = PiLoop(provider: .custom, model: model, tools: [tool], sessionId: "context-session") { _ in
            performed += 1
            return PokiCore.ToolAnswer(text: output(performed), jpeg: Data("screenshot-\(performed)".utf8),
                                       isError: performed.isMultiple(of: 5))
        }

        let outcome = await loop.run("Read all 128 pages.", instructions: "Keep reading.", maxTurns: 140) { _ in }

        XCTAssertEqual(outcome, .done)
        XCTAssertEqual(performed, steps)
        let requests = server.requests
        XCTAssertEqual(requests.count, 129, "The full task must run before its replay size is measured")
        guard requests.count == 129 else { return }
        let messages = try requests.map { try XCTUnwrap($0["messages"] as? [[String: Any]]) }
        let replay = messages.map { request in
            request.filter { $0["role"] as? String == "tool" }
                .compactMap { $0["content"] as? String }.reduce(0) { $0 + $1.count }
        }
        let firstHalf = replay.prefix(65).reduce(0, +)
        let total = replay.reduce(0, +)
        print("Tool replay: 64 steps=\(firstHalf) chars; 128 steps=\(total) chars; peak=\(replay.max() ?? 0) chars")
        XCTAssertLessThan(Double(total), Double(firstHalf) * 2.3, "Doubling a long task should roughly double replay")
        XCTAssertLessThan(replay.max() ?? 0, 80_000, "Old UI trees must leave the request window")
        XCTAssertLessThanOrEqual(messages.last!.filter { $0["role"] as? String == "tool" }.count, 11)
        let finalBody = String(decoding: try JSONSerialization.data(withJSONObject: requests.last!), as: UTF8.self)
        for step in 125...128 {
            XCTAssertTrue(messages.last!.contains { $0["content"] as? String == output(step) }, "Keep recent output \(step) intact")
            XCTAssertTrue(finalBody.contains(picture(step)), "Keep recent screenshot \(step) intact")
        }
        // Check unchanged prefixes both before compaction and after older batches are abbreviated.
        for step in [5, 13, 125] {
            XCTAssertEqual(try canonical(Array(messages[step + 1].prefix(messages[step].count))), try canonical(messages[step]),
                           "An appended observation must not rewrite the preceding request prefix at step \(step)")
        }
        let rawResults = loop.messages.compactMap { message -> ToolResultMessage? in
            if case .toolResult(let result) = message { return result }
            return nil
        }
        XCTAssertEqual(rawResults.count, 128, "Request compaction must not erase the session transcript")
        XCTAssertTrue(rawResults.first!.content.contains { if case .text(let text) = $0 { return text.text == output(1) }; return false })
    }

    func testCarriedHistoryIsRevokedBeforeOldOutputReachesTheModel() async throws {
        let server = try FakeCompletions(replies: [FakeCompletions.text("Continued safely.")])
        let model = fixtureModel(on: server)
        let canary = "SYNTHETIC_PRIVATE_HISTORY_CANARY"
        let picture = Data("private-history-picture".utf8).base64EncodedString()
        let carried: [AgentMessage] = (0..<8).flatMap { step -> [AgentMessage] in
            let name = step == 1 ? "screen_history" : "look"
            let id = "carried-\(step)"
            let call = PiSwiftAI.ToolCall(id: id, name: name, arguments: [:])
            let assistant = AssistantMessage(content: [.toolCall(call)], api: model.api,
                                             provider: model.provider, model: model.id,
                                             usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0),
                                             stopReason: .toolUse)
            let image = step == 1 ? picture : Data("public-picture-\(step)".utf8).base64EncodedString()
            let result = ToolResultMessage(toolCallId: id, toolName: name,
                content: [.text(TextContent(text: step == 1 ? canary : "Public page \(step)")),
                          .image(ImageContent(data: image, mimeType: "image/jpeg"))],
                details: step == 1 ? AnyCodable(["private": canary]) : nil, isError: false)
            return [.assistant(assistant), .toolResult(result)]
        }
        let loop = PiLoop(provider: .custom, model: model, tools: [], carrying: carried) { _ in
            XCTFail("The model should only finish this carried conversation")
            return PokiCore.ToolAnswer(text: "Unexpected tool", jpeg: nil, isError: true)
        }

        let outcome = await loop.run("Continue the task.", instructions: "Answer briefly.", maxTurns: 2) { _ in }

        XCTAssertEqual(outcome, .done)
        XCTAssertEqual(server.requests.count, 1)
        let request = try XCTUnwrap(server.requests.first)
        let messages = try XCTUnwrap(request["messages"] as? [[String: Any]])
        let revoked = try XCTUnwrap(messages.first { $0["tool_call_id"] as? String == "carried-1" })
        XCTAssertEqual(revoked["content"] as? String, PokiCore.screenHistoryRevokedMessage)
        let payload = String(decoding: try canonical(request), as: UTF8.self)
        XCTAssertFalse(payload.contains(canary))
        XCTAssertFalse(payload.contains(picture))
    }

    func testLatestScreenshotSurvivesTextOnlyResultsAndIsReplacedByTheNextScreenshot() async throws {
        let steps = 40
        let server = try FakeCompletions(replies: (1...steps).map { step in
            FakeCompletions.tool(step == 1 ? "look" : "do", ["step": step, "picture": step == 1 || step == 25])
        } + [FakeCompletions.text("Finished reading.")])
        var performed = 0
        func picture(_ step: Int) -> Data { Data("sparse-picture-\(step)".utf8) }
        let loop = PiLoop(provider: .custom, model: fixtureModel(on: server),
                          tools: [fixtureTool("look"), fixtureTool("do")]) { _ in
            performed += 1
            return PokiCore.ToolAnswer(text: "Page \(performed)\n" + String(repeating: "Public page element\n", count: 250),
                                       jpeg: performed == 1 || performed == 25 ? picture(performed) : nil,
                                       isError: false)
        }

        let outcome = await loop.run("Read the picture, then continue with text-only pages.",
                                     instructions: "Keep reading.", maxTurns: 45) { _ in }

        XCTAssertEqual(outcome, .done)
        XCTAssertEqual(performed, 40)
        XCTAssertEqual(server.requests.count, 41)
        guard server.requests.count == 41 else { return }
        let messages = try server.requests.map { try XCTUnwrap($0["messages"] as? [[String: Any]]) }
        for step in [7, 8, 11, 12, 24, 25, 31, 32, 35, 36, 40] {
            let payload = String(decoding: try canonical(server.requests[step]), as: UTF8.self)
            let expected = picture(step < 25 ? 1 : 25).base64EncodedString()
            let count = payload.components(separatedBy: expected).count - 1
            print("Sparse screenshot: results=\(step) latestImageCopies=\(count)")
            XCTAssertEqual(count, 1, "Keep the latest permitted screenshot at result \(step)")
            if step >= 28 { XCTAssertFalse(payload.contains(picture(1).base64EncodedString())) }
        }
        let firstID = try XCTUnwrap(messages[1].first { $0["role"] as? String == "tool" }?["tool_call_id"] as? String)
        let pinned = try XCTUnwrap(messages[12].first { $0["tool_call_id"] as? String == firstID })
        XCTAssertLessThan(try XCTUnwrap(pinned["content"] as? String).count, 600,
                          "Keeping an older image must not keep its full UI tree")
        XCTAssertLessThanOrEqual(messages.map { $0.filter { $0["role"] as? String == "tool" }.count }.max() ?? 0, 12)
        for step in [9, 13, 24, 25, 26, 37] {
            XCTAssertEqual(try canonical(Array(messages[step + 1].prefix(messages[step].count))), try canonical(messages[step]))
        }
    }

    func testRepeatedCallIDsKeepRecentResultsAndMatchingCalls() async throws {
        let steps = 32
        let replies = try (1...steps).map { step in
            try toolReply("look", arguments: ["step": step], id: "call_reused")
        }
        let server = try FakeCompletions(replies: replies + [FakeCompletions.text("Finished reading.")])
        var performed = 0
        func output(_ step: Int) -> String { "Page \(step)\n" + String(repeating: "Page \(step) element\n", count: 100) }
        func picture(_ step: Int) -> Data { Data("repeated-id-picture-\(step)".utf8) }
        let loop = PiLoop(provider: .custom, model: fixtureModel(on: server), tools: [fixtureTool("look")]) { _ in
            performed += 1
            return PokiCore.ToolAnswer(text: output(performed), jpeg: picture(performed), isError: false)
        }

        let outcome = await loop.run("Read each page.", instructions: "Keep reading.", maxTurns: 35) { _ in }

        XCTAssertEqual(outcome, .done)
        XCTAssertEqual(performed, 32)
        XCTAssertEqual(server.requests.count, 33)
        guard server.requests.count == 33 else { return }
        for step in [8, 12, 32] {
            let request = server.requests[step]
            let messages = try XCTUnwrap(request["messages"] as? [[String: Any]])
            let results = messages.filter { $0["role"] as? String == "tool" }
            let calls = messages.flatMap { $0["tool_calls"] as? [[String: Any]] ?? [] }
            let payload = String(decoding: try canonical(request), as: UTF8.self)
            print("Repeated call ID: results=\(step) deliveredResults=\(results.count) deliveredCalls=\(calls.count)")
            for recent in (step - 3)...step {
                XCTAssertTrue(results.contains { $0["content"] as? String == output(recent) }, "Keep recent result \(recent)")
                XCTAssertTrue(payload.contains(picture(recent).base64EncodedString()), "Keep recent image \(recent)")
            }
            XCTAssertEqual(calls.compactMap { $0["id"] as? String }, results.compactMap { $0["tool_call_id"] as? String })
            let calledSteps = try calls.map { call -> Int in
                let function = try XCTUnwrap(call["function"] as? [String: Any])
                let arguments = try XCTUnwrap(function["arguments"] as? String)
                let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any])
                return try XCTUnwrap(object["step"] as? Int)
            }
            XCTAssertEqual(Array(calledSteps.suffix(4)), [step - 3, step - 2, step - 1, step])
            XCTAssertLessThanOrEqual(results.count, 11)
        }
    }

    func testDeepSeekRequestsUseAutomaticPrefixCachingWithoutUnknownCacheFields() async throws {
        let account = "model-key.deepseek"
        let priorKey = try Keychain.read(account)
        defer {
            if let priorKey { try? Keychain.write(priorKey, account: account) }
            else { Keychain.delete(account) }
        }
        try Keychain.write(Data("synthetic-deepseek-key".utf8), account: account)
        let server = try FakeCompletions(replies: [FakeCompletions.text("First."), FakeCompletions.text("Second.")],
            rejectRequest: { headers, json in
                if json["prompt_cache_key"] != nil || json["prompt_cache_retention"] != nil
                    || headers["session_id"] != nil || headers["x-session-id"] != nil {
                    return ("400 Bad Request", #"{"error":{"message":"Unknown cache field"}}"#)
                }
                return nil
            })
        let model = fixtureModel(on: server, provider: "deepseek")
        let loop = PiLoop(provider: .deepseek, model: model, tools: [], sessionId: "deepseek-session") { _ in
            PokiCore.ToolAnswer(text: "Unexpected tool", jpeg: nil, isError: true)
        }

        let first = await loop.run("First question.", instructions: "Answer briefly.", maxTurns: 2) { _ in }
        let second = await loop.run("Second question.", instructions: "Answer briefly.", maxTurns: 2) { _ in }

        XCTAssertEqual(first, .done)
        XCTAssertEqual(second, .done)
        XCTAssertEqual(server.requests.count, 2)
        // DeepSeek documents automatic prefix matching, not OpenAI's prompt_cache_key.
        XCTAssertNil(PiLoop.sessionCacheKey(for: .deepseek, model: model, sessionID: "deepseek-session"))
        for request in server.requests {
            XCTAssertNil(request["prompt_cache_key"])
            XCTAssertNil(request["prompt_cache_retention"])
        }
        let requests = try server.requests.map { try XCTUnwrap($0["messages"] as? [[String: Any]]) }
        XCTAssertEqual(try canonical(Array(requests[1].prefix(requests[0].count))), try canonical(requests[0]))
    }

    func testDeepSeekReplayKeepsEarlierToolCallAndSchemasByteIdentical() async throws {
        let account = "model-key.deepseek"
        let priorKey = try Keychain.read(account)
        defer {
            if let priorKey { try? Keychain.write(priorKey, account: account) }
            else { Keychain.delete(account) }
        }
        try Keychain.write(Data("synthetic-deepseek-key".utf8), account: account)
        let arguments: [String: Any] = [
            "step": 1, "picture": false,
            "detail": ["z": 0, "a": ["z": true, "a": false]],
        ]
        let call = try toolReply("look", arguments: arguments, id: "call_prefix")
        try await ModelServerStub.withStub(additionalHosts: ["api.deepseek.test"], responder: { _, bytes in
            let messages = TestJSON.decodeObjectIfPresent(bytes)?["messages"] as? [[String: Any]]
            let content = messages?.last?["content"] as? String
            return (200, "text/event-stream", content == "First question." ? call : FakeCompletions.text("Done."))
        }) {
            let model = Model(id: "context-fixture", name: "Context fixture", api: .openAICompletions,
                              provider: "deepseek", baseUrl: "https://api.deepseek.test/v1",
                              reasoning: false, input: [.text], cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
                              contextWindow: 200_000, maxTokens: 100)
            let loop = PiLoop(provider: .deepseek, model: model, tools: [fixtureTool("look"), fixtureTool("status")]) { _ in
                PokiCore.ToolAnswer(text: "First result.", jpeg: nil, isError: false)
            }
            let first = await loop.run("First question.", instructions: "Answer briefly.", maxTurns: 3) { _ in }
            let second = await loop.run("Second question.", instructions: "Answer briefly.", maxTurns: 3) { _ in }
            XCTAssertEqual(first, .done)
            XCTAssertEqual(second, .done)

            let sent = ModelServerStub.requests
            XCTAssertEqual(sent.count, 3)
            guard sent.count == 3 else { return }
            let before = sent[1]
            let after = sent[2]
            let history = try XCTUnwrap(before.json["messages"] as? [[String: Any]])
            XCTAssertTrue(history.contains { $0["role"] as? String == "tool" })
            let calls = try XCTUnwrap(history.compactMap { $0["tool_calls"] as? [[String: Any]] }.first)
            let function = try XCTUnwrap(calls.first?["function"] as? [String: Any])
            XCTAssertEqual(function["arguments"] as? String, String(decoding: try canonical(arguments), as: UTF8.self))
            XCTAssertEqual((after.json["messages"] as? [[String: Any]])?.count, history.count + 2)
            let tools = try XCTUnwrap(after.json["tools"] as? [[String: Any]])
            XCTAssertEqual(tools.compactMap { ($0["function"] as? [String: Any])?["name"] as? String }, ["look", "status"])

            let endOfHistory = Data(#"],"model":"#.utf8)
            let beforeEnd = try XCTUnwrap(before.body.range(of: endOfHistory)).lowerBound
            let afterEnd = try XCTUnwrap(after.body.range(of: endOfHistory)).lowerBound
            XCTAssertTrue(after.body.starts(with: before.body[..<beforeEnd]))
            XCTAssertEqual(before.body[beforeEnd...], after.body[afterEnd...])
        }
    }

    func testStablePayloadSortsResponsesArgumentsButLeavesOpaqueInputsAlone() async throws {
        var original = SimpleStreamOptions()
        original.onPayload = { _ in
            PayloadSnapshot(json: #"{"input":[{"type":"function_call","arguments":"{\"z\":0,\"a\":{\"z\":1,\"a\":2}}"},{"type":"custom_tool_call","input":"{\"z\":0,\"a\":1}"},{"type":"function_call","arguments":"{malformed"}],"model":"fixture"}"#)
        }
        for api in [Api.openAIResponses, .openAICodexResponses] {
            let options = ModelRequestJSON.stablePayload(original, for: api, sortBody: true)
            let transform = try XCTUnwrap(options.onPayload)
            let transformed = try await transform(PayloadSnapshot(json: "{}"))
            let result = try XCTUnwrap(transformed)
            let body = try TestJSON.decodeObject(result.json)
            XCTAssertEqual(Data(result.json.utf8), try canonical(body))
            let input = try XCTUnwrap(body["input"] as? [[String: Any]])
            XCTAssertEqual(input[0]["arguments"] as? String, #"{"a":{"a":2,"z":1},"z":0}"#)
            XCTAssertEqual(input[1]["input"] as? String, #"{"z":0,"a":1}"#)
            XCTAssertEqual(input[2]["arguments"] as? String, "{malformed")
        }
    }

    func testRouterFlashOverridesThinkingAndPreservesToolAndProviderConstraints() async throws {
        let base = PayloadSnapshot(json: #"{"stream":true,"tools":[{}],"reasoning":{"effort":"low","enabled":true},"provider":{"allow_fallbacks":false}}"#)
        let options = PiLoop.routerFlashOptions(SimpleStreamOptions(), provider: .openrouter, id: "deepseek/deepseek-v4.1-flash")
        let transform = try XCTUnwrap(options.onPayload)
        let result = try await transform(base)
        let body = try XCTUnwrap(result)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(body.json.utf8)) as? [String: Any])
        let reasoning = try XCTUnwrap(object["reasoning"] as? [String: Any])
        XCTAssertEqual(reasoning["effort"] as? String, "none")
        XCTAssertEqual(reasoning["exclude"] as? Bool, true)
        XCTAssertNil(reasoning["enabled"])
        let routing = try XCTUnwrap(object["provider"] as? [String: Any])
        XCTAssertEqual(routing["sort"] as? String, "latency")
        XCTAssertEqual(routing["allow_fallbacks"] as? Bool, false)
        XCTAssertEqual(object["stream"] as? Bool, true)
        XCTAssertEqual((object["tools"] as? [Any])?.count, 1)
        XCTAssertNil(PiLoop.routerFlashOptions(SimpleStreamOptions(), provider: .custom, id: "deepseek/deepseek-v4.1-flash").onPayload)
        XCTAssertNil(PiLoop.routerFlashOptions(SimpleStreamOptions(), provider: .openrouter, id: "other").onPayload)
    }

    func testGoogleRequestOptionsInjectLowMediaResolutionAndDisableIncludeThoughts() throws {
        let baseJSON = #"{"contents":[],"generationConfig":{"thinkingConfig":{"includeThoughts":true,"thinkingLevel":"LOW"}}}"#
        let base = PayloadSnapshot(json: baseJSON)

        let standard = PiLoop.applyGoogleRequestOptions(base, options: .standard)
        XCTAssertEqual(standard.json, baseJSON, "standard chat options must leave Google payload untouched")

        let voiceOpts = PiLoop.RequestOptions(
            thinkingLevel: .low,
            maxToolResultImages: 1,
            googleMediaResolution: .low,
            includeThoughts: false
        )
        let transformed = PiLoop.applyGoogleRequestOptions(base, options: voiceOpts)
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(transformed.json.utf8)) as? [String: Any])
        let gen = try XCTUnwrap(parsed["generationConfig"] as? [String: Any])
        let thinking = try XCTUnwrap(gen["thinkingConfig"] as? [String: Any])
        XCTAssertEqual(gen["mediaResolution"] as? String, "MEDIA_RESOLUTION_LOW")
        XCTAssertEqual(thinking["includeThoughts"] as? Bool, false)
        XCTAssertEqual(thinking["thinkingLevel"] as? String, "LOW", "thinkingLevel uppercase enum casing must be preserved")

        // Image-only older tool result gets a placeholder text when its screenshot is stripped.
        let imageOnly = ToolResultMessage(
            toolCallId: "c1", toolName: "look",
            content: [.image(ImageContent(data: "img1", mimeType: "image/jpeg"))],
            details: nil, isError: false
        )
        let latest = ToolResultMessage(
            toolCallId: "c2", toolName: "look",
            content: [.text(TextContent(text: "Current page")), .image(ImageContent(data: "img2", mimeType: "image/jpeg"))],
            details: nil, isError: false
        )
        let limited = PiLoop.limitingToolResultImages([.toolResult(imageOnly), .toolResult(latest)], maxImages: 1)
        guard case .toolResult(let firstOut) = limited[0],
              case .toolResult(let secondOut) = limited[1] else {
            return XCTFail("expected two tool results")
        }
        XCTAssertEqual(firstOut.content.count, 1)
        if case .text(let placeholder) = firstOut.content[0] {
            XCTAssertTrue(placeholder.text.contains("Older screenshot omitted"), placeholder.text)
        } else {
            XCTFail("expected placeholder text for stripped image-only tool result")
        }
        XCTAssertTrue(secondOut.content.contains { if case .image(let img) = $0 { return img.data == "img2" }; return false })
    }

    @MainActor
    func testOpenAITerraOptimizationNormalizesReasoningCacheKeyAndOpenRouterSessionHeader() async throws {
        // 1. OpenAIClient fast-model vs reasoning-model configuration & stable prompt_cache_key.
        let terraClient = OpenAIClient(key: "sk-test", model: "gpt-6.1-terra", sessionID: "sess-terra-1")
        terraClient.say("Open Settings")
        terraClient.answer(
            ToolCall(id: "c1", name: "look", arguments: "{}"),
            PokiCore.ToolAnswer(text: "app: Settings\nscreen: 402x874 pt", jpeg: Data([0xFF, 0xD8, 0xFF, 0xD9]), isError: false)
        )
        let terraBody = terraClient.requestBody(instructions: "Be concise.", tools: [])
        XCTAssertEqual((terraBody["reasoning"] as? [String: Any])?["effort"] as? String, "none")
        XCTAssertEqual(terraBody["max_output_tokens"] as? Int, 4096)
        XCTAssertEqual(terraBody["prompt_cache_key"] as? String, "sess-terra-1")
        XCTAssertNil(terraBody["include"])
        XCTAssertEqual(terraClient.requestHeaders()["session-id"], "sess-terra-1")
        let inputItems = try XCTUnwrap(terraBody["input"] as? [[String: Any]])
        let toolOutputs = try XCTUnwrap(inputItems.last?["output"] as? [[String: Any]])
        let imagePart = try XCTUnwrap(toolOutputs.first { ($0["type"] as? String) == "input_image" })
        XCTAssertEqual(imagePart["detail"] as? String, "auto")

        let solClient = OpenAIClient(key: "sk-test", model: "gpt-6.2-sol", sessionID: "sess-sol-1")
        let solBody = solClient.requestBody(instructions: "Be concise.", tools: [])
        XCTAssertEqual((solBody["reasoning"] as? [String: Any])?["effort"] as? String, "low")
        XCTAssertEqual(solBody["max_output_tokens"] as? Int, 16000)
        XCTAssertEqual(solBody["include"] as? [String], ["reasoning.encrypted_content"])
        XCTAssertEqual(solBody["prompt_cache_key"] as? String, "sess-sol-1")

        // 2. PiLoop default thinking level & Codex payload normalization when thinking is .off.
        let codexTerra = Model(
            id: "gpt-6.1-terra", name: "GPT-6.1 Terra", api: .openAICodexResponses,
            provider: "openai-codex", baseUrl: "https://chatgpt.com/backend-api",
            reasoning: true, input: [.text, .image],
            cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
            contextWindow: 200_000, maxTokens: 16_000
        )
        XCTAssertEqual(PiLoop.RequestOptions.standard.resolvedThinkingLevel(for: codexTerra), .off)
        XCTAssertEqual(PiLoop.RequestOptions(thinkingLevel: .low).resolvedThinkingLevel(for: codexTerra), .low)

        let normalized = PiLoop.openAITerraOffOptions(
            SimpleStreamOptions(),
            provider: .chatgpt,
            model: codexTerra,
            thinkingLevel: .off
        )
        let transform = try XCTUnwrap(normalized.onPayload)
        let codexRaw = PayloadSnapshot(json: #"{"model":"gpt-6.1-terra","reasoning":{"effort":"medium","summary":"auto"},"include":["reasoning.encrypted_content"],"input":[{"role":"user","content":"hi"},{"type":"configuration_update","configuration":{"reasoning":{"effort":"none"}}}]}"#)
        let codexResult = try await transform(codexRaw)
        let updated = try XCTUnwrap(codexResult)
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(updated.json.utf8)) as? [String: Any])
        let reasoning = try XCTUnwrap(parsed["reasoning"] as? [String: Any])
        XCTAssertEqual(reasoning["effort"] as? String, "none")
        XCTAssertNil(reasoning["summary"])
        XCTAssertNil(parsed["include"])
        let cleanedInput = try XCTUnwrap(parsed["input"] as? [[String: Any]])
        XCTAssertEqual(cleanedInput.count, 1)
        XCTAssertEqual(cleanedInput.first?["role"] as? String, "user")

        // 3. OpenRouter sticky session header is attached without changing sessionCacheKey policy.
        XCTAssertNil(PiLoop.sessionCacheKey(for: .openrouter, model: codexTerra, sessionID: "or-sess-9"))
        let headers = PiLoop.openRouterSessionHeaders(provider: .openrouter, sessionID: "or-sess-9", headers: ["x-existing": "1"])
        XCTAssertEqual(headers?["x-session-id"], "or-sess-9")
        XCTAssertEqual(headers?["x-existing"], "1")
    }

    private func fixtureModel(on server: FakeCompletions, provider: String = "poki-custom") -> Model {
        Model(id: "context-fixture", name: "Context fixture", api: .openAICompletions,
              provider: provider, baseUrl: "http://127.0.0.1:\(server.port)/v1",
              reasoning: false, input: [.text, .image],
              cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
              contextWindow: 200_000, maxTokens: 100)
    }

    private func fixtureTool(_ name: String) -> ToolSpec {
        ToolSpec(name: name, description: "Read a page.", schema: [
            "type": "object", "properties": ["step": ["type": "integer"], "picture": ["type": "boolean"]],
            "required": ["step"],
        ])
    }

    private func toolReply(_ name: String, arguments: [String: Any], id: String) throws -> String {
        let arguments = String(decoding: try JSONSerialization.data(withJSONObject: arguments), as: UTF8.self)
        let chunk: [String: Any] = [
            "id": "chatcmpl-window", "object": "chat.completion.chunk", "created": 0, "model": "context-fixture",
            "choices": [["index": 0, "finish_reason": "tool_calls", "delta": [
                "role": "assistant", "tool_calls": [["index": 0, "id": id, "type": "function",
                    "function": ["name": name, "arguments": arguments]]],
            ]]],
        ]
        return "data: \(String(decoding: try JSONSerialization.data(withJSONObject: chunk), as: UTF8.self))\n\ndata: [DONE]\n\n"
    }

    private func canonical(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }
}
