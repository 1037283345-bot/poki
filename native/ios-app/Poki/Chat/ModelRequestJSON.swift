import Foundation
import PiSwiftAI

enum ModelRequestJSON {
    static func encode(_ body: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }

    static func stablePayload(_ original: SimpleStreamOptions, for api: Api, sortBody: Bool) -> SimpleStreamOptions {
        switch api {
        case .openAICompletions, .openAIResponses, .openAICodexResponses, .googleGenerativeAI:
            break
        default:
            return original
        }
        var options = original
        let previous = options.onPayload
        options.onPayload = { payload in
            let input = try await previous?(payload) ?? payload
            guard var body = try JSONSerialization.jsonObject(with: Data(input.json.utf8)) as? [String: Any] else {
                return input
            }
            let changed = sortFunctionArguments(in: &body, api: api)
            guard sortBody || changed else { return input }
            return PayloadSnapshot(json: String(decoding: try encode(body), as: UTF8.self))
        }
        return options
    }

    private static func sortFunctionArguments(in body: inout [String: Any], api: Api) -> Bool {
        if api == .openAICompletions, var messages = body["messages"] as? [[String: Any]] {
            var changed = false
            for i in messages.indices where messages[i]["role"] as? String == "assistant" {
                guard var calls = messages[i]["tool_calls"] as? [[String: Any]] else { continue }
                var changedCalls = false
                for j in calls.indices where calls[j]["type"] as? String == "function" {
                    guard var function = calls[j]["function"] as? [String: Any],
                          sortArguments(in: &function) else { continue }
                    calls[j]["function"] = function
                    changedCalls = true
                }
                guard changedCalls else { continue }
                messages[i]["tool_calls"] = calls
                changed = true
            }
            if changed { body["messages"] = messages }
            return changed
        }
        if (api == .openAIResponses || api == .openAICodexResponses), var input = body["input"] as? [[String: Any]] {
            var changed = false
            for i in input.indices where input[i]["type"] as? String == "function_call" {
                if sortArguments(in: &input[i]) { changed = true }
            }
            if changed { body["input"] = input }
            return changed
        }
        return false
    }

    private static func sortArguments(in call: inout [String: Any]) -> Bool {
        guard let text = call["arguments"] as? String,
              let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let data = try? encode(object) else { return false }
        let sorted = String(decoding: data, as: UTF8.self)
        guard text != sorted else { return false }
        call["arguments"] = sorted
        return true
    }
}
