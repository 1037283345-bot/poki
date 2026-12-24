import Foundation
import PiSwiftAgent
import PiSwiftAI
import PokiCore

enum VoiceDelegationOutcome: Equatable, Sendable {
    case completed(String)
    case needsOwnerInput(String)
    case cancelled
    case stuck(String)
    case failed(String)
}

@MainActor
protocol VoiceTaskExecuting: AnyObject {
    func run(
        goal: String,
        account: VoiceAccount,
        storage: PokiStorage,
        macTools: MacForwardSessionSnapshot,
        performTool: @escaping @MainActor (ToolCall) async -> PokiCore.ToolAnswer
    ) async -> VoiceDelegationOutcome
    func cancel()
    func resetSession()
}

/// Runs delegated phone and Mac tasks on the reasoning model through PiLoop while the live voice
/// frontend only handles speech and thin task delegation.
@MainActor
final class VoiceLocalExecutor: VoiceTaskExecuting {
    private static let defaultMaxTurns = 25
    private static let maxCarriedMessages = 24

    private final class ActiveRun {
        let perform: @MainActor (ToolCall) async -> PokiCore.ToolAnswer
        var sawWaitingForOwner = false
        var cancelled = false
        var lastStallScreen: String?

        init(perform: @escaping @MainActor (ToolCall) async -> PokiCore.ToolAnswer) {
            self.perform = perform
        }
    }

    private let maxTurns: Int
    private var loop: PiLoop?
    private var loopToolNames: [String] = []
    private var loopSessionID = "voice-local-\(UUID().uuidString.prefix(8).lowercased())"
    private var carriedMessages: [AgentMessage] = []
    private var activeRun: ActiveRun?

    init(maxTurns: Int = VoiceLocalExecutor.defaultMaxTurns) {
        self.maxTurns = max(1, maxTurns)
    }

    nonisolated static func preferredThinkingLevel(for model: Model) -> PiSwiftAgent.ThinkingLevel {
        guard model.reasoning else { return .off }
        let lower = model.id.lowercased()
        // Gemini 4 Hydrogen and Carbon support MINIMAL thinking for lowest voice-execution latency.
        if lower.hasPrefix("gemini-4-hydrogen") || lower.hasPrefix("gemini-4-carbon") {
            return .minimal
        }
        // Gemini 3.6/3.7/3.8 and other Gemini 4 families reject MINIMAL / disabled thinking on v1beta;
        // keep them on .low so requests never fail with INVALID_ARGUMENT (400).
        if lower.hasPrefix("gemini-3.6") || lower.hasPrefix("gemini-3.7")
            || lower.hasPrefix("gemini-3.8") || lower.hasPrefix("gemini-4") {
            return .low
        }
        if let map = model.thinkingLevelMap {
            if let off = map[ModelThinkingLevel.off], off != nil { return .off }
            if let minimal = map[ModelThinkingLevel.minimal], minimal != nil { return .minimal }
            return .low
        }
        if lower.hasPrefix("gpt-6.1-terra") || lower.hasPrefix("gpt-6-luna") {
            return .off
        }
        if lower.hasPrefix("gemini-3.5-flash") || lower.hasPrefix("gemini-2.5-flash") {
            return .minimal
        }
        return .low
    }

    nonisolated static func requestOptions(for _: ModelProvider, model: Model) -> PiLoop.RequestOptions {
        PiLoop.RequestOptions(
            thinkingLevel: preferredThinkingLevel(for: model),
            maxToolResultImages: 1,
            googleMediaResolution: model.api == .googleGenerativeAI ? .low : nil,
            includeThoughts: false
        )
    }

