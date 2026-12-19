import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif
import PiSwiftAI
import PokiCore

extension VoiceSignalGate {
    static func forCall(subscription: Bool, key: String?, storage: PokiStorage) -> VoiceSignalGate {
        let luna = subscription ? nil : key.flatMap {
            DeciderSettings(provider: .openai, model: AccountDecisions.luna).decider(token: $0)
        }
        return VoiceSignalGate { input in
            guard let data = try? JSONEncoder().encode(input) else { return nil }
            let prompt = String(decoding: data, as: UTF8.self)
            let instructions = question + " Return only the probability of incidental speech as a number from 0 to 1."
            #if canImport(FoundationModels)
            if #available(iOS 26.0, *), case .available = SystemLanguageModel.default.availability {
                let session = LanguageModelSession(instructions: instructions)
                let options = GenerationOptions(sampling: .greedy, maximumResponseTokens: 8)
                if let answer = try? await session.respond(to: prompt, options: options),
                   let probability = Double(answer.content.trimmingCharacters(in: .whitespacesAndNewlines)),
                   (0...1).contains(probability) { return probability }
            }
            #endif
            guard !Task.isCancelled else { return nil }
            if let luna {
                let query = DecisionQuestion(id: "noise", instructions: question, kind: .yesNo)
                let state: JSON = ["task": .string(input.task), "recent": .string(input.recent), "transcript": .string(input.transcript)]
                let answers = try? await luna.decide(state: state, questions: [query], timeout: 0.45)
                return answers?["noise"]?.confidence
            }
            guard subscription, let model = ModelProvider.chatgpt.piModel("gpt-6.1-terra", storage: storage),
                  let credential = await ModelCredential.apiKey(for: .chatgpt, piProvider: model.provider,
                                                               codexService: storage.codexService, codexHome: storage.codexHome,
                                                               modelKeysService: storage.keychainService),
                  !Task.isCancelled else { return nil }
            var options = SimpleStreamOptions()
            options.apiKey = credential
            options.maxTokens = 16
            options.maxRetries = 0
            options.timeoutMs = 450
            let context = Context(messages: [.user(UserMessage(content: .text(instructions + "\n" + prompt)))])
            guard let reply = try? await completeSimple(model: model, context: context, options: options),
                  reply.stopReason != .error, reply.stopReason != .aborted else { return nil }
            let text = reply.content.compactMap { block -> String? in
                if case .text(let content) = block { return content.text }
                return nil
            }.joined()
            return Double(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}