    /// Snapshots prior messages across cancellation without leaking unresolved tool calls or
    /// errored/aborted assistant turns into the next run.
    nonisolated static func sanitizedCarriedMessages(
        _ messages: [AgentMessage],
        model: Model? = nil,
        limit: Int = maxCarriedMessages
    ) -> [AgentMessage] {
        var cleaned: [AgentMessage] = []
        cleaned.reserveCapacity(messages.count)
        for message in messages {
            if case .system = message { continue }
            cleaned.append(message)
        }
        while let last = cleaned.last {
            switch last {
            case .assistant(let assistant):
                let hasToolCall = assistant.content.contains { if case .toolCall = $0 { return true }; return false }
                if assistant.stopReason == .error || assistant.stopReason == .aborted || hasToolCall {
                    cleaned.removeLast()
                    continue
                }
            default:
                break
            }
            break
        }
        if let last = cleaned.last {
            let needsSyntheticAssistant: Bool
            switch last {
            case .toolResult, .user:
                needsSyntheticAssistant = true
            default:
                needsSyntheticAssistant = false
            }
            if needsSyntheticAssistant {
                let template = cleaned.reversed().compactMap { msg -> AssistantMessage? in
                    if case .assistant(let assistant) = msg { return assistant }
                    return nil
                }.first
                if let template {
                    cleaned.append(.assistant(AssistantMessage(
                        content: [.text(TextContent(text: "Previous task was interrupted by the user."))],
                        api: template.api,
                        provider: template.provider,
                        model: template.model,
                        usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0),
                        stopReason: .stop
                    )))
                } else if let model {
                    cleaned.append(.assistant(AssistantMessage(
                        content: [.text(TextContent(text: "Previous task was interrupted by the user."))],
                        api: model.api,
                        provider: model.provider,
                        model: model.id,
                        usage: Usage(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, totalTokens: 0),
                        stopReason: .stop
                    )))
                } else {
                    cleaned.removeLast()
                }
            }
        }
        if cleaned.count > limit {
            let dropCount = cleaned.count - limit
            if let userBoundary = cleaned.indices.dropFirst(dropCount).first(where: {
                if case .user = cleaned[$0] { return true }
                return false
            }) {
                cleaned = Array(cleaned[userBoundary...])
            } else {
                cleaned = Array(cleaned.suffix(limit))
            }
        }
        return cleaned
    }

    nonisolated static func extractUserGoal(from rawGoal: String) -> String {
        if rawGoal.hasPrefix("[Current phone context:"),
           let range = rawGoal.range(of: "\nUser goal: ") {
            return String(rawGoal[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return rawGoal.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Returns a concise verified summary to skip the follow-up LLM confirmation turn only when an
    /// unambiguous single-step terminal command (pure app open, verified Settings page open, go home,
    /// or exact single back/swipe gesture with no follow-up target) already succeeded.
    nonisolated static func terminalSummaryIfComplete(
        goal rawGoal: String,
        call: ToolCall,
        answer: PokiCore.ToolAnswer
    ) -> String? {
        guard !answer.isError, !answer.waitingForOwner else { return nil }
        guard let normalizedGoal = canonicalSingleClauseGoal(from: rawGoal) else { return nil }

        let screen = VoiceTurnTiming.parsePhoneScreen(answer.text)
        guard !screen.hasFailureMarker else { return nil }
        let args = VoiceTurnTiming.parseJSONObject(call.arguments) ?? [:]

        if call.name == "open_app" {
            if let page = (args["page"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !page.isEmpty {
                guard isPureOpenSettingsPageGoal(normalizedGoal, page: page),
                      VoiceTurnTiming.isTargetIndependentlyConfirmed(
                          name: call.name,
                          actionHost: .phoneLocal,
                          state: .done,
                          output: answer.text,
                          observationSource: .phoneAccessibilityTree,
                          target: .settingsPage(page: page),
                          effective: true,
                          hasPriorEffectiveAction: false
                      ) else {
                    return nil
                }
                return "Opened Settings (\(page))."
            }
            let requested = [args["app"] as? String, args["name"] as? String, args["bundle_id"] as? String]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if !requested.isEmpty,
               screen.appMatches(requested),
               isPureOpenAppGoal(normalizedGoal, observedAppTokens: screen.appTokens, requestedAppNames: requested) {
                let display = cleanAppDisplayName(screen.appHeader) ?? requested[0]
                return "Opened \(display)."
            }
            return nil
        }

        guard call.name == "do",
              let actions = args["actions"] as? [[String: Any]],
              actions.count == 1,
              let action = actions.first else {
            return nil
        }

        if let bundle = (action["launch"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !bundle.isEmpty,
           screen.appMatches([bundle]),
           isPureOpenAppGoal(normalizedGoal, observedAppTokens: screen.appTokens, requestedAppNames: [bundle]) {
            let display = cleanAppDisplayName(screen.appHeader) ?? bundle
            return "Opened \(display)."
        }

        if let button = action["button"] as? String,
           button.lowercased() == "home",
           isPureGoHomeGoal(normalizedGoal),
           screen.appMatches(["com.apple.springboard"]) {
            return "Returned to the Home Screen."
        }

        let isExactAllowedGesture = (action["back"] != nil && isPureBackGoal(normalizedGoal))
            || (action["swipe"] != nil && isPureSwipeGoal(normalizedGoal))
        if isExactAllowedGesture,
           screen.hasScreenChangedTrue,
           VoiceTurnTiming.didTakeEffect(name: call.name, arguments: call.arguments, actionHost: .phoneLocal, state: .done, output: answer.text) {
            if let app = cleanAppDisplayName(screen.appHeader) {
                return "Done in \(app)."
            }
            return "Done."
        }
        return nil
    }

    private nonisolated static func canonicalSingleClauseGoal(from rawGoal: String) -> String? {
        let goal = extractUserGoal(from: rawGoal)
        guard !goal.isEmpty else { return nil }
        let trailingPunctuation = CharacterSet(charactersIn: ".。!！ \t\r\n")
        let normalized = VoiceTurnTiming.normalize(goal).trimmingCharacters(in: trailingPunctuation)
        guard !normalized.isEmpty else { return nil }

        // Any internal clause separator or question mark indicates a multi-step or query goal.
        let clauseSeparators = CharacterSet(charactersIn: ",，、;；:：?？。!！\n")
        if normalized.rangeOfCharacter(from: clauseSeparators) != nil {
            return nil
        }

        let multiStepOrQueryMarkers = [
            "然后", "接着", "再", "并且", "顺便", "把", "给", "找到", "关了", "关掉", "关闭",
            "删", "删除", "修改", "看看", "看一下", "查", "读", "念",
            "告诉我", "是什么", "有什么", "多少", "有没有", "怎么", "发", "回复", "输入",
            "搜", "搜索", "点赞", "评论", "关注",
            " and ", " then ", " after ", " until ", " for ",
            "check ", "read ", "tell me", "what ", "how ", "find ", "search ",
            "send ", "type ", "reply ", "turn ", "toggle ", "enable ", "disable ", "delete ", "change ",
        ]
        if multiStepOrQueryMarkers.contains(where: { normalized.contains($0) }) {
            return nil
        }
        return normalized
    }

    private nonisolated static func strippingPolitePrefix(_ normalized: String) -> String {
        let prefixes = ["帮我", "请帮我", "麻烦帮我", "请", "麻烦", "幫我", "請幫我", "請", "麻煩", "please ", "can you ", "could you "]
        var current = normalized
        for prefix in prefixes where current.hasPrefix(prefix) {
            current = String(current.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return current
    }

    private nonisolated static func openAppRemainder(from normalized: String) -> String? {
        let trimmed = strippingPolitePrefix(normalized)
        let openPrefixes = ["打开", "开启", "切到", "切换到", "进入", "回到", "打開", "開啟", "切換到", "進入", "open ", "launch ", "switch to ", "go to "]
        guard let prefix = openPrefixes.first(where: { trimmed.hasPrefix($0) }) else { return nil }
        var remainder = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        if remainder.hasPrefix("the ") {
            remainder = String(remainder.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for suffix in ["一下", "吧", "呢", " app", "应用", "软件", "應用", "軟體"] where remainder.hasSuffix(suffix) {
            remainder = String(remainder.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !remainder.isEmpty else { return nil }
        return remainder
    }

    private nonisolated static func isPureOpenAppGoal(
        _ normalized: String,
        observedAppTokens: [String],
        requestedAppNames: [String]
    ) -> Bool {
        guard let target = openAppRemainder(from: normalized) else { return false }
        let extraActionMarkers = [
            "点", "滑", "把", "关", "删", "改", "开", "找", "进", "切", "看", "里面", "里的", "第",
            " to ", " until ", "tap", "click", "scroll", "swipe", "turn", "toggle", "enable", "disable",
        ]
        guard !extraActionMarkers.contains(where: { target.contains($0) }) else { return false }
        if VoiceTurnTiming.appMatches(observed: observedAppTokens, expected: [target]) {
            return true
        }
        return requestedAppNames.contains { VoiceTurnTiming.normalize($0) == target }
    }

    private nonisolated static func isPureOpenSettingsPageGoal(_ normalized: String, page: String) -> Bool {
        guard let target = openAppRemainder(from: normalized) else { return false }
        let extraActionMarkers = [
            "点", "滑", "把", "关了", "关掉", "关闭", "删", "改", "开启", "打开", "找", "进", "切", "看", "里面", "里的", "第",
            " to ", " until ", "tap", "click", "scroll", "swipe", "turn", "toggle", "enable", "disable",
        ]
        guard !extraActionMarkers.contains(where: { target.contains($0) }) else { return false }
        guard VoiceTurnTiming.mentionedSettingsPage(in: target) == page else { return false }
        var cleaned = target
        for filler in ["设置", "設定", "settings", "页面", "頁面", "page"] {
            cleaned = cleaned.replacingOccurrences(of: filler, with: "")
        }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        return !cleaned.isEmpty && cleaned.count <= 20
    }

    private nonisolated static func isPureGoHomeGoal(_ normalized: String) -> Bool {
        let trimmed = strippingPolitePrefix(normalized)
        let exact: Set<String> = [
            "回桌面", "回到桌面", "去桌面", "回主屏幕", "回到主屏幕", "回主屏",
            "回主畫面", "回到主畫面", "go home", "home screen", "go to home",
            "return home", "return to home screen", "back to home",
        ]
        return exact.contains(trimmed)
    }

    private nonisolated static func isPureBackGoal(_ normalized: String) -> Bool {
        let trimmed = strippingPolitePrefix(normalized)
        let exact: Set<String> = [
            "返回", "退回", "回去", "上一页", "返回上一页", "退回上一页", "回到上一页",
            "返回一下", "退回一下", "上一頁", "返回上一頁", "退回上一頁", "回到上一頁",
            "back", "go back", "previous page",
        ]
        return exact.contains(trimmed)
    }

    private nonisolated static func isPureSwipeGoal(_ normalized: String) -> Bool {
        let trimmed = strippingPolitePrefix(normalized)
        let exact: Set<String> = [
            "上滑", "下滑", "左滑", "右滑",
            "往上滑", "往下滑", "往左滑", "往右滑",
            "向上滑", "向下滑", "向左滑", "向右滑",
            "上滑一下", "下滑一下", "左滑一下", "右滑一下",
            "往上滑一下", "往下滑一下", "往左滑一下", "往右滑一下",
            "往上划一下", "往下划一下", "上划一下", "下划一下", "划一下", "滑一下",
            "翻下一页", "下一页", "下一条", "上一条", "下一頁", "下一條",
            "swipe up", "swipe down", "swipe left", "swipe right",
            "scroll up", "scroll down", "scroll left", "scroll right",
        ]
        return exact.contains(trimmed)
    }

    private nonisolated static func cleanAppDisplayName(_ header: String?) -> String? {
        guard let header, !header.isEmpty else { return nil }
        if let open = header.firstIndex(of: "(") {
            let name = header[..<open].trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { return name }
        }
        return header.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func resolveBackendModel(for account: VoiceAccount, storage: PokiStorage) -> (provider: ModelProvider, model: Model)? {
        switch account {
        case .gemini:
            let selected = ModelKeys.model(for: .gemini, storage: storage)
            let lowerSelected = selected.lowercased()
            var candidates: [String] = []
            if !selected.isEmpty,
               !lowerSelected.contains("-live"),
               !lowerSelected.contains("live-"),
               !lowerSelected.contains("native-audio") {
                candidates.append(selected)
            }
            for fallback in ["gemini-4-hydrogen", "gemini-4-carbon", "gemini-3.8-flash", "gemini-4-argon"] where !candidates.contains(fallback) {
                candidates.append(fallback)
            }
            for id in candidates {
                if let model = ModelProvider.gemini.piModel(id, storage: storage) {
                    return (.gemini, model)
                }
            }
            return nil
        case .openai:
            let selected = ModelKeys.model(for: .openai, storage: storage)
            var candidates: [String] = []
            if !selected.isEmpty, !selected.contains("realtime"), !selected.hasPrefix("gpt-live-") {
                candidates.append(selected)
            }
            for fallback in ["gpt-6.1-terra", "gpt-6.2-sol"] where !candidates.contains(fallback) {
                candidates.append(fallback)
            }
            for id in candidates {
                if let model = ModelProvider.openai.piModel(id, storage: storage) {
                    return (.openai, model)
                }
            }
            return nil
        case .bailian:
            return nil
        case .custom(let id):
            guard let custom = CustomProviders.provider(id, storage: storage),
                  !custom.model.isEmpty else { return nil }
            let choiceID = CustomProviders.choiceID(id, custom.model)
            guard let model = ModelProvider.custom.piModel(choiceID, storage: storage) else { return nil }
            return (.custom, model)
        }
    }

    /// Strips per-read timestamps, read durations, action logs, and transient IDs so
    /// PiLoop.StallWatch recognizes unchanged screens from real PokiCore output.
    nonisolated static func normalizedStallScreen(_ output: String, previousScreen: String? = nil) -> String {
        if let previousScreen, !previousScreen.isEmpty,
           output.range(of: #"(?m)^screen_changed:\s*false\b"#, options: .regularExpression) != nil {
            return previousScreen
        }
        var normalized = output.replacingOccurrences(
            of: #"\s*read:\s*\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z(?:\s*\(\d+\s*ms\))?"#,
            with: "",
            options: .regularExpression
        )
        normalized = normalized.replacingOccurrences(
            of: #"(?m)^screenshot_id:\s*[0-9A-Fa-f-]+\n?"#,
            with: "",
            options: .regularExpression
        )
        normalized = normalized.replacingOccurrences(
            of: #"(?m)^took:[^\n]*\n?"#,
            with: "",
            options: .regularExpression
        )
        normalized = normalized.replacingOccurrences(
            of: #"(?m)^did:[^\n]*\n?"#,
            with: "",
            options: .regularExpression
        )
        normalized = normalized.replacingOccurrences(
            of: #"(?m)^touch effect:[^\n]*\n?"#,
            with: "",
            options: .regularExpression
        )
        normalized = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        if output.range(of: #"(?m)^screen_changed:\s*true\b"#, options: .regularExpression) != nil {
            normalized += "\nscreen_changed:\(UUID().uuidString)"
        }
        return normalized
    }

    func run(
        goal: String,
        account: VoiceAccount,
        storage: PokiStorage,
        macTools: MacForwardSessionSnapshot,
        performTool: @escaping @MainActor (ToolCall) async -> PokiCore.ToolAnswer
    ) async -> VoiceDelegationOutcome {
        let trimmedGoal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedGoal.isEmpty else {
            return .failed("No task goal was provided.")
        }
        guard let resolved = Self.resolveBackendModel(for: account, storage: storage) else {
            return .failed("No reasoning model is available for \(account.name(in: storage)).")
        }

        let tools = VoiceDirect.localExecutorTools(macTools: macTools)
        let instructions = VoiceDirect.localExecutorInstructions(macTools: macTools)
        let activeLoop = loopFor(provider: resolved.provider, model: resolved.model, tools: tools)

        activeRun?.cancelled = true
        let run = ActiveRun(perform: performTool)
        activeRun = run
        defer {
            if activeRun === run {
                activeRun = nil
            }
        }

        var replies: [String] = []
        let outcome = await ModelKeys.$defaultService.withValue(storage.keychainService) {
            await activeLoop.run(
                trimmedGoal,
                instructions: instructions,
                maxTurns: maxTurns,
                includeMemoryAttribution: false,
                includeCountedScroll: false,
                includeCountedScrollReply: false,
                includeAskUser: false,
                rendersCards: false,
                resultCardMode: .none,
                terminalSummaryForTool: { toolCall, answer in
                    Self.terminalSummaryIfComplete(goal: trimmedGoal, call: toolCall, answer: answer)
                }
            ) { text in
                let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty { replies.append(clean) }
            }
        }

        if run.cancelled { return .cancelled }
        if let current = loop {
            carriedMessages = Self.sanitizedCarriedMessages(current.messages, model: current.model)
        }
        switch outcome {
        case .done:
            let summary = replies.last ?? "Finished checking the phone."
            return run.sawWaitingForOwner ? .needsOwnerInput(summary) : .completed(summary)
        case .waitingForReply:
            return .needsOwnerInput(replies.last ?? "Waiting for the owner's input on the phone.")
        case .authorizationDeclined:
            return .needsOwnerInput(replies.last ?? "Automation authorization was declined on the phone.")
        case .manualUnlockRequired:
            return .needsOwnerInput(replies.last ?? "Manual unlock is required on the phone.")
        case .stopped:
            return .cancelled
        case .stuck:
            return .stuck("The screen stopped changing after repeated attempts. Tell the user where the task stopped.")
        case .overTurns:
            return .failed("Reached the step limit before finishing. Report the verified progress so far and ask whether to continue.")
        case .failed(let message):
            return .failed(VoiceDirect.scrubSecrets(message))
        }
    }

    func cancel() {
        if let existing = loop {
            carriedMessages = Self.sanitizedCarriedMessages(existing.messages, model: existing.model)
        }
        activeRun?.cancelled = true
        activeRun = nil
        loop?.stop()
        loop = nil
        loopToolNames = []
    }

    func resetSession() {
        activeRun?.cancelled = true
        activeRun = nil
        loop?.stop()
        loop = nil
        loopToolNames = []
        carriedMessages = []
        loopSessionID = "voice-local-\(UUID().uuidString.prefix(8).lowercased())"
    }

    private func loopFor(provider: ModelProvider, model: Model, tools: [ToolSpec]) -> PiLoop {
        let toolNames = tools.map(\.name)
        let options = Self.requestOptions(for: provider, model: model)
        if let existing = loop,
           existing.provider == provider,
           existing.model.id == model.id,
           existing.model.baseUrl == model.baseUrl,
           existing.model.provider == model.provider,
           existing.model.api == model.api,
           existing.requestOptions == options,
           existing.hasCurrentCustomBackups,
           existing.sessionID == loopSessionID,
           loopToolNames == toolNames {
            return existing
        }
        let carried = loop.map { Self.sanitizedCarriedMessages($0.messages, model: $0.model) } ?? carriedMessages
        let next = PiLoop(
            provider: provider,
            model: model,
            sessionID: loopSessionID,
            tools: tools,
            carrying: carried,
            requestOptions: options
        ) { [weak self] call in
            guard let self, let run = self.activeRun, !run.cancelled else {
                return PokiCore.ToolAnswer(text: "Task stopped. Action not executed.", jpeg: nil, isError: true)
            }
            let answer = await run.perform(call)
            if answer.waitingForOwner {
                run.sawWaitingForOwner = true
                run.lastStallScreen = nil
                return answer
            }
            let tracksScreen = call.name == "look" || call.name == "do" || call.name == "open_app"
            if let explicit = answer.screen, !explicit.isEmpty {
                if tracksScreen, !answer.isError { run.lastStallScreen = explicit }
                return answer
            }
            let normalized = Self.normalizedStallScreen(
                answer.text,
                previousScreen: tracksScreen ? run.lastStallScreen : nil
            )
            if tracksScreen, !answer.isError, !normalized.isEmpty {
                run.lastStallScreen = normalized
            }
            return PokiCore.ToolAnswer(
                text: answer.text,
                jpeg: answer.jpeg,
                isError: answer.isError,
                splitView: answer.splitView,
                splitViewNeedsRead: answer.splitViewNeedsRead,
                screen: normalized,
                waitingForOwner: answer.waitingForOwner,
                automationAuthorizationDeclined: answer.automationAuthorizationDeclined,
                replayedSkills: answer.replayedSkills,
                numberedScreen: answer.numberedScreen,
                offeredMemories: answer.offeredMemories,
                readApp: answer.readApp
            )
        }
        loop = next
        loopToolNames = toolNames
        return next
    }
}
