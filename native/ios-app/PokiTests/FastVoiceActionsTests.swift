import Foundation
import PiSwiftAgent
import PiSwiftAI
import PokiCore
import XCTest
@testable import Poki

final class FastVoiceActionsTests: XCTestCase {
    private static func makeStubModel(id: String, reasoning: Bool, input: [ModelInput] = [.text, .image]) -> PiSwiftAI.Model {
        PiSwiftAI.Model(
            id: id,
            name: id,
            api: .openAICompletions,
            provider: "test",
            baseUrl: "https://example.invalid/v1",
            reasoning: reasoning,
            input: input,
            cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
            contextWindow: 128_000,
            maxTokens: 4096
        )
    }

    func testFastPathMatchesConservativeSingleClauseAndRejectsMultiStepAndCountedScroll() {
        XCTAssertEqual(FastVoiceFastPath.match("打开计算器"), .openApp(bundleID: "com.apple.calculator"))
        XCTAssertEqual(FastVoiceFastPath.match("Open Settings."), .openApp(bundleID: "com.apple.Preferences"))
        XCTAssertEqual(FastVoiceFastPath.match("打开蓝牙设置"), .openSettingsPage(page: "bluetooth"))
        XCTAssertEqual(FastVoiceFastPath.match("回到主屏幕"), .goHome)
        XCTAssertEqual(FastVoiceFastPath.match("返回上一页"), .back)
        XCTAssertEqual(FastVoiceFastPath.match("返回上一頁"), .back)
        XCTAssertEqual(FastVoiceFastPath.match("請返回上一頁。"), .back)
        XCTAssertEqual(FastVoiceFastPath.match("下一页"), .scroll(direction: "up", distance: "scroll"))
        XCTAssertEqual(FastVoiceFastPath.match("下一頁"), .scroll(direction: "up", distance: "scroll"))
        XCTAssertEqual(FastVoiceFastPath.match("向下滚动"), .scroll(direction: "up", distance: "scroll"))
        XCTAssertEqual(FastVoiceFastPath.match("scroll up"), .scroll(direction: "down", distance: "scroll"))

        XCTAssertNil(FastVoiceFastPath.match("打开计算器然后算5乘5"))
        XCTAssertNil(FastVoiceFastPath.match("open Settings and turn on Wi-Fi"))
        XCTAssertNil(FastVoiceFastPath.match("打开微信发送消息"))
        XCTAssertNil(FastVoiceFastPath.match("向下滚动20条消息"))
        XCTAssertNil(FastVoiceFastPath.match("向下翻20頁"))
        XCTAssertNil(FastVoiceFastPath.match("返回上一页再打开计算器"))
        XCTAssertNil(FastVoiceFastPath.match("返回上一頁兩次"))
        XCTAssertNil(FastVoiceFastPath.match("我的iOS版本是多少？"))
    }

    @MainActor
    func testPrewarmIsReadOnlyDeduplicatedReusableAndCancellable() async {
        var recordedCalls: [(String, String)] = []
        let stubSelection = FastVoiceModelSelection(
            provider: .openai,
            model: Self.makeStubModel(id: "gpt-6.1-terra", reasoning: false),
            thinkingLevel: .off,
            apiReasoning: nil
        )

        let actions = FastVoiceActions(
            tool: { name, args in
                recordedCalls.append((name, args))
                return PokiCore.ToolAnswer(text: " 1 Button \"OK\" (10, 10)", jpeg: nil, isError: false)
            },
            resolveModel: { stubSelection },
            streamTurn: { _, _, _, _ in
                AsyncStream { continuation in
                    continuation.yield(.textDelta("done\n"))
                    continuation.yield(.done(.normal))
                    continuation.finish()
                }
            }
        )

        // Repeated partials trigger only one read-only look, never do.
        await actions.prewarm("点")
        XCTAssertTrue(recordedCalls.isEmpty, "Single-character partial should not prewarm")
        await actions.prewarm("点击确认")
        await actions.prewarm("点击确认按钮")

        XCTAssertEqual(recordedCalls.count, 1)
        XCTAssertEqual(recordedCalls[0].0, "look")
        XCTAssertTrue(recordedCalls[0].1.contains(#""light":false"#))

        // Running the finalized turn consumes the cached prewarm without another initial look.
        let outcome = await actions.run("点击确认按钮") { _ in }
        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(recordedCalls.count, 1)

        // Cancelling prevents any subsequent run from executing.
        actions.cancel()
        let cancelledOutcome = await actions.run("点击确认按钮") { _ in }
        XCTAssertEqual(cancelledOutcome, .cancelled)
    }

    @MainActor
    func testStreamingActionsDispatchLineByLineWithWorkingAndTypingStatesAndStopOnDone() async {
        var dispatchedTools: [(String, String)] = []
        var events: [FastVoiceActionEvent] = []
        var capturedCancel: CancellationToken?

        let stubSelection = FastVoiceModelSelection(
            provider: .deepseek,
            model: Self.makeStubModel(id: "deepseek-flash", reasoning: true),
            thinkingLevel: .off,
            apiReasoning: nil
        )

        var streamTurnCount = 0
        let actions = FastVoiceActions(
            tool: { name, args in
                dispatchedTools.append((name, args))
                let note = args.contains(#""type":"hello""#) ? "Note = hello" : "Note"
                return PokiCore.ToolAnswer(
                    text: "app: com.apple.Notes\n 12 TextField \"\(note)\" (20, 100)\n 15 Button \"Done\" (300, 50)\n 16 Key \"Return\" [300,765,80,40]",
                    jpeg: nil,
                    isError: false,
                    actionFinishedAt: name == "do" ? Date() : nil,
                    actionFinishedUptime: name == "do" ? 1 : nil
                )
            },
            resolveModel: { stubSelection },
            streamTurn: { _, _, _, cancel in
                streamTurnCount += 1
                capturedCancel = cancel
                let turn = streamTurnCount
                return AsyncStream { continuation in
                    if turn == 1 {
                        continuation.yield(.textDelta("tap 12\n"))
                        continuation.yield(.textDelta("type \"hello\" ref 12\n"))
                        continuation.yield(.textDelta("key enter\n"))
                        continuation.yield(.textDelta("done\n"))
                        continuation.yield(.textDelta("tap 99\n"))
                    } else {
                        continuation.yield(.textDelta("done\n"))
                    }
                    continuation.yield(.done(.normal))
                    continuation.finish()
                }
            }
        )

        var decisions: [String] = []
        actions.decisionLog = { decisions.append($0) }
        let outcome = await actions.run("在备忘录输入hello并换行") { events.append($0) }
        XCTAssertEqual(streamTurnCount, 1)
        XCTAssertEqual(decisions.count, 4)
        XCTAssertTrue(dispatchedTools.last?.1.contains(#""key":"enter""#) == true)
        for kind in ["tap", "type", "key", "done"] {
            XCTAssertTrue(decisions.contains { $0.contains("round=1 action=\(kind) ") })
        }
        XCTAssertFalse(decisions.joined().contains("hello"))
        XCTAssertFalse(decisions.joined().contains("Note"))

        XCTAssertEqual(outcome, .completed)
        // Initial look + 3 per-line do calls; `tap 99` after `done` must never run.
        XCTAssertEqual(dispatchedTools.map(\.0), ["look", "do", "do", "do"])
        XCTAssertEqual(events, [
            .stateChanged(isTyping: false),
            .inputCommitted(isTyping: false, completedAtUptime: 1),
            .stateChanged(isTyping: true),
            .inputCommitted(isTyping: true, completedAtUptime: 1),
            .stateChanged(isTyping: true),
            .inputCommitted(isTyping: true, completedAtUptime: 1),
        ])
        XCTAssertTrue(dispatchedTools[1].1.contains(#""light":false"#))
        XCTAssertFalse(dispatchedTools.contains { $0.1.contains("99") })
        XCTAssertEqual(capturedCancel?.isCancelled, true)
    }

    @MainActor
    func testDecisionLogUsesOnlyKnownTargetsAndClassifiesRefusals() async {
        let selection = FastVoiceModelSelection(provider: .deepseek,
            model: Self.makeStubModel(id: "test", reasoning: false), thinkingLevel: .off, apiReasoning: nil)
        var replies = ["tap 1\ndone\n"].makeIterator()
        let actions = FastVoiceActions(tool: { name, _ in
            if name == "look" {
                return PokiCore.ToolAnswer(text: " 1 Key \"乘\" (10, 20)\n 2 Button \"private-label\"",
                    jpeg: nil, isError: false, readApp: "com.apple.calculator")
            }
            return PokiCore.ToolAnswer(text: "not_sent: target_changed (private-detail)", jpeg: nil, isError: true)
        }, resolveModel: { selection }, streamTurn: { _, _, _, _ in
            guard let reply = replies.next() else { throw CancellationError() }
            return AsyncStream { continuation in
                continuation.yield(.textDelta(reply))
                continuation.yield(.done(.normal))
                continuation.finish()
            }
        })
        var decisions: [String] = []
        actions.decisionLog = { decisions.append($0) }
        _ = await actions.run("private-goal") { _ in }
        XCTAssertEqual(decisions, ["round=1 action=tap target=Calculator.multiply ref=1 pt=10,20 reason=target_changed"])
    }

    @MainActor
    func testOwnerDeclinedEndsRunImmediatelyWithoutFollowUpTurnOrCompletedHistory() async {
        var streamCalls = 0
        var executedActions: [String] = []
        var committedInputs: [FastVoiceActionEvent] = []

        let stubSelection = FastVoiceModelSelection(
            provider: .openai,
            model: Self.makeStubModel(id: "gpt-6.1-terra", reasoning: false),
            thinkingLevel: .off,
            apiReasoning: nil
        )

        let actions = FastVoiceActions(
            tool: { name, args in
                if name == "look" {
                    return PokiCore.ToolAnswer(
                        text: "app: com.tencent.xin\n 20 Button \"发送\" (300, 800)",
                        jpeg: nil,
                        isError: false
                    )
                }
                executedActions.append(args)
                return PokiCore.ToolAnswer(
                    text: "not_sent from action 1: the owner declined on the phone (sending a message (\"发送\")). Nothing was sent.\napp: com.tencent.xin",
                    jpeg: nil,
                    isError: true
                )
            },
            resolveModel: { stubSelection },
            streamTurn: { _, _, _, _ in
                streamCalls += 1
                return AsyncStream { continuation in
                    continuation.yield(.textDelta("tap 20\n"))
                    continuation.yield(.textDelta("tap 21\n"))
                    continuation.yield(.done(.normal))
                    continuation.finish()
                }
            }
        )

        let outcome = await actions.run("给张三发消息") { event in
            if case .inputCommitted = event {
                committedInputs.append(event)
            }
        }

        guard case .declined(let reason) = outcome else {
            return XCTFail("Declined action must terminate the whole run immediately, got \(outcome)")
        }
        XCTAssertTrue(reason.contains("owner declined"))
        XCTAssertEqual(streamCalls, 1, "Model must never be asked for a follow-up turn after owner decline")
        XCTAssertEqual(executedActions.count, 1, "Subsequent streamed actions after decline must never execute")
        XCTAssertFalse(executedActions.contains { $0.contains("21") })
        XCTAssertTrue(committedInputs.isEmpty, "Declined action must not be counted as a committed input")
    }

    @MainActor
    func testReentryAndCancelInvalidatePriorRunAndPropagatePhoneOperationCancellation() async {
        let stubSelection = FastVoiceModelSelection(
            provider: .openai,
            model: Self.makeStubModel(id: "gpt-6.1-terra", reasoning: false),
            thinkingLevel: .off,
            apiReasoning: nil
        )

        // Part 1: A newer run supersedes an earlier run waiting on approval/tool and cancels its PhoneOperationCancellation.
        var firstOpCancellation: PhoneOperationCancellation?
        var firstToolGate: CheckedContinuation<PokiCore.ToolAnswer, Never>?
        var doArgs: [String] = []

        let reentryActions = FastVoiceActions(
            tool: { name, args in
                if name == "look" {
                    return PokiCore.ToolAnswer(text: "app: com.apple.Notes\n 10 Button \"First\" (10, 10)", jpeg: nil, isError: false)
                }
                doArgs.append(args)
                if args.contains("10") {
                    firstOpCancellation = PhoneOperationCancellation.current
                    return await withCheckedContinuation { continuation in
                        firstToolGate = continuation
                    }
                }
                return PokiCore.ToolAnswer(text: "did: ok", jpeg: nil, isError: false)
            },
            resolveModel: { stubSelection },
            streamTurn: { _, _, _, _ in
                AsyncStream { continuation in
                    continuation.yield(.textDelta("tap 10\n"))
                    continuation.yield(.textDelta("tap 11\n"))
                    continuation.yield(.done(.normal))
                    continuation.finish()
                }
            }
        )

        let firstRunTask = Task { @MainActor in
            await reentryActions.run("点第一个按钮") { _ in }
        }
        while firstToolGate == nil {
            await Task.yield()
        }
        XCTAssertEqual(firstOpCancellation?.isCancelled, false)

        // Second utterance arrives while the first is still suspended inside tool execution.
        let secondOutcome = await reentryActions.run("回到主屏幕") { _ in }
        XCTAssertEqual(secondOutcome, .completed)
        XCTAssertEqual(firstOpCancellation?.isCancelled, true, "Superseding run must cancel the earlier run's PhoneOperationCancellation")

        // Resume the first run's suspended tool: it must return .cancelled without running `tap 11`.
        firstToolGate?.resume(returning: PokiCore.ToolAnswer(text: "did: late", jpeg: nil, isError: false))
        let firstOutcome = await firstRunTask.value
        XCTAssertEqual(firstOutcome, .cancelled)
        XCTAssertFalse(doArgs.contains { $0.contains("11") }, "Superseded run must never execute remaining lines")

        // Part 2: Explicit cancel() signals PhoneOperationCancellation immediately for a pending approval wait.
        var pendingOpCancel: PhoneOperationCancellation?
        var cancelWaitGate: CheckedContinuation<PokiCore.ToolAnswer, Never>?
        var externalCancelCount = 0
        var postCancelDoArgs: [String] = []

        let cancelActions = FastVoiceActions(
            tool: { name, args in
                if name == "look" {
                    return PokiCore.ToolAnswer(text: "app: com.tencent.xin\n 20 Button \"发送\" (300, 800)", jpeg: nil, isError: false)
                }
                postCancelDoArgs.append(args)
                if args.contains("20") {
                    pendingOpCancel = PhoneOperationCancellation.current
                    return await withCheckedContinuation { continuation in
                        cancelWaitGate = continuation
                    }
                }
                return PokiCore.ToolAnswer(text: "did: ok", jpeg: nil, isError: false)
            },
            resolveModel: { stubSelection },
            streamTurn: { _, _, _, _ in
                AsyncStream { continuation in
                    continuation.yield(.textDelta("tap 20\n"))
                    continuation.yield(.textDelta("tap 21\n"))
                    continuation.yield(.done(.normal))
                    continuation.finish()
                }
            },
            onCancelOperation: { externalCancelCount += 1 }
        )

        let pendingTask = Task { @MainActor in
            await cancelActions.run("发消息") { _ in }
        }
        while cancelWaitGate == nil {
            await Task.yield()
        }

        cancelActions.cancel()
        XCTAssertEqual(pendingOpCancel?.isCancelled, true, "cancel() must flip PhoneOperationCancellation so PokiCore stops after approval wait")
        XCTAssertEqual(externalCancelCount, 1)

        cancelWaitGate?.resume(returning: PokiCore.ToolAnswer(text: "cancelled: caller stopped", jpeg: nil, isError: true))
        let cancelOutcome = await pendingTask.value
        XCTAssertEqual(cancelOutcome, .cancelled)
        XCTAssertFalse(postCancelDoArgs.contains { $0.contains("21") })
    }

    @MainActor
    func testFirstActionTimingIgnoresOpenSettingsWithoutHandlerWaitOnlyAndApprovalBlockedCalls() async {
        let stubSelection = FastVoiceModelSelection(
            provider: .openai,
            model: Self.makeStubModel(id: "gpt-6.1-terra", reasoning: false),
            thinkingLevel: .off,
            apiReasoning: nil
        )

        // 1. "打开蓝牙设置" with no openLink handler falls back to model look+done without any committed input.
        var settingsEvents: [FastVoiceActionEvent] = []
        let noHandlerActions = FastVoiceActions(
            tool: { _, _ in
                PokiCore.ToolAnswer(text: "app: com.apple.springboard", jpeg: nil, isError: false)
            },
            openLink: nil,
            resolveModel: { stubSelection },
            streamTurn: { _, _, _, _ in
                AsyncStream { continuation in
                    continuation.yield(.textDelta("done\n"))
                    continuation.yield(.done(.normal))
                    continuation.finish()
                }
            }
        )
        let settingsOutcome = await noHandlerActions.run("打开蓝牙设置") { settingsEvents.append($0) }
        XCTAssertEqual(settingsOutcome, .completed)
        XCTAssertTrue(settingsEvents.isEmpty, "Missing openLink handler must not emit action events before real input")

        // 2. Pure `wait` and an approval-blocked tap must never emit `.inputCommitted`.
        var blockedEvents: [FastVoiceActionEvent] = []
        let blockedActions = FastVoiceActions(
            tool: { name, args in
                if name == "look" {
                    return PokiCore.ToolAnswer(text: "app: com.tencent.xin\n 20 Button \"发送\" (300, 800)", jpeg: nil, isError: false)
                }
                if args.contains("20") {
                    return PokiCore.ToolAnswer(
                        text: "approval_required: owner must approve",
                        jpeg: nil,
                        isError: false,
                        waitingForOwner: true
                    )
                }
                return PokiCore.ToolAnswer(text: "did: waited", jpeg: nil, isError: false)
            },
            resolveModel: { stubSelection },
            streamTurn: { _, _, _, _ in
                AsyncStream { continuation in
                    continuation.yield(.textDelta("wait 300\n"))
                    continuation.yield(.textDelta("tap 20\n"))
                    continuation.yield(.done(.normal))
                    continuation.finish()
                }
            }
        )
        let blockedOutcome = await blockedActions.run("稍等然后发消息") { blockedEvents.append($0) }
        guard case .needsOwnerApproval = blockedOutcome else {
            return XCTFail("Expected .needsOwnerApproval, got \(blockedOutcome)")
        }
        XCTAssertEqual(blockedEvents, [.stateChanged(isTyping: false)], "Only stateChanged may fire; wait and unapproved tap must not emit inputCommitted")
    }

    @MainActor
    func testTimingUsesDeviceTimestampWithoutWaitingForSettingsToSettle() async {
        let stubSelection = FastVoiceModelSelection(
            provider: .openai,
            model: Self.makeStubModel(id: "gpt-6.1-terra", reasoning: false),
            thinkingLevel: .off,
            apiReasoning: nil
        )

        // 1. Delayed post-action read after a confirmed tap must report the pre-read actionFinishedUptime.
        var clockNow: TimeInterval = 200.0
        var tapEvents: [FastVoiceActionEvent] = []
        let delayedReadActions = FastVoiceActions(
            uptime: { clockNow },
            tool: { name, _ in
                if name == "look" {
                    return PokiCore.ToolAnswer(text: " 12 Button \"Go\" (20, 40)", jpeg: nil, isError: false)
                }
                let inputFinishedAt = clockNow + 0.15
                // Simulate an extra 900 ms post-action screen refresh after input finished.
                clockNow += 1.05
                return PokiCore.ToolAnswer(
                    text: "did: tap 12",
                    jpeg: nil,
                    isError: false,
                    actionFinishedAt: Date(),
                    actionFinishedUptime: inputFinishedAt
                )
            },
            resolveModel: { stubSelection },
            streamTurn: { _, _, _, _ in
                return AsyncStream { continuation in
                    continuation.yield(.textDelta("tap 12\ndone\n"))
                    continuation.yield(.done(.normal))
                    continuation.finish()
                }
            }
        )
        let tapOutcome = await delayedReadActions.run("点击Go") { tapEvents.append($0) }
        XCTAssertEqual(tapOutcome, .completed)
        XCTAssertEqual(tapEvents, [
            .stateChanged(isTyping: false),
            .inputCommitted(isTyping: false, completedAtUptime: 200.15),
        ], "First action timestamp must exclude the 900 ms post-action screen refresh")

        // 2. A PokiCore `do` answer that populated actionFinishedAt but left actionFinishedUptime nil
        // (no verified device input executed) must not emit `.inputCommitted`.
        var unconfirmedEvents: [FastVoiceActionEvent] = []
        let unconfirmedActions = FastVoiceActions(
            tool: { name, _ in
                if name == "look" {
                    return PokiCore.ToolAnswer(text: " 12 Button \"Go\" (20, 40)", jpeg: nil, isError: false)
                }
                return PokiCore.ToolAnswer(
                    text: "did: paused",
                    jpeg: nil,
                    isError: false,
                    actionFinishedAt: Date(),
                    actionFinishedUptime: nil
                )
            },
            resolveModel: { stubSelection },
            streamTurn: { _, _, _, _ in
                return AsyncStream { continuation in
                    continuation.yield(.textDelta("tap 12\ndone\n"))
                    continuation.yield(.done(.normal))
                    continuation.finish()
                }
            }
        )
        let unconfirmed = await unconfirmedActions.run("点击Go") { unconfirmedEvents.append($0) }
        XCTAssertEqual(unconfirmed, .completed)
        XCTAssertEqual(unconfirmedEvents, [.stateChanged(isTyping: false)])

        var settingsClock: TimeInterval = 300.0
        var settingsEvents: [FastVoiceActionEvent] = []
        let settingsActions = FastVoiceActions(
            uptime: { settingsClock },
            tool: { _, _ in
                XCTFail("Opening a settings link needs no follow-up action")
                return PokiCore.ToolAnswer(text: "settled", jpeg: nil, isError: false)
            },
            openLink: { _ in
                settingsClock += 0.08
                return true
            }
        )
        let openOutcome = await settingsActions.run("打开蓝牙设置") { settingsEvents.append($0) }
        XCTAssertEqual(openOutcome, .completed)
        XCTAssertEqual(settingsEvents, [
            .stateChanged(isTyping: false),
            .inputCommitted(isTyping: false, completedAtUptime: 300.08),
        ])
    }

    @MainActor
    func testTruncatedStreamDoesNotFlushPartialTrailingFragment() async {
        var doCalls: [String] = []
        var turnCount = 0
        let stubSelection = FastVoiceModelSelection(
            provider: .openai,
            model: Self.makeStubModel(id: "gpt-6.1-terra", reasoning: false),
            thinkingLevel: .off,
            apiReasoning: nil
        )

        let actions = FastVoiceActions(
            tool: { name, args in
                if name == "do" { doCalls.append(args) }
                return PokiCore.ToolAnswer(text: " 1 Button \"Wrong\" (10, 10)\n 12 Button \"Right\" (10, 80)", jpeg: nil, isError: false)
            },
            resolveModel: { stubSelection },
            streamTurn: { _, _, _, _ in
                turnCount += 1
                if turnCount == 1 {
                    // Truncated before second digit / newline (`tap 1` instead of `tap 12\n`).
                    return AsyncStream { continuation in
                        continuation.yield(.textDelta("tap 1"))
                        continuation.yield(.done(.truncated))
                        continuation.finish()
                    }
                }
                return AsyncStream { continuation in
                    continuation.yield(.textDelta("tap 12\ndone\n"))
                    continuation.yield(.done(.normal))
                    continuation.finish()
                }
            }
        )

        let outcome = await actions.run("点击正确按钮") { _ in }
        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(doCalls.count, 1)
        XCTAssertTrue(doCalls[0].contains("12"), "Truncated trailing fragment `tap 1` must never be flushed and executed")
    }

    @MainActor
    func testBottomTabLabelResolvesBadgeButCoordinatesPassThrough() async {
        let screen = """
        app: 小红书 (com.xingin.discover)   screen: 402x874 pt
         5 Button "首页" [0,808,80,66]
         6 StaticText "消息 = 12" [221,808,90,32]
         7 Button "我" [322,808,80,66]
        """
        XCTAssertEqual(FastVoiceActions.findExactElementRef(matching: "消息", in: screen), 6)
        XCTAssertNil(FastVoiceActions.findExactElementRef(matching: "消息", in: screen + "\n 8 Tab \"消息 = 3\" [110,808,88,32]"))
        XCTAssertNil(FastVoiceActions.findExactElementRef(matching: "消", in: screen))
        let targets: [(String, JSON)] = [
            (#"tap @"消息""#, 6), ("tap 288 855", [288, 855]), ("tap 232 848", [232, 848]), ("tap 170 863", [170, 863]),
        ]
        for (line, target) in targets {
            var taps: [JSON] = []
            var replies = [line, "done"].makeIterator()
            let actions = FastVoiceActions(
                tool: { name, args in
                    if name == "do", let tap = try? JSON.parse(args)["actions"]?.array?.first?["tap"] {
                        taps.append(tap)
                    }
                    return PokiCore.ToolAnswer(text: screen, jpeg: nil, isError: false, readApp: "com.xingin.discover")
                },
                resolveModel: { FastVoiceModelSelection(provider: .openai, model: Self.makeStubModel(id: "test", reasoning: false), thinkingLevel: .off, apiReasoning: nil) },
                streamTurn: { _, _, _, _ in
                    guard let reply = replies.next() else { throw CancellationError() }
                    return AsyncStream { stream in
                        stream.yield(.textDelta(reply + "\n"))
                        stream.yield(.done(.normal))
                        stream.finish()
                    }
                }
            )
            _ = await actions.run("查看底栏消息") { _ in }
            XCTAssertEqual(taps, [target], line)
        }
    }

    @MainActor
    func testPublicNavigationReportsAnUnsentTapWithoutRetry() async {
        let bundle = "com.meituan.itakeaway"
        var taps: [Int] = []
        var reads = 0
        let actions = FastVoiceActions(
            tool: { name, args in
                if name == "look" {
                    reads += 1
                    let ref = reads == 1 ? 3 : 9
                    return PokiCore.ToolAnswer(text: "app: 美团外卖 (\(bundle))   screen: 402x874 pt\n \(ref) Other \"关闭\" [345,50,44,44]", jpeg: nil, isError: false, readApp: bundle)
                }
                if let ref = try? JSON.parse(args)["actions"]?.array?.first?["tap"]?.int { taps.append(ref) }
                if taps.count == 1 {
                    return PokiCore.ToolAnswer(text: "not_sent: the recovered screen or draft could not be confirmed. Call look before acting.", jpeg: nil, isError: true)
                }
                return PokiCore.ToolAnswer(text: "app: 美团外卖 (\(bundle))\ndid: tap\nstream_step: same_screen_dispatched", jpeg: nil, isError: false, readApp: bundle)
            },
            resolveModel: { FastVoiceModelSelection(provider: .openai, model: Self.makeStubModel(id: "test", reasoning: false, input: [.text]), thinkingLevel: .off, apiReasoning: nil) },
            streamTurn: { _, _, _, _ in
                AsyncStream { stream in
                    stream.yield(.textDelta("tap @\"关闭\"\ndone\n"))
                    stream.yield(.done(.normal))
                    stream.finish()
                }
            }
        )
        let result = await actions.run("关闭美团外卖首页浮层") { _ in }
        XCTAssertEqual(taps, [3])
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(result, .failed(AppLocalization.text("Poki couldn’t tap the control.")))
    }

    @MainActor
    func testNamedTargetResolutionMatchesRealPokiCoreNumberedRows() {
        let screen = """
        app: com.tencent.xin
        elements (3):
         12 Button "发送" (300, 800)
        +15 Button "完成" (320, 60)
        ~18 TextField "消息" (50, 450)
        """
        XCTAssertEqual(FastVoiceActions.findExactElementRef(matching: "发送", in: screen), 12)
        XCTAssertEqual(FastVoiceActions.findExactElementRef(matching: "完成", in: screen), 15)
        XCTAssertEqual(FastVoiceActions.findExactElementRef(matching: "消息", in: screen), 18)

        let ambiguous = """
         1 Button "OK" (10, 10)
         2 Button "OK" (10, 60)
        """
        XCTAssertNil(FastVoiceActions.findExactElementRef(matching: "OK", in: ambiguous))
        let display = "app: Calculator\n 1 StaticText \"5\" (320, 200)\n 14 Button \"5\" (150, 560)"
        XCTAssertEqual(FastVoiceActions.findExactElementRef(matching: "5", in: display), 14)
    }

    @MainActor
    func testFastThinkingLevelCoversAllCasesIncludingMax() {
        let deepseek = Self.makeStubModel(id: "deepseek-flash", reasoning: true)
        XCTAssertEqual(FastVoiceActions.fastThinkingLevel(for: deepseek), .off)
        XCTAssertNil(FastVoiceActions.apiThinkingLevel(from: .off))

        let terra = Self.makeStubModel(id: "gpt-6.1-terra", reasoning: true)
        XCTAssertEqual(FastVoiceActions.fastThinkingLevel(for: terra), .off)

        let hydrogen = Self.makeStubModel(id: "gemini-4-hydrogen", reasoning: true)
        XCTAssertEqual(FastVoiceActions.fastThinkingLevel(for: hydrogen), .minimal)
        XCTAssertEqual(FastVoiceActions.apiThinkingLevel(from: .minimal), .minimal)
        XCTAssertEqual(FastVoiceActions.apiThinkingLevel(from: .low), .low)
        XCTAssertEqual(FastVoiceActions.apiThinkingLevel(from: .medium), .medium)
        XCTAssertEqual(FastVoiceActions.apiThinkingLevel(from: .high), .high)
        XCTAssertEqual(FastVoiceActions.apiThinkingLevel(from: .xhigh), .xhigh)
        XCTAssertEqual(FastVoiceActions.apiThinkingLevel(from: .max), .max)

        let carbon = Self.makeStubModel(id: "gemini-4-carbon", reasoning: true)
        XCTAssertEqual(FastVoiceActions.fastThinkingLevel(for: carbon), .minimal)
    }

    func testFastPathHandlesPunctuationPoliteFormsAndHotAppsWhileRejectingMultiStep() {
        // ASR punctuation, pauses, polite wrappers, and spoken Chinese/English aliases must hit deterministic fast-path.
        XCTAssertEqual(FastVoiceFastPath.match("打开计算器。"), .openApp(bundleID: "com.apple.calculator"))
        XCTAssertEqual(FastVoiceFastPath.match("打开计算器，"), .openApp(bundleID: "com.apple.calculator"))
        XCTAssertEqual(FastVoiceFastPath.match("打开，计算器。"), .openApp(bundleID: "com.apple.calculator"))
        XCTAssertEqual(FastVoiceFastPath.match("帮我打开计算器！"), .openApp(bundleID: "com.apple.calculator"))
        XCTAssertEqual(FastVoiceFastPath.match("请打开一下计算器吧"), .openApp(bundleID: "com.apple.calculator"))
        XCTAssertEqual(FastVoiceFastPath.match("打开计算机"), .openApp(bundleID: "com.apple.calculator"))
        XCTAssertEqual(FastVoiceFastPath.match("Open Calculator,"), .openApp(bundleID: "com.apple.calculator"))
        XCTAssertEqual(FastVoiceFastPath.match("Hey Poki, please open the Calculator app."), .openApp(bundleID: "com.apple.calculator"))
        XCTAssertEqual(FastVoiceFastPath.match("打开小红书。"), .openApp(bundleID: "com.xingin.discover"))
        if case .openApp(let bilibiliID)? = FastVoiceFastPath.match("打开B站") {
            XCTAssertTrue(["tv.danmaku.bilianime", "com.bilibili.inter"].contains(bilibiliID), bilibiliID)
        } else {
            XCTFail("Expected 打开B站 to match Bilibili fast-path")
        }
        XCTAssertEqual(FastVoiceFastPath.match("打开高德"), .openApp(bundleID: "com.autonavi.amap"))
        XCTAssertEqual(FastVoiceFastPath.match("打开相册"), .openApp(bundleID: "com.apple.mobileslideshow"))
        XCTAssertEqual(FastVoiceFastPath.match("打开闹钟"), .openApp(bundleID: "com.apple.mobiletimer"))
        XCTAssertEqual(FastVoiceFastPath.match("打开系统设置。"), .openApp(bundleID: "com.apple.Preferences"))
        XCTAssertEqual(FastVoiceFastPath.match("Open ChatGPT."), .openApp(bundleID: "com.openai.chat"))
        XCTAssertEqual(FastVoiceFastPath.match("打开油管"), .openApp(bundleID: "com.google.ios.youtube"))

        XCTAssertNil(FastVoiceFastPath.match("打开计算器，算5乘5"))
        XCTAssertNil(FastVoiceFastPath.match("打开微信和支付宝"))
        XCTAssertNil(FastVoiceFastPath.match("打开微信，给妈妈发消息"))
        XCTAssertEqual(FastVoiceFastPath.match("打开密码"), .openApp(bundleID: "com.apple.Passwords"))
        XCTAssertEqual(FastVoiceFastPath.match("打开支付宝"), .openApp(bundleID: "com.alipay.iphoneclient"))
        XCTAssertTrue(FastVoiceFastPath.shouldSkipScreenPrewarm("open Passwords"))
        XCTAssertTrue(FastVoiceFastPath.shouldSkipScreenPrewarm("打开支付宝"))
        XCTAssertNil(FastVoiceFastPath.match("打开密码看微信密码"))
    }

    @MainActor
    func testPrewarmSkipsAppLaunchPrefixesAndDoesNotCacheWaitingForOwner() async {
        var lookCalls = 0
        var returnWaiting = true
        var inputs: [JSON] = []
        var modelCalls = 0
        let stubSelection = FastVoiceModelSelection(
            provider: .openai,
            model: Self.makeStubModel(id: "gpt-6.1-terra", reasoning: false),
            thinkingLevel: .off,
            apiReasoning: nil
        )
        let actions = FastVoiceActions(
            uptime: { 10 },
            tool: { name, args in
                if name == "look" {
                    lookCalls += 1
                    if returnWaiting {
                        return PokiCore.ToolAnswer(text: "runner: starting", jpeg: nil, isError: false, waitingForOwner: true)
                    }
                    return PokiCore.ToolAnswer(text: " 1 Button \"OK\" [10,80,60,40]", jpeg: nil, isError: false)
                }
                guard name == "do", let request = try? JSON.parse(args),
                      let batch = request["actions"]?.array, batch.count == 1 else {
                    XCTFail("Expected one action")
                    return PokiCore.ToolAnswer(text: "error: unexpected tool", jpeg: nil, isError: true)
                }
                inputs.append(batch[0])
                let launched = batch[0]["launch"] != nil
                if !launched { XCTAssertEqual(request["stream_continue"]?.bool, true) }
                let text = launched
                    ? "app: 微信\ndid: launch com.tencent.xin (sent, 1 ms)\n 2 Button \"搜索\" [310,50,60,40]"
                    : "app: 微信\ndid: tap (sent)\nstream_step: same_screen_dispatched"
                return PokiCore.ToolAnswer(
                    text: text, jpeg: nil, isError: false, readApp: "com.tencent.xin",
                    actionFinishedAt: Date(), actionFinishedUptime: ProcessInfo.processInfo.systemUptime
                )
            },
            resolveModel: { stubSelection },
            streamTurn: { _, _, messages, _ in
                modelCalls += 1
                guard case .user(let user) = messages.first, case .text(let prompt) = user.content else {
                    XCTFail("Expected a current screen")
                    throw CancellationError()
                }
                let launched = prompt.contains("2 Button \"搜索\"")
                XCTAssertTrue(launched || prompt.contains("1 Button \"OK\""))
                return AsyncStream { continuation in
                    continuation.yield(.textDelta(launched ? "tap @\"搜索\"\ndone\n" : "done\n"))
                    continuation.yield(.done(.normal))
                    continuation.finish()
                }
            }
        )

        // Screen-independent app-launch partials must not trigger irrelevant screen reads.
        await actions.prewarm("打开")
        await actions.prewarm("打开计算器")
        await actions.prewarm("Open Calculator")
        await actions.prewarm("回桌面")
        XCTAssertEqual(lookCalls, 0, "App-launch and go-home partials must not issue irrelevant look calls")

        // A screen-dependent request must discard a waiting prewarm even within its TTL.
        await actions.prewarm("查看当前")
        XCTAssertEqual(lookCalls, 1)

        returnWaiting = false
        let outcome = await actions.run("查看当前屏幕") { _ in }
        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(lookCalls, 2, "A waitingForOwner prewarm must not be reused as a ready screen read")
        XCTAssertEqual(modelCalls, 1)
        XCTAssertTrue(inputs.isEmpty)

        // A compound launch supplies its own fresh screen for the following tap.
        returnWaiting = true
        await actions.prewarm("打开微信然后")
        XCTAssertEqual(lookCalls, 3)
        returnWaiting = false
        let launched = await actions.run("打开微信然后点搜索") { _ in }
        XCTAssertEqual(launched, .dispatched)
        XCTAssertEqual(lookCalls, 3)
        XCTAssertEqual(modelCalls, 2)
        XCTAssertEqual(inputs, [["launch": ["bundle": "com.tencent.xin"]], ["tap": 2]])
    }

    @MainActor
    func testLaunchUsesToolStatusAndNormalizesModelAppNames() async {
        var fastArgs: [String] = []
        let fastActions = FastVoiceActions(
            tool: { name, args in
                if name == "do" { fastArgs.append(args) }
                return PokiCore.ToolAnswer(
                    text: "app: Calculator (com.apple.calculator)\ndid: launch com.apple.calculator (sent, 120 ms)",
                    jpeg: nil,
                    isError: false,
                    readApp: "com.apple.calculator",
                    actionFinishedAt: Date(),
                    actionFinishedUptime: 42.12
                )
            }
        )
        var fastEvents: [FastVoiceActionEvent] = []
        let fastOutcome = await fastActions.run("打开计算器，") { fastEvents.append($0) }
        XCTAssertEqual(fastOutcome, .completed)
        XCTAssertEqual(fastArgs.count, 1)
        XCTAssertEqual(try? JSON.parse(fastArgs[0])["fast_voice_dispatch_only"]?.bool, true)
        XCTAssertTrue(fastArgs[0].contains(#""bundle":"com.apple.calculator""#), fastArgs[0])
        XCTAssertEqual(fastEvents, [
            .stateChanged(isTyping: false),
            .inputCommitted(isTyping: false, completedAtUptime: 42.12),
        ])

        var fallbackStreamCalls = 0
        var launchInputs: [JSON] = []
        let stubSelection = FastVoiceModelSelection(
            provider: .openai,
            model: Self.makeStubModel(id: "gpt-6.1-terra", reasoning: false),
            thinkingLevel: .off,
            apiReasoning: nil
        )
        let unconfirmedActions = FastVoiceActions(
            tool: { name, args in
                if name == "do", let action = try? JSON.parse(args)["actions"]?.array?.first {
                    launchInputs.append(action)
                    return PokiCore.ToolAnswer(
                        text: "app: WeChat",
                        jpeg: nil,
                        isError: false,
                        readApp: "com.tencent.xin",
                        actionFinishedAt: Date(),
                        actionFinishedUptime: 50.0
                    )
                }
                return PokiCore.ToolAnswer(text: "app: WeChat", jpeg: nil, isError: false)
            },
            resolveModel: { stubSelection },
            streamTurn: { _, _, _, _ in
                fallbackStreamCalls += 1
                return AsyncStream { continuation in
                    continuation.yield(.textDelta("tap 1\ndone\n"))
                    continuation.yield(.done(.normal))
                    continuation.finish()
                }
            }
        )
        for goal in ["打开相册", "打开相册找到最近的照片"] {
            launchInputs.removeAll()
            let outcome = await unconfirmedActions.run(goal) { _ in }
            let next: [JSON] = goal == "打开相册" ? [] : [["tap": 1]]
            XCTAssertEqual(launchInputs, [["launch": ["bundle": "com.apple.mobileslideshow"]]] + next)
            XCTAssertEqual(fallbackStreamCalls, next.count)
            XCTAssertEqual(outcome, .completed)
        }

        // 3. Model-emitted `launch com.apple.calculator` and `launch Calculator` normalize to {bundle: ...}
        // so PokiCore never rejects them when live InstalledApps cache is absent.
        var normalizedDoArgs: [String] = []
        var modelLaunchTurns = 0
        let modelLaunchActions = FastVoiceActions(
            tool: { name, args in
                if name == "do" { normalizedDoArgs.append(args) }
                return PokiCore.ToolAnswer(text: "app: com.apple.calculator", jpeg: nil, isError: false)
            },
            resolveModel: { stubSelection },
            streamTurn: { _, _, _, _ in
                modelLaunchTurns += 1
                let turn = modelLaunchTurns
                return AsyncStream { continuation in
                    if turn == 1 {
                        continuation.yield(.textDelta("launch Calculator\n"))
                        continuation.yield(.textDelta("done\n"))
                    } else {
                        continuation.yield(.textDelta("done\n"))
                    }
                    continuation.yield(.done(.normal))
                    continuation.finish()
                }
            }
        )
        let modelOutcome = await modelLaunchActions.run("帮我算一下5乘5") { _ in }
        XCTAssertEqual(modelOutcome, .completed)
        XCTAssertEqual(normalizedDoArgs.count, 1)
        XCTAssertEqual(modelLaunchTurns, 1)
        XCTAssertTrue(normalizedDoArgs[0].contains(#""bundle":"com.apple.calculator""#), normalizedDoArgs[0])

        var errorFallbackLooks = 0
        var errorFallbackStreams = 0
        let failedLaunchActions = FastVoiceActions(
            tool: { name, _ in
                if name == "look" { errorFallbackLooks += 1 }
                return PokiCore.ToolAnswer(
                    text: "app: Settings\nerror: not_confirmed: com.apple.calculator did not reach the front",
                    jpeg: nil,
                    isError: true,
                    readApp: "com.apple.Preferences"
                )
            },
            resolveModel: { stubSelection },
            streamTurn: { _, _, _, _ in
                errorFallbackStreams += 1
                return AsyncStream { continuation in
                    continuation.yield(.textDelta("done\n"))
                    continuation.yield(.done(.normal))
                    continuation.finish()
                }
            }
        )
        let failedOutcome = await failedLaunchActions.run("打开计算器") { _ in }
        guard case .failed(let failedMessage) = failedOutcome else {
            return XCTFail("Launch error must return .failed without trailing look, got \(failedOutcome)")
        }
        XCTAssertEqual(failedMessage, AppLocalization.text("Poki couldn’t open the app."))
        XCTAssertEqual(errorFallbackLooks, 0, "Failed standalone open must not fall back to a trailing look")
        XCTAssertEqual(errorFallbackStreams, 0, "Failed standalone open must not start a cloud model turn")
    }

    @MainActor
    func testOpenRouterLatencySortAndThinkingNormalizationApplyToAllFastVoiceModels() async throws {
        let openRouterTerra = Self.makeStubModel(id: "openai/gpt-6.1-terra", reasoning: true)
        XCTAssertEqual(FastVoiceActions.fastThinkingLevel(for: openRouterTerra), .off)

        let openRouterHydrogen = Self.makeStubModel(id: "google/gemini-4-hydrogen", reasoning: true)
        XCTAssertEqual(FastVoiceActions.fastThinkingLevel(for: openRouterHydrogen), .minimal)

        let base = PayloadSnapshot(json: #"{"stream":true,"provider":{"allow_fallbacks":false},"reasoning_effort":"medium"}"#)
        let options = FastVoiceActions.fastStreamOptions(
            SimpleStreamOptions(),
            provider: .openrouter,
            model: openRouterTerra,
            thinkingLevel: .off
        )
        let transform = try XCTUnwrap(options.onPayload)
        let transformed = try await transform(base)
        let updated = try XCTUnwrap(transformed)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(updated.json.utf8)) as? [String: Any])
        let routing = try XCTUnwrap(object["provider"] as? [String: Any])
        XCTAssertEqual(routing["sort"] as? String, "latency")
        XCTAssertEqual(routing["allow_fallbacks"] as? Bool, false)
        let reasoning = try XCTUnwrap(object["reasoning"] as? [String: Any])
        XCTAssertEqual(reasoning["effort"] as? String, "none")
        XCTAssertEqual(reasoning["exclude"] as? Bool, true)
        XCTAssertNil(object["reasoning_effort"])

        // Non-DeepSeek OpenRouter model with minimal thinking still receives provider.sort = "latency" without forcing effort=none.
        let minimalOptions = FastVoiceActions.fastStreamOptions(
            SimpleStreamOptions(),
            provider: .openrouter,
            model: openRouterHydrogen,
            thinkingLevel: .minimal
        )
        let minimalTransform = try XCTUnwrap(minimalOptions.onPayload)
        let minimalTransformed = try await minimalTransform(PayloadSnapshot(json: #"{"stream":true}"#))
        let minimalUpdated = try XCTUnwrap(minimalTransformed)
        let minimalObject = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(minimalUpdated.json.utf8)) as? [String: Any])
        let minimalRouting = try XCTUnwrap(minimalObject["provider"] as? [String: Any])
        XCTAssertEqual(minimalRouting["sort"] as? String, "latency")
        XCTAssertNil(minimalObject["reasoning"])
    }

    func testLeadingAppLaunchMatchesCompoundUtterancesAndRejectsAmbiguousQuestions() {
        let calc = FastVoiceFastPath.matchLeadingAppLaunch("打开计算器算五乘五")
        XCTAssertEqual(calc?.bundleID, "com.apple.calculator")
        XCTAssertEqual(calc?.remainingGoal, "算五乘五")

        let calcPunct = FastVoiceFastPath.matchLeadingAppLaunch("打开计算器，算5乘5。")
        XCTAssertEqual(calcPunct?.bundleID, "com.apple.calculator")
        XCTAssertEqual(calcPunct?.remainingGoal, "算5乘5")

        let notes = FastVoiceFastPath.matchLeadingAppLaunch("帮我打开备忘录写明天开会")
        XCTAssertEqual(notes?.bundleID, "com.apple.mobilenotes")
        XCTAssertEqual(notes?.remainingGoal, "写明天开会")

        let settings = FastVoiceFastPath.matchLeadingAppLaunch("Open Settings and turn on Wi-Fi")
        XCTAssertEqual(settings?.bundleID, "com.apple.Preferences")
        XCTAssertEqual(settings?.remainingGoal, "and turn on Wi-Fi")

        let englishNotes = FastVoiceFastPath.matchLeadingAppLaunch("Open Notes, write buy milk")
        XCTAssertEqual(englishNotes?.bundleID, "com.apple.mobilenotes")
        XCTAssertEqual(englishNotes?.remainingGoal, "write buy milk")

        XCTAssertNil(FastVoiceFastPath.matchLeadingAppLaunch("打开计算器"))
        XCTAssertNil(FastVoiceFastPath.matchLeadingAppLaunch("打开计算器怎么用？"))
        let passwords = FastVoiceFastPath.matchLeadingAppLaunch("打开密码看微信密码")
        XCTAssertEqual(passwords?.bundleID, "com.apple.Passwords")
        XCTAssertEqual(passwords?.remainingGoal, "看微信密码")
        XCTAssertEqual(FastVoiceFastPath.matchLeadingAppLaunch("打开微信发送消息")?.remainingGoal, "发送消息")
        XCTAssertNil(FastVoiceFastPath.matchLeadingAppLaunch("打开微信或者支付宝"))
        XCTAssertNil(FastVoiceFastPath.matchLeadingAppLaunch("打开微信和支付宝"))
        XCTAssertNil(FastVoiceFastPath.matchLeadingAppLaunch("open xray viewer"))
        XCTAssertNil(FastVoiceFastPath.matchLeadingAppLaunch("open home page"))
        XCTAssertNil(FastVoiceFastPath.matchLeadingAppLaunch("打开文件夹里的报告"))
        XCTAssertNil(FastVoiceFastPath.matchLeadingAppLaunch("打开网易云课堂看课程"))
    }

    @MainActor
    func testCompoundLaunchAndModelLaunchBothDispatchBeforeStreamedTaps() async throws {
        var toolCalls: [(name: String, args: String)] = []
        var streamCalls = 0
        var receivedImageBlock = false
        var events: [FastVoiceActionEvent] = []
        var stepUptime: TimeInterval = 100.0

        let stubSelection = FastVoiceModelSelection(
            provider: .openrouter,
            model: Self.makeStubModel(id: "deepseek/deepseek-flash", reasoning: true, input: [.text, .image]),
            thinkingLevel: .off,
            apiReasoning: nil
        )

        let calcScreen = """
        app: Calculator (com.apple.calculator)
        elements (4):
         14 Button "5" (150, 560)
         16 Button "Multiply" (320, 480)
         20 Button "Equals" (320, 740)
        """

        let actions = FastVoiceActions(
            tool: { name, args in
                toolCalls.append((name, args))
                if name == "do", args.contains("com.apple.calculator") {
                    stepUptime += 0.34
                    return PokiCore.ToolAnswer(
                        text: calcScreen,
                        jpeg: args.contains(#""picture":true"#) ? Data([0xFF, 0xD8, 0xFF, 0xD9]) : nil,
                        isError: false,
                        readApp: "com.apple.calculator",
                        actionFinishedAt: Date(),
                        actionFinishedUptime: stepUptime
                    )
                }
                if name == "do" {
                    stepUptime += 0.16
                    return PokiCore.ToolAnswer(
                        text: "app: Calculator (com.apple.calculator)\ndid: tap\nstream_step: same_screen_dispatched (action sent; screen not re-read)",
                        jpeg: nil,
                        isError: false,
                        readApp: "com.apple.calculator",
                        actionFinishedAt: Date(),
                        actionFinishedUptime: stepUptime
                    )
                }
                return PokiCore.ToolAnswer(
                    text: calcScreen + "\n 2 StaticText \"25\" (300, 200)",
                    jpeg: nil,
                    isError: false,
                    readApp: "com.apple.calculator"
                )
            },
            resolveModel: { stubSelection },
            streamTurn: { _, _, messages, _ in
                streamCalls += 1
                var promptBody = ""
                for msg in messages {
                    if case .user(let user) = msg {
                        switch user.content {
                        case .text(let body):
                            promptBody += body
                        case .blocks(let blocks):
                            for block in blocks {
                                switch block {
                                case .text(let content):
                                    promptBody += content.text
                                case .image:
                                    receivedImageBlock = true
                                case .thinking, .toolCall:
                                    break
                                }
                            }
                        }
                    }
                }
                XCTAssertTrue(promptBody.contains("算五乘五"), "Remaining goal should be passed clearly: \(promptBody)")
                XCTAssertTrue(promptBody.contains("Completed actions: launch com.apple.calculator"), promptBody)
                return AsyncStream { continuation in
                    continuation.yield(.textDelta("launch com.apple.calculator\n"))
                    continuation.yield(.textDelta("tap 14\n"))
                    continuation.yield(.textDelta("tap 16\n"))
                    continuation.yield(.textDelta("tap 14\n"))
                    continuation.yield(.textDelta("tap 20\n"))
                    continuation.yield(.textDelta("done\n"))
                    continuation.yield(.done(.normal))
                    continuation.finish()
                }
            }
        )

        let outcome = await actions.run("打开计算器算五乘五") { events.append($0) }
        XCTAssertEqual(outcome, .dispatched, "Zero-tail-read streamed burst must report .dispatched rather than overclaiming verified business completion")
        XCTAssertEqual(streamCalls, 1, "Compound same-screen keypad steps must finish in one cloud turn")
        XCTAssertTrue(receivedImageBlock, "Image-capable Fast Voice models must receive the concurrent lightweight screenshot by default")

        guard toolCalls.count == 6 else { return XCTFail("Expected both launches and four taps, got \(toolCalls.count)") }
        XCTAssertTrue(toolCalls.allSatisfy { $0.name == "do" })
        XCTAssertTrue(toolCalls[1].args.contains(#""bundle":"com.apple.calculator""#))
        XCTAssertTrue(toolCalls[0].args.contains(#""bundle":"com.apple.calculator""#), toolCalls[0].args)
        XCTAssertTrue(toolCalls[0].args.contains(#""picture":true"#), toolCalls[0].args)
        XCTAssertNil(try JSON.parse(toolCalls[0].args)["fast_voice_dispatch_only"])
        XCTAssertFalse(toolCalls.contains { $0.args.contains("home") }, "Direct compound launch must never press Home")

        for call in toolCalls.dropFirst(2) {
            let parsed = try JSON.parse(call.args)
            XCTAssertEqual(parsed["actions"]?.array?.count, 1, "Each do call must keep 1 action for FastInputTiming & approvals")
            XCTAssertEqual(parsed["stream_continue"]?.bool, true, "Same-screen taps must opt into stream_continue")
            XCTAssertEqual(parsed["picture"]?.bool, false)
        }

        let committed = events.compactMap { event -> TimeInterval? in
            if case .inputCommitted(_, let uptime) = event { return uptime }
            return nil
        }
        XCTAssertEqual(committed.count, 6)
    }

    @MainActor
    func testStreamingExecutesFirstLineBeforeRestOfModelStreamArrives() async {
        let stubSelection = FastVoiceModelSelection(
            provider: .openai,
            model: Self.makeStubModel(id: "gpt-6.1-terra", reasoning: false),
            thinkingLevel: .off,
            apiReasoning: nil
        )
        var firstTapExecutedBeforeSecondChunk = false
        var continuationBox: AsyncStream<FastVoiceStreamEvent>.Continuation?
        var doCount = 0

        let actions = FastVoiceActions(
            tool: { name, _ in
                if name == "look" {
                    return PokiCore.ToolAnswer(
                        text: "app: Calculator (com.apple.calculator)\n 14 Button \"5\" (150, 560)\n 16 Button \"Multiply\" (320, 480)",
                        jpeg: nil,
                        isError: false,
                        readApp: "com.apple.calculator"
                    )
                }
                doCount += 1
                if doCount == 1 {
                    firstTapExecutedBeforeSecondChunk = true
                    continuationBox?.yield(.textDelta("tap 16\ndone\n"))
                    continuationBox?.yield(.done(.normal))
                    continuationBox?.finish()
                }
                return PokiCore.ToolAnswer(
                    text: "app: Calculator (com.apple.calculator)\ndid: tap\nstream_step: same_screen_dispatched",
                    jpeg: nil,
                    isError: false,
                    readApp: "com.apple.calculator",
                    actionFinishedAt: Date(),
                    actionFinishedUptime: 10.0 + Double(doCount) * 0.1
                )
            },
            resolveModel: { stubSelection },
            streamTurn: { _, _, _, _ in
                AsyncStream { continuation in
                    continuationBox = continuation
                    // Only emit the first complete line; keep stream open until tap 1 runs.
                    continuation.yield(.textDelta("tap 14\n"))
                }
            }
        )

        let outcome = await actions.run("按五和乘") { _ in }
        XCTAssertEqual(outcome, .dispatched)
        XCTAssertTrue(firstTapExecutedBeforeSecondChunk, "First complete action line must execute immediately without waiting for the rest of the stream")
        XCTAssertEqual(doCount, 2)
    }

    @MainActor
    func testDirectNavigationNeedsNoScreenRead() async {
        let commands: [(String, JSON)] = [
            ("回到主屏幕", ["button": "home"]),
            ("返回", ["back": true]),
            ("往下滚动", ["swipe": ["direction": "up", "distance": "scroll"]]),
        ]
        for (goal, expected) in commands {
            var inputs: [JSON] = []
            let actions = FastVoiceActions(tool: { name, args in
                XCTAssertEqual(name, "do")
                XCTAssertEqual(try? JSON.parse(args)["fast_voice_dispatch_only"]?.bool, true, args)
                if let action = try? JSON.parse(args)["actions"]?.array?.first { inputs.append(action) }
                return PokiCore.ToolAnswer(text: "did: ok", jpeg: nil, isError: false)
            })
            let result = await actions.run(goal) { _ in }
            XCTAssertEqual(inputs, [expected])
            XCTAssertEqual(result, .completed)
        }
    }

    @MainActor
    func testNavigationForwardsRepeatedHomeAndUsesReturnedScreen() async {
        let initial = "app: Example\n 1 Button \"Next\" (20, 40)"
        let popup = "app: Example\n 2 Alert \"Continue?\" (90, 60)\n 3 Button \"OK\" (60, 90)"
        let (inputs, result) = await replayActions(
            before: initial, result: popup, goal: "打开下一步并返回桌面",
            turns: ["tap 1\n", "tap @\"OK\"\nbutton home\nwait 500\nbutton home\ndone\n"]
        )
        XCTAssertEqual(inputs, [["tap": 1], ["tap": 3], ["button": "home"], ["wait": 500], ["button": "home"]])
        XCTAssertEqual(result, .completed)
    }

    @MainActor
    func testPokiScreenSuggestsLaunchInsteadOfHome() {
        let normalized = FastVoiceActions.formattedScreenText(
            for: "poki: Poki is in front. Start the task in its app: do {launch: \"bundle id\"}. To search for an app, send {button: \"home\"} by itself."
        )
        XCTAssertFalse(normalized.contains(#"{button: "home"}"#))
        XCTAssertTrue(normalized.contains("launch <app_name_or_bundle_id>"))
    }

    @MainActor
    func testFirstLookRequestsOnePictureEvenForCollapsedTrees() async {
        let stubSelection = FastVoiceModelSelection(
            provider: .openai,
            model: Self.makeStubModel(id: "gpt-6.1-terra", reasoning: false, input: [.text, .image]),
            thinkingLevel: .off,
            apiReasoning: nil
        )

        var lookArgs: [String] = []
        var sawImageBlock = false
        let actions = FastVoiceActions(
            tool: { name, args in
                if name == "look" {
                    lookArgs.append(args)
                    if args.contains(#""picture":true"#) {
                        return PokiCore.ToolAnswer(
                            text: "app: com.example.web\n[collapsed] WebView",
                            jpeg: Data([0xFF, 0xD8, 0xFF, 0xD9]),
                            isError: false,
                            readApp: "com.example.web"
                        )
                    }
                    return PokiCore.ToolAnswer(
                        text: "app: com.example.web\n[collapsed] WebView",
                        jpeg: nil,
                        isError: false,
                        readApp: "com.example.web"
                    )
                }
                return PokiCore.ToolAnswer(text: "ok", jpeg: nil, isError: false)
            },
            resolveModel: { stubSelection },
            streamTurn: { _, _, messages, _ in
                for msg in messages {
                    if case .user(let user) = msg, case .blocks(let blocks) = user.content {
                        if blocks.contains(where: { block in
                            if case .image = block { return true }
                            return false
                        }) {
                            sawImageBlock = true
                        }
                    }
                }
                return AsyncStream { continuation in
                    continuation.yield(.textDelta("done\n"))
                    continuation.yield(.done(.normal))
                    continuation.finish()
                }
            }
        )

        let outcome = await actions.run("点页面中间按钮") { _ in }
        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(lookArgs.count, 1, "Image-capable models request the concurrent lightweight picture on the first look without an extra round-trip")
        XCTAssertTrue(lookArgs[0].contains(#""picture":true"#))
        XCTAssertTrue(sawImageBlock, "Concurrent picture must be attached to the model turn")
    }

    @MainActor
    func testSuccessfulPageTextCannotBlockActionsOrTriggerAnotherLook() async {
        let page = "app: Store\n[collapsed] WebView\nwaiting for approval\nnot sent\n 1 Button \"Pay\" (40, 300)"
        let (calls, result) = await replayActions(
            before: page, result: page, goal: "Select Pay", turns: ["tap 1\ntap 2\ndone\n"], vision: true
        )
        XCTAssertEqual(calls, [["tap": 1], ["tap": 2]])
        XCTAssertEqual(result, .completed)
    }

    @MainActor
    func testRepeatedTapsAndWaitsOnAnUnchangedPageRunUntilDone() async {
        let page = "app: Example\nscreen_changed: false\n 1 Button \"More\" (20, 40)"
        let commands: [(String, JSON)] = [("tap 70 222", ["tap": [70, 222]]), ("wait 500", ["wait": 500])]
        for (command, input) in commands {
            let (calls, outcome) = await replayActions(
                before: page, goal: "Repeat", turns: Array(repeating: command + "\n", count: 16) + ["done\n"]
            )
            XCTAssertEqual(calls, Array(repeating: input, count: 16))
            XCTAssertEqual(outcome, .completed)
        }
    }

    @MainActor
    private func replayActions(
        before: String,
        typed: String? = nil,
        result: String? = nil,
        goal: String = "Post Sample in Thread A",
        turns: [String],
        splitStream: Bool = false,
        app: String = "com.example",
        launchesApp: Bool = false,
        cancelAfterTyping: Bool = false,
        expectsPriorTap: Bool = false,
        vision: Bool = false
    ) async -> ([JSON], FastVoiceRunOutcome) {
        let selection = FastVoiceModelSelection(
            provider: .openai,
            model: Self.makeStubModel(id: "test", reasoning: false, input: vision ? [.text, .image] : [.text]),
            thinkingLevel: .off,
            apiReasoning: nil
        )
        var screen = before
        var inputs: [JSON] = []
        var modelCalls = 0
        var reads = 0
        var replies = turns.makeIterator()
        let actions = FastVoiceActions(
            tool: { name, args in
                if name == "look" { reads += 1 }
                if name == "do", let request = try? JSON.parse(args), let batch = request["actions"]?.array, let action = batch.first {
                    XCTAssertEqual(batch.count, 1)
                    let flag: JSON? = expectsPriorTap && action["type"] != nil ? .bool(true) : nil
                    XCTAssertEqual(request["fast_voice_prior_tap"], flag, args)
                    inputs.append(action)
                    screen = action["type"] != nil ? typed ?? before : result ?? before
                }
                return PokiCore.ToolAnswer(text: screen, jpeg: nil, isError: false, readApp: app,
                                           actionFinishedAt: name == "do" ? Date() : nil,
                                           actionFinishedUptime: name == "do" ? 1 : nil)
            },
            resolveModel: { selection },
            streamTurn: { _, _, messages, _ in
                guard case .user(let user) = messages.first, case .text(let prompt) = user.content else {
                    XCTFail("Expected the current screen")
                    throw CancellationError()
                }
                XCTAssertTrue(prompt.contains(screen), prompt)
                modelCalls += 1
                guard let lines = replies.next() else {
                    XCTFail("Unexpected model round")
                    throw CancellationError()
                }
                return AsyncStream { continuation in
                    for chunk in splitStream ? lines.map(String.init) : [lines] {
                        continuation.yield(.textDelta(chunk))
                    }
                    continuation.yield(.done(.normal))
                    continuation.finish()
                }
            }
        )
        let outcome = await actions.run(goal) { event in
            if cancelAfterTyping, case .inputCommitted(true, _) = event { actions.cancel() }
        }
        XCTAssertEqual(reads, launchesApp ? 0 : 1)
        XCTAssertEqual(modelCalls, turns.count)
        return (inputs, outcome)
    }

    @MainActor
    func testAfterTypingOnlyModelActionsReachTheTool() async {
        let before = "app: Example   screen: 390x844 pt\n 2 TextView \"\" [20,420,260,40]\n 3 Button \"Post\" [300,420,70,40]"
        let typed = """
            app: Example   screen: 390x844 pt
             2 TextView "Sample" [20,420,260,40]
             3 Button "More" [300,420,70,40]
             8 Button "Post" [30,220,70,40]
             9 Key "Return" [300,765,80,44]
            """
        let write: JSON = ["type": "Sample", "ref": 2]
        let cases: [(String, [JSON])] = [
            ("tap 3\n", [["tap": 3]]),
            ("tap 65 240\n", [["tap": [65, 240]]]),
            ("tap @\"Post\"\n", [["tap": 8]]),
            ("key return\n", [["key": "return"]]),
            ("key enter\n", [["key": "enter"]]),
            ("tap 8\ntap 3\n", [["tap": 8], ["tap": 3]]),
            ("", []),
        ]
        for goal in ["Send Sample", "只输入 Sample"] {
            for (command, expected) in cases {
                let (actions, outcome) = await replayActions(
                    before: before, typed: typed, goal: goal,
                    turns: ["type \"Sample\" ref 2\n\(command)done\nkey return\n"], splitStream: true
                )
                XCTAssertEqual(actions, [write] + expected, command)
                XCTAssertEqual(outcome, .completed, command)
            }
        }
    }

    @MainActor
    func testSendAppearsOnlyInTheScreenReturnedByTyping() async {
        let before = "app: ChatGPT\n 2 TextView \"\" [20,420,260,40]"
        let typed = "app: ChatGPT\n+6 TextView \"Sample\" [20,420,260,40]\n+8 Button \"发送消息\" [300,420,70,40]"
        let (inputs, outcome) = await replayActions(
            before: before, typed: typed, goal: "打开 ChatGPT 发送“Sample”",
            turns: ["type \"Sample\" ref 2\n", "tap 8\ndone\n"], app: "com.openai.chat", launchesApp: true
        )
        XCTAssertEqual(inputs, [["launch": ["bundle": "com.openai.chat"]], ["type": "Sample", "ref": 2], ["tap": 8]])
        XCTAssertEqual(outcome, .completed)
    }

    @MainActor
    func testMissingOrAmbiguousLabelDoesNotGuessAnotherButton() async {
        let before = "app: Example\n 2 TextView \"\" [20,420,260,40]\n 3 Key \"Return\" [300,765,80,44]"
        for typed in [before, before + "\n 4 Button \"Send\" (50, 40)\n 5 Button \"Send\" (250, 40)"] {
            let (inputs, outcome) = await replayActions(
                before: before, typed: typed, turns: ["type \"Sample\" ref 2\ntap @\"Send\"\ndone\n"]
            )
            XCTAssertEqual(inputs, [["type": "Sample", "ref": 2]])
            guard case .failed = outcome else { return XCTFail("The label has no unique target") }
        }
    }

    @MainActor
    func testSupersededTurnNeverSendsOrReportsSuccessAfterALateReceipt() async {
        let selection = FastVoiceModelSelection(
            provider: .openai, model: Self.makeStubModel(id: "test", reasoning: false, input: [.text]),
            thinkingLevel: .off, apiReasoning: nil
        )
        let before = "app: Example\n 2 TextView \"\" [20,420,260,40]\n 3 Button \"Send\" [300,420,70,40]"
        let typed = before.replacingOccurrences(of: "\"\"", with: "\"Sample\"")
        for waitForSend in [false, true] {
            var held: CheckedContinuation<PokiCore.ToolAnswer, Never>?
            var calls: [JSON] = []
            var modelCalls = 0
            let actions = FastVoiceActions(
                tool: { name, args in
                    if name == "do", let request = try? JSON.parse(args), let action = request["actions"]?.array?.first {
                        if action["tap"] != nil {
                            XCTAssertEqual(request["stream_continue"]?.bool, true, args)
                        }
                        calls.append(action)
                        if waitForSend ? action["tap"] != nil : action["type"] != nil {
                            return await withCheckedContinuation { held = $0 }
                        }
                        if action["type"] != nil {
                            return PokiCore.ToolAnswer(text: typed, jpeg: nil, isError: false, readApp: "com.example",
                                                       actionFinishedAt: Date(), actionFinishedUptime: 1)
                        }
                    }
                    return PokiCore.ToolAnswer(text: before, jpeg: nil, isError: false, readApp: "com.example")
                },
                resolveModel: { selection },
                streamTurn: { _, _, _, _ in
                    modelCalls += 1
                    return AsyncStream { continuation in
                        continuation.yield(.textDelta("type \"Sample\" ref 2\ntap 3\nkey return\ntap 3\ndone\n"))
                        continuation.yield(.done(.normal))
                        continuation.finish()
                    }
                }
            )
            let first = Task { await actions.run("Send Sample") { _ in } }
            for _ in 0..<1000 where held == nil { await Task.yield() }
            guard let held else { first.cancel(); return XCTFail("Expected an in-flight input") }
            let next = await actions.run("回到主屏幕") { _ in }
            held.resume(returning: PokiCore.ToolAnswer(text: typed, jpeg: nil, isError: false, readApp: "com.example",
                                                      actionFinishedAt: Date(), actionFinishedUptime: 2))
            let result = await first.value
            XCTAssertEqual(result, .cancelled)
            XCTAssertEqual(next, .completed)
            XCTAssertEqual(modelCalls, 1)
            let expected: [JSON] = [["type": "Sample", "ref": 2]] + (waitForSend ? [["tap": 3]] : []) + [["button": "home"]]
            XCTAssertEqual(calls, expected)
        }
    }

    @MainActor
    func testSearchLineBreakAndSubmitUseCurrentControlsWithoutReadingBackText() async {
        let input: JSON = ["type": "Sample", "ref": 2]
        let cases: [(String, String, String, String, JSON)] = [
            ("SearchField", "搜索 Sample", "key return", "Key \"搜索\" [300,765,80,44]", ["key": "return"]),
            ("TextView", "输入 Sample 然后换行", "key enter", "Key \"换行\" [300,765,80,44]", ["key": "enter"]),
            ("TextField", "在表单中输入 Sample 然后点击提交", "tap @\"提交\"", "Button \"提交\" [320,530,52,30]", ["tap": 4]),
        ]
        for (role, goal, command, control, expected) in cases {
            let first = "type \"Sample\" ref 2\n\(command)\ndone\n"
            let header = "app: Example   screen: 390x844 pt"
            let before = """
                \(header)
                 2 \(role) "" [54,530,257,30] (empty input field)
                 3 \(control)
                """
            let typed = """
                \(header)
                did: type "Sample" (typed); the field now reads "" (sent, 1 ms)
                 3 Button "发送" [320,430,52,30]
                +4 \(control)
                """
            for (start, screen) in [
                (before, typed + "\n 2 \(role) \"\" [54,530,257,30] (empty input field)"),
                (before.replacingOccurrences(of: "\"\"", with: "\"Field = Saved\""), typed),
                (before, typed + "\n+5 \(role) \"Field = Sam…\" [20,460,260,36] (input field)"),
            ] {
                let (actions, outcome) = await replayActions(
                    before: start, typed: screen, result: screen, goal: goal,
                    turns: [first], splitStream: true
                )
                XCTAssertEqual(actions, [input, expected], command)
                XCTAssertEqual(outcome, .completed, command)
            }
            let (cancelled, stop) = await replayActions(
                before: before, typed: typed, goal: goal, turns: [first], cancelAfterTyping: true
            )
            XCTAssertEqual(cancelled, [input])
            XCTAssertEqual(stop, .cancelled)
        }
    }

    @MainActor
    func testTypeUsesTheRequestedRefOrCurrentFocusAcrossKeyboardChanges() async {
        let header = "app: Example   screen: 390x844 pt"
        let other = header + "\n 2 Other \"Editor\" [50,704,302,40]"
        let button = header + "\n 2 Button \"输入消息\" [54,770,257,30]"
        let editor = header + "\n~2 TextView \"\" [54,530,257,30] (empty input field)"
        let typed = editor + "\n+5 Key \"发送\" [300,765,80,44]"
        let tap: JSON = ["tap": [183, 785]]
        let write: JSON = ["type": "Sample", "ref": 2]
        let submit = "type \"Sample\" ref 2\ntap @\"发送\"\ndone\n"
        let cases: [(String, String, [String], [JSON], Bool)] = [
            (other, other, [submit], [write], false),
            (button, other, ["tap 114 123\n", submit], [["tap": [114, 123]], write], false),
            (button, editor, ["tap 183 785\n", submit], [tap, write], false),
            (button, editor, ["tap 183 785\n" + submit], [tap, write], true),
            (button, other, ["tap 2\n" + submit], [["tap": 2], write], true),
            (button, editor, ["tap 183 785\nwait 200\n" + submit], [tap, ["wait": 200], write], false),
            (button, editor, ["tap 183 785\ntype \"Sample\"\ntap @\"发送\"\ndone\n"], [tap, ["type": "Sample"]], false),
        ]
        for (screen, afterTap, replies, expected, priorTap) in cases {
            let (calls, outcome) = await replayActions(
                before: screen, typed: typed, result: afterTap, goal: "发送 Sample", turns: replies,
                splitStream: true, expectsPriorTap: priorTap
            )
            XCTAssertEqual(calls, expected + [["tap": 5]])
            XCTAssertEqual(outcome, .completed)
        }
    }

    @MainActor
    func testSearchReturnPassesResultsToTheNextModelTurn() async {
        let before = """
            app: Example
             1 NavigationBar "Search" [0,20,390,44]
             15 SearchField "" [20,80,260,40] (empty input field)
             18 Button "Cancel" [300,80,70,40]
             19 Key "Search" [300,765,80,40]
            """
        let typed = before.replacingOccurrences(of: "15 SearchField \"\"", with: "16 SearchField \"Sample\"")
            .replacingOccurrences(of: "empty input", with: "input")
        let results = typed + "\n 17 Button \"Sample\" [20,140,260,40]"
        let search = "type \"Sample\" ref 15\nkey return\n"
        let query: [JSON] = [["type": "Sample", "ref": 15], ["key": "return"]]
        let goal = "Search for Sample and open the first result"
        for ref in [17, 18] {
            let (actions, outcome) = await replayActions(
                before: before, typed: typed, result: results, goal: goal,
                turns: [search, "tap \(ref)\ndone\n"]
            )
            XCTAssertEqual(actions, query + [["tap": .number(Double(ref))]])
            XCTAssertEqual(outcome, .completed)
        }
    }

    @MainActor
    func testKeyboardPopUpAndTypeDoNotTriggerScreenChangedStopAndAllowVoiceToTextSend() async {
        let stubSelection = FastVoiceModelSelection(
            provider: .openai,
            model: Self.makeStubModel(id: "gpt-6.1-terra", reasoning: false, input: [.text]),
            thinkingLevel: .off,
            apiReasoning: nil
        )

        // 1. Coordinate tap -> wait -> type -> key return -> done when keyboard pops up (`screen_changed: true`)
        // must flow straight through without being killed by `screen_changed`.
        var tapTypeDoArgs: [String] = []
        var tapTypeDecisions: [String] = []
        let tapTypeActions = FastVoiceActions(
            tool: { name, args in
                if name == "look" {
                    return PokiCore.ToolAnswer(
                        text: "app: 微信\nelements (4):\n 1 Button \"语音\" [8,792,32,32]\n 2 TextField \"\" [48,797,266,36] (empty input field)\n 3 Button \"表情\" [322,792,32,32]\n 4 Button \"更多\" [362,792,32,32]",
                        jpeg: nil,
                        isError: false,
                        readApp: "com.tencent.xin"
                    )
                }
                tapTypeDoArgs.append(args)
                if args.contains(#""tap""#) {
                    return PokiCore.ToolAnswer(
                        text: "app: 微信\ndid: tap [181, 815]\nscreen_changed: true (the elements changed)\nelements (5):\n 1 Button \"语音\" [8,445,32,32]\n~2 TextField \"\" [48,450,266,36] (empty input field)\n+5 Button \"发送\" [300,810,90,40] (keyboard key)",
                        jpeg: nil,
                        isError: false,
                        readApp: "com.tencent.xin",
                        actionFinishedAt: Date(),
                        actionFinishedUptime: 60.1
                    )
                }
                if args.contains(#""type""#) {
                    return PokiCore.ToolAnswer(
                        text: "app: 微信\ndid: type \"你好\"\nscreen_changed: true (the elements changed)\nelements (5):\n 1 Button \"语音\" [8,445,32,32]\n~2 TextField \"你好\" [48,450,266,36]\n 5 Button \"发送\" [300,810,90,40] (keyboard key)",
                        jpeg: nil,
                        isError: false,
                        readApp: "com.tencent.xin",
                        actionFinishedAt: Date(),
                        actionFinishedUptime: 60.3
                    )
                }
                return PokiCore.ToolAnswer(
                    text: "app: 微信\ndid: ok\nscreen_changed: true (the elements changed)\nelements (4):\n 1 Button \"语音\" [8,445,32,32]\n 2 TextField \"\" [48,450,266,36] (empty input field)",
                    jpeg: nil,
                    isError: false,
                    readApp: "com.tencent.xin",
                    actionFinishedAt: Date(),
                    actionFinishedUptime: 60.5
                )
            },
            resolveModel: { stubSelection },
            streamTurn: { _, _, _, _ in
                return AsyncStream { continuation in
                    continuation.yield(.textDelta("tap 181 815\nwait 200\ntype \"你好\" ref 2\nkey return\ndone\n"))
                    continuation.yield(.done(.normal))
                    continuation.finish()
                }
            }
        )
        tapTypeActions.decisionLog = { tapTypeDecisions.append($0) }

        let tapTypeOutcome = await tapTypeActions.run("发你好") { _ in }
        XCTAssertEqual(tapTypeOutcome, .completed)
        XCTAssertEqual(tapTypeDoArgs.count, 4, "Keyboard pop-up and typing screen_changed must not block wait, type, or key return: \(tapTypeDoArgs)")
        XCTAssertTrue(tapTypeDoArgs[2].contains(#""type":"你好""#), tapTypeDoArgs[2])
        XCTAssertTrue(tapTypeDoArgs[3].contains(#""key":"return""#), tapTypeDoArgs[3])
        XCTAssertFalse(tapTypeDecisions.contains { $0.contains("reason=screen_changed") }, "Normal keyboard/typing updates must never log screen_changed refusal: \(tapTypeDecisions)")

        // 2. Voice mode (`文本` + `按住 说话`) -> tap `文本` -> wait -> next turn sees empty TextField -> `type` + `key return` + `done`.
        var voiceMode = true
        var voiceTurns = 0
        var voiceDoArgs: [String] = []
        let voiceToTextActions = FastVoiceActions(
            tool: { name, args in
                if name == "look" {
                    let body = voiceMode
                        ? "app: 微信\nelements (5):\n 9 NavigationBar \"文件传输助手\" [0,54,402,44]\n 1 Button \"文本\" [8,792,32,32]\n 2 Button \"按住 说话\" [48,792,266,36]\n 3 Button \"表情\" [322,792,32,32]\n 4 Button \"更多\" [362,792,32,32]"
                        : "app: 微信\nelements (5):\n 9 NavigationBar \"文件传输助手\" [0,54,402,44]\n 1 Button \"语音\" [8,792,32,32]\n 2 TextField \"\" [48,797,266,36] (empty input field)\n 3 Button \"表情\" [322,792,32,32]\n 4 Button \"更多\" [362,792,32,32]"
                    return PokiCore.ToolAnswer(text: body, jpeg: nil, isError: false, readApp: "com.tencent.xin")
                }
                voiceDoArgs.append(args)
                if args.contains(#""tap":1"#) {
                    voiceMode = false
                    return PokiCore.ToolAnswer(
                        text: "app: 微信\ndid: tap 1\nstream_step: same_screen_dispatched",
                        jpeg: nil,
                        isError: false,
                        readApp: "com.tencent.xin",
                        actionFinishedAt: Date(),
                        actionFinishedUptime: 70.1
                    )
                }
                if args.contains(#""wait""#) {
                    return PokiCore.ToolAnswer(
                        text: "app: 微信\ndid: wait 200 ms\nscreen_changed: true (the elements changed)\nelements (5):\n 9 NavigationBar \"文件传输助手\" [0,54,402,44]\n 1 Button \"语音\" [8,792,32,32]\n 2 TextField \"\" [48,797,266,36] (empty input field)\n 3 Button \"表情\" [322,792,32,32]\n 4 Button \"更多\" [362,792,32,32]",
                        jpeg: nil,
                        isError: false,
                        readApp: "com.tencent.xin",
                        actionFinishedAt: Date(),
                        actionFinishedUptime: 70.3
                    )
                }
                return PokiCore.ToolAnswer(
                    text: "app: 微信\ndid: ok\nscreen_changed: true (the elements changed)\nelements (5):\n 9 NavigationBar \"文件传输助手\" [0,54,402,44]\n 1 Button \"语音\" [8,445,32,32]\n 2 TextField \"你好\" [48,450,266,36]\n 5 Key \"发送\" [300,810,90,40]",
                    jpeg: nil,
                    isError: false,
                    readApp: "com.tencent.xin",
                    actionFinishedAt: Date(),
                    actionFinishedUptime: 70.6
                )
            },
            resolveModel: { stubSelection },
            streamTurn: { _, _, messages, _ in
                voiceTurns += 1
                var prompt = ""
                if let first = messages.first, case .user(let user) = first, case .text(let body) = user.content {
                    prompt = body
                }
                if voiceTurns == 1 {
                    XCTAssertTrue(prompt.contains("Button \"文本\""), prompt)
                    return AsyncStream { continuation in
                        continuation.yield(.textDelta("tap 1\nwait 200\n"))
                        continuation.yield(.done(.normal))
                        continuation.finish()
                    }
                }
                XCTAssertTrue(prompt.contains("TextField \"\""), prompt)
                return AsyncStream { continuation in
                    continuation.yield(.textDelta("type \"你好\" ref 2\nkey return\ndone\n"))
                    continuation.yield(.done(.normal))
                    continuation.finish()
                }
            }
        )
        let voiceOutcome = await voiceToTextActions.run("给文件传输助手发你好") { _ in }
        XCTAssertEqual(voiceOutcome, .completed)
        XCTAssertEqual(voiceTurns, 2)
        XCTAssertEqual(voiceDoArgs.count, 4)
        XCTAssertTrue(voiceDoArgs[2].contains(#""type":"你好""#), voiceDoArgs[2])
        XCTAssertTrue(voiceDoArgs[3].contains(#""key":"return""#), voiceDoArgs[3])

        // Old field numbers can become keyboard keys when the keyboard opens.
        var renumberDoArgs: [String] = []
        var renumberDecisions: [String] = []
        let renumberActions = FastVoiceActions(
            tool: { name, args in
                if name == "look" {
                    return PokiCore.ToolAnswer(
                        text: "app: 微信\nelements (5):\n 9 NavigationBar \"文件传输助手\" [0,54,402,44]\n 1 Button \"语音\" [8,792,32,32]\n 2 TextField \"\" [48,797,266,36] (empty input field)\n 3 Button \"表情\" [322,792,32,32]\n 4 Button \"更多\" [362,792,32,32]",
                        jpeg: nil,
                        isError: false,
                        readApp: "com.tencent.xin"
                    )
                }
                renumberDoArgs.append(args)
                if args.contains(#""tap""#) {
                    return PokiCore.ToolAnswer(
                        text: "app: 微信\ndid: tap [181, 815]\nscreen_changed: true (the elements changed)\nelements (30; a new screen: numbered from 1 again, the numbers of the read before no longer apply):\n 1 NavigationBar \"文件传输助手\" [0,54,402,44]\n 2 Key \"q\" [0,560,38,44]\n 18 TextField \"\" [48,450,266,36] (empty input field)",
                        jpeg: nil,
                        isError: false,
                        readApp: "com.tencent.xin",
                        actionFinishedAt: Date(),
                        actionFinishedUptime: 80.1
                    )
                }
                return PokiCore.ToolAnswer(
                    text: "app: 微信\ndid: ok\nscreen_changed: true (the elements changed)\nelements (30):\n 1 NavigationBar \"文件传输助手\" [0,54,402,44]\n 2 Key \"q\" [0,560,38,44]\n 18 TextField \"你好\" [48,450,266,36]\n 19 Key \"发送\" [300,810,90,40]",
                    jpeg: nil,
                    isError: false,
                    readApp: "com.tencent.xin",
                    actionFinishedAt: Date(),
                    actionFinishedUptime: 80.3
                )
            },
            resolveModel: { stubSelection },
            streamTurn: { _, _, _, _ in
                return AsyncStream { continuation in
                    continuation.yield(.textDelta("tap 181 815\ntype \"你好\" ref 2\nkey return\ndone\n"))
                    continuation.yield(.done(.normal))
                    continuation.finish()
                }
            }
        )
        renumberActions.decisionLog = { renumberDecisions.append($0) }
        let renumberOutcome = await renumberActions.run("发你好") { _ in }
        XCTAssertEqual(renumberOutcome, .completed)
        guard renumberDoArgs.count == 3 else { return XCTFail("Expected exactly three actions") }
        XCTAssertEqual(try? JSON.parse(renumberDoArgs[1])["fast_voice_prior_tap"]?.bool, true)
        // Core owns the binding between the model's numbered target and the moved native editor.
        XCTAssertEqual(try? JSON.parse(renumberDoArgs[1])["actions"]?.array, [["type": "你好", "ref": 2]])
        XCTAssertTrue(renumberDoArgs[2].contains(#""key":"return""#))
        XCTAssertTrue(renumberDoArgs[1].contains(#""type":"你好""#), renumberDoArgs[1])
        XCTAssertFalse(renumberDecisions.contains { $0.contains("reason=target_changed") || $0.contains("reason=screen_changed") }, renumberDecisions.joined(separator: "\n"))

        var labelChangeDoArgs: [String] = []
        let labelChangeActions = FastVoiceActions(
            tool: { name, args in
                if name == "look" {
                    return PokiCore.ToolAnswer(
                        text: "app: 微信\nelements (3):\n 1 NavigationBar \"文件传输助手\" [0,54,402,44]\n 2 TextField \"消息\" [48,797,266,36]\n 3 Button \"更多\" [362,792,32,32]",
                        jpeg: nil,
                        isError: false,
                        readApp: "com.tencent.xin"
                    )
                }
                labelChangeDoArgs.append(args)
                return PokiCore.ToolAnswer(
                    text: "app: 微信\ndid: ok\nscreen_changed: true (the elements changed)\nelements (3):\n 1 NavigationBar \"文件传输助手\" [0,54,402,44]\n~2 TextField \"\(args.contains("继续") ? "草稿" : "消息")\" [48,450,266,36]\n 3 Button \"更多\" [362,445,32,32]",
                    jpeg: nil,
                    isError: false,
                    readApp: "com.tencent.xin",
                    actionFinishedAt: Date(),
                    actionFinishedUptime: 90.2
                )
            },
            resolveModel: { stubSelection },
            streamTurn: { _, _, _, _ in
                return AsyncStream { continuation in
                    continuation.yield(.textDelta("tap 181 815\ntype \"继续\" ref 2\nkey return\ndone\n"))
                    continuation.yield(.done(.normal))
                    continuation.finish()
                }
            }
        )
        let labelChangeOutcome = await labelChangeActions.run("继续发消息") { _ in }
        XCTAssertEqual(labelChangeOutcome, .completed)
        XCTAssertEqual(labelChangeDoArgs.count, 3)
        XCTAssertTrue(labelChangeDoArgs.contains { $0.contains(#""key":"return""#) })
        XCTAssertTrue(labelChangeDoArgs[1].contains(#""type":"继续""#), labelChangeDoArgs[1])
    }

    @MainActor
    func testFastVoiceVisionModelSendsConcurrentPicturePerTurnAndSkipsForTextOnlyModel() async {
        let visionSelection = FastVoiceModelSelection(
            provider: .openrouter,
            model: Self.makeStubModel(id: "openai/gpt-6.1-terra", reasoning: false, input: [.text, .image]),
            thinkingLevel: .off,
            apiReasoning: nil
        )
        let sampleJPEG = Data([0xFF, 0xD8, 0xFF, 0xD9])
        var visionToolCalls: [(name: String, args: String)] = []
        var visionTurnImageCounts: [Int] = []
        var visionDecisions: [String] = []
        var visionRound = 0

        let visionActions = FastVoiceActions(
            tool: { name, args in
                visionToolCalls.append((name, args))
                let jpeg: Data? = args.contains(#""picture":true"#) ? sampleJPEG : nil
                if name == "look" {
                    return PokiCore.ToolAnswer(
                        text: "app: 微信\nelements (4):\n 3 Button \"文本\" [8,792,32,36]\n 4 Button \"按住 说话\" [48,792,266,40]\n 5 Button \"表情\" [322,796,32,32]\n 6 Button \"更多\" [362,796,32,32]",
                        jpeg: jpeg,
                        isError: false,
                        readApp: "com.tencent.xin"
                    )
                }
                if args.contains(#""tap":3"#) {
                    return PokiCore.ToolAnswer(
                        text: "app: 微信\ndid: tap 3\nstream_step: same_screen_dispatched",
                        jpeg: nil,
                        isError: false,
                        readApp: "com.tencent.xin",
                        actionFinishedAt: Date(),
                        actionFinishedUptime: 10.1
                    )
                }
                return PokiCore.ToolAnswer(
                    text: "app: 微信\ndid: ok\nelements (4):\n 7 Button \"语音\" [8,525,32,36]\n 8 TextField \"\(args.contains("secret-draft") ? "secret-draft" : "")\" [54,530,257,30] (input field)\n 9 Key \"发送\" [300,810,90,40]\n 5 Button \"表情\" [322,529,32,32]\n 6 Button \"更多\" [362,529,32,32]",
                    jpeg: jpeg,
                    isError: false,
                    readApp: "com.tencent.xin",
                    actionFinishedAt: Date(),
                    actionFinishedUptime: 10.2
                )
            },
            resolveModel: { visionSelection },
            streamTurn: { _, _, messages, _ in
                visionRound += 1
                var images = 0
                for msg in messages {
                    if case .user(let user) = msg, case .blocks(let blocks) = user.content {
                        for block in blocks {
                            if case .image = block { images += 1 }
                        }
                    }
                }
                visionTurnImageCounts.append(images)
                let lines: String = switch visionRound {
                case 1: "tap 3\n"
                case 2: "tap 182 812\ntype \"secret-draft\" ref 8\n"
                default: "tap 9\ndone\n"
                }
                return AsyncStream { continuation in
                    continuation.yield(.textDelta(lines))
                    continuation.yield(.done(.normal))
                    continuation.finish()
                }
            }
        )
        visionActions.decisionLog = { visionDecisions.append($0) }
        let visionOutcome = await visionActions.run("在微信发消息") { _ in }
        XCTAssertEqual(visionOutcome, .completed)
        XCTAssertEqual(visionTurnImageCounts, [1, 1, 1], "Every model round for an image-capable model must attach the concurrent JPEG")
        let visionLooks = visionToolCalls.filter { $0.name == "look" }
        XCTAssertEqual(visionLooks.count, 2)
        XCTAssertTrue(visionLooks.allSatisfy { $0.args.contains(#""picture":true"#) }, "\(visionLooks)")
        let nonStreamDos = visionToolCalls.filter { $0.name == "do" && !$0.args.contains(#""stream_continue":true"#) }
        XCTAssertFalse(nonStreamDos.isEmpty)
        XCTAssertEqual(nonStreamDos.map { $0.args.contains(#""picture":true"#) }, [true, true])
        let sends = visionToolCalls.filter { $0.args.contains(#""tap":9"#) }
        XCTAssertEqual(sends.count, 1)
        XCTAssertTrue(sends.first?.args.contains(#""stream_continue":true"#) == true)
        XCTAssertTrue(visionDecisions.contains { $0.contains("action=tap target=WeChat.Button ref=3 pt=24,810 reason=none") }, "\(visionDecisions)")
        XCTAssertTrue(visionDecisions.contains { $0.contains("action=tap target=WeChat pt=182,812 reason=none") }, "\(visionDecisions)")
        XCTAssertFalse(visionDecisions.joined().contains("secret-draft"))
        XCTAssertFalse(visionDecisions.joined().contains("文本"))

        // 2. Text-only model: must keep `picture: false` and never attach image blocks.
        let textOnlySelection = FastVoiceModelSelection(
            provider: .deepseek,
            model: Self.makeStubModel(id: "deepseek-chat", reasoning: false, input: [.text]),
            thinkingLevel: .off,
            apiReasoning: nil
        )
        var textOnlyToolCalls: [(name: String, args: String)] = []
        var textOnlySawImage = false
        var field = ""
        let textOnlyActions = FastVoiceActions(
            tool: { name, args in
                textOnlyToolCalls.append((name, args))
                if let text = try? JSON.parse(args)["actions"]?.array?.first?["type"]?.text {
                    field = text
                }
                return PokiCore.ToolAnswer(
                    text: "app: 微信\nelements (2):\n 7 Button \"语音\" [8,792,32,36]\n 8 TextField \"\(field)\" [54,797,257,30]",
                    jpeg: args.contains(#""picture":true"#) ? sampleJPEG : nil,
                    isError: false,
                    readApp: "com.tencent.xin",
                    actionFinishedAt: name == "do" ? Date() : nil,
                    actionFinishedUptime: name == "do" ? 11 : nil
                )
            },
            resolveModel: { textOnlySelection },
            streamTurn: { _, _, messages, _ in
                for msg in messages {
                    if case .user(let user) = msg, case .blocks(let blocks) = user.content {
                        if blocks.contains(where: { if case .image = $0 { return true }; return false }) {
                            textOnlySawImage = true
                        }
                    }
                }
                return AsyncStream { continuation in
                    continuation.yield(.textDelta("type \"hi\" ref 8\ndone\n"))
                    continuation.yield(.done(.normal))
                    continuation.finish()
                }
            }
        )
        let textOnlyOutcome = await textOnlyActions.run("打字") { _ in }
        XCTAssertEqual(textOnlyOutcome, .completed)
        XCTAssertEqual(field, "hi")
        XCTAssertFalse(textOnlySawImage)
        XCTAssertTrue(textOnlyToolCalls.allSatisfy { $0.args.contains(#""picture":false"#) }, "\(textOnlyToolCalls)")
    }

    @MainActor
    func testDoneFinishesWithoutAnotherLookOrModelCallAndToolErrorsNeverRetry() async {
        let screen = """
            app: Example   screen: 390x844 pt
             1 Button "Focus" [50,360,88,44]
             2 Other "Editor" [50,704,302,40]
            """
        let tap: JSON = ["tap": 1]
        let type: JSON = ["type": "Sample", "ref": 2]
        let cases: [(String, String, [JSON], FastVoiceRunOutcome)] = [
            ("post", "type \"Sample\" ref 2\ntap 1", [type, tap], .failed(AppLocalization.text("Poki couldn’t tap the control."))),
            ("scroll", "scroll_to \"Focus\"\ntap 1", [["scroll_to": "Focus"], tap], .completed),
            ("open", "launch com.example", [["launch": ["bundle": "com.example"]]], .completed),
            ("openTap", "launch com.example\ntap 1", [["launch": ["bundle": "com.example"]], tap], .completed),
            ("wait", "tap 1\nwait 200", [tap, ["wait": 200]], .completed),
            ("return", "key return", [["key": "return"]], .completed),
            ("enter", "key enter", [["key": "enter"]], .completed),
            ("read", "key return", [["key": "return"]], .dispatched),
            ("tap", "tap 1", [tap], .failed(AppLocalization.text("Poki couldn’t tap the control."))),
            ("type", "tap 1\ntype \"Sample\" ref 2", [tap, type], .failed(AppLocalization.text("Poki couldn’t enter text."))),
            ("key", "key return", [["key": "return"]], .failed(AppLocalization.text("Poki couldn’t press the key."))),
        ]
        for (scenario, lines, expected, outcome) in cases {
            var calls = 0
            var reads = 0
            var inputs: [JSON] = []
            let actions = FastVoiceActions(tool: { name, args in
                if name == "look" {
                    reads += 1
                    return PokiCore.ToolAnswer(text: screen, jpeg: nil, isError: false, readApp: "com.example")
                }
                guard let input = try? JSON.parse(args)["actions"]?.array?.first else {
                    XCTFail(args)
                    return PokiCore.ToolAnswer(text: "Invalid action", jpeg: nil, isError: true)
                }
                inputs.append(input)
                let failed = scenario == "post" ? input == tap : scenario != "wait" && input[scenario] != nil
                let lost = scenario == "read"
                let response = failed ? "error: not_sent: target_changed"
                    : lost ? "read: failed (tree)\ndid: key return (sent)"
                    : scenario == "wait" && input == tap ? "stream_step: same_screen_dispatched" : screen
                return PokiCore.ToolAnswer(text: response, jpeg: nil, isError: failed || lost,
                                           readApp: lost ? nil : "com.example", actionFinishedAt: Date(),
                                           actionFinishedUptime: failed || input["wait"] != nil ? nil : 1)
            }, resolveModel: {
                FastVoiceModelSelection(provider: .openai, model: Self.makeStubModel(id: "test", reasoning: false, input: [.text]),
                                        thinkingLevel: .off, apiReasoning: nil)
            }, streamTurn: { _, _, _, _ in
                calls += 1
                guard calls == 1 else { throw CancellationError() }
                return AsyncStream { stream in
                    stream.yield(.textDelta(lines + "\ndone\ntap 1\n"))
                    stream.yield(.done(.normal))
                    stream.finish()
                }
            })
            let result = await actions.run("操作一下") { _ in }
            XCTAssertEqual(calls, 1, scenario)
            XCTAssertEqual(reads, 1, scenario)
            XCTAssertEqual(inputs, expected, scenario)
            XCTAssertEqual(result, outcome, scenario)
        }
    }

    @MainActor
    func testFastVoiceDispatchesSensitiveControlsAndRedactsBothDiagnosticFiles() async throws {
        let stubSelection = FastVoiceModelSelection(
            provider: .openai,
            model: Self.makeStubModel(id: "test", reasoning: false, input: [.text]),
            thinkingLevel: .off,
            apiReasoning: nil
        )
        let isolated = try IsolatedTestStorage(prefix: "fast-voice-pay-redaction")
        defer { try? isolated.tearDown() }
        let exactTransferUtterance = "给示例甲转八十八元"
        let exactTransferPartials = ["给示例甲", "给示例甲转", "给示例甲转八十八", exactTransferUtterance]
        let turnFileURL = FastVoicePrivateTurnDiagnosticLog.fileURL(in: isolated.storage)
        let stepFileURL = FastVoicePrivateTurnDiagnosticLog.stepFileURL(in: isolated.storage)

        var payInputs: [JSON] = []
        var payRounds = 0
        var sawEarlyLeak = false
        let payActions = FastVoiceActions(
            tool: { name, args in
                for url in [turnFileURL, stepFileURL] {
                    if let existing = try? String(contentsOf: url, encoding: .utf8),
                       existing.contains("示例甲") || existing.contains("八十八") || existing.contains("88") {
                        sawEarlyLeak = true
                    }
                }
                if name == "look" {
                    return PokiCore.ToolAnswer(
                        text: "app: Shop (com.example.shop)\nelements (1):\n 1 Button \"示例甲\" [16,300,358,48]",
                        jpeg: nil,
                        isError: false,
                        readApp: "com.example.shop"
                    )
                }
                if let action = try? JSON.parse(args)["actions"]?.array?.first { payInputs.append(action) }
                if payInputs.count == 2 {
                    return PokiCore.ToolAnswer(
                        text: "app: Shop (com.example.shop)\nstream_step: same_screen_dispatched",
                        jpeg: nil, isError: false, readApp: "com.example.shop"
                    )
                }
                return PokiCore.ToolAnswer(
                    text: "app: Shop (com.example.shop)\nelements (1):\n 2 Button \"向示例甲付款 八十八元\" [16,700,358,48]",
                    jpeg: nil,
                    isError: false,
                    readApp: "com.example.shop"
                )
            },
            resolveModel: { stubSelection },
            streamTurn: { _, _, _, _ in
                payRounds += 1
                let lines = payRounds == 1 ? "tap 1\n" : "tap 2\ndone\n"
                return AsyncStream { continuation in
                    continuation.yield(.textDelta(lines))
                    continuation.yield(.done(.normal))
                    continuation.finish()
                }
            }
        )
        payActions.onTurnGoalResolved = { modelGoalSent, modelRemainingGoal, fastPathKind, forceRedact in
            FastVoicePrivateTurnDiagnosticLog.record(
                storage: isolated.storage,
                session: 1,
                turn: 1,
                provider: "soniox",
                sttFinalRaw: exactTransferUtterance,
                sttPartials: exactTransferPartials,
                modelGoalSent: modelGoalSent,
                modelRemainingGoal: modelRemainingGoal,
                fastPathKind: fastPathKind,
                forceRedact: forceRedact
            )
        }
        payActions.onActionTargetResolved = { target in
            FastVoicePrivateTurnDiagnosticLog.recordActionTarget(
                storage: isolated.storage,
                session: 1,
                turn: 1,
                round: target.round,
                app: target.app,
                actionKind: target.actionKind,
                ref: target.ref,
                point: target.point,
                controlType: target.controlType,
                rawLabel: target.rawLabel,
                labelSource: target.labelSource,
                isPasscodeOrSecureScreen: target.isPasscodeOrSecureScreen,
                isHighRiskScreen: target.isHighRiskScreen,
                isStaleDecisionScreen: target.isStaleDecisionScreen,
                reason: target.reason,
                forceRedact: target.forceRedact
            )
        }
        let payOutcome = await payActions.run(exactTransferUtterance) { _ in }
        XCTAssertFalse(sawEarlyLeak)
        XCTAssertEqual(payInputs, [["tap": 1], ["tap": 2]])
        XCTAssertEqual(payRounds, 2)
        XCTAssertEqual(payOutcome, .dispatched)

        let stepLog = try String(contentsOf: stepFileURL, encoding: .utf8)
        XCTAssertFalse(stepLog.contains("示例甲"), "Payment step log must not contain payee during execution: \(stepLog)")
        XCTAssertFalse(stepLog.contains("八十八"), "Payment step log must not contain Chinese numeral amount: \(stepLog)")
        XCTAssertFalse(stepLog.contains("88"), "Payment step log must not contain amount: \(stepLog)")
        XCTAssertTrue(stepLog.contains(#""labelSource":"redacted""#), stepLog)

        let turnLog = try String(contentsOf: turnFileURL, encoding: .utf8)
        XCTAssertFalse(turnLog.contains("示例甲"), "Payment turn log must not contain payee: \(turnLog)")
        XCTAssertFalse(turnLog.contains("八十八"), "Payment turn log must not contain Chinese numeral amount: \(turnLog)")
        XCTAssertFalse(turnLog.contains("88"), "Payment turn log must not contain amount: \(turnLog)")
        XCTAssertTrue(turnLog.contains(#""sttFinalRaw":"[redacted]""#), turnLog)
        XCTAssertTrue(turnLog.contains(#""sttPartials":[]"#), turnLog)
        XCTAssertFalse(turnLog.contains(#""modelGoalSent":"#), "Redacted turn log must omit modelGoalSent: \(turnLog)")
        XCTAssertFalse(turnLog.contains(#""modelRemainingGoal":"#), "Redacted turn log must omit modelRemainingGoal: \(turnLog)")
    }

    @MainActor
    func testCalculatorContinuationRound2PreservesContextLabeledHistoryAndExactDigitRefResolution() async {
        let stubSelection = FastVoiceModelSelection(
            provider: .openai,
            model: Self.makeStubModel(id: "gpt-6.1-terra", reasoning: false),
            thinkingLevel: .off,
            apiReasoning: nil
        )
        let duoCalcScreen = """
        app: Calculator (com.apple.calculator)   read: 2026-12-17T04:21:30Z (12 ms)   screen: 466x700 pt
        elements (7):
         2 StaticText "25" [240,220,180,60]
         17 Key "1" [13,477,86,80]
         18 Key "2" [102,477,86,80]
         19 Key "3" [191,477,86,80]
         25 Key "等于" [279,565,86,80]
         26 Key "加" [368,565,86,80]
         39 Key "全部清除" [279,388,86,80]
        """
        let calcScreen38 = """
        app: Calculator (com.apple.calculator)   read: 2026-12-17T04:21:35Z (12 ms)   screen: 466x700 pt
        elements (7):
         2 StaticText "25+13" [240,180,180,30]
         3 StaticText "38" [240,220,180,60]
         17 Key "1" [13,477,86,80]
         18 Key "2" [102,477,86,80]
         19 Key "3" [191,477,86,80]
         25 Key "等于" [279,565,86,80]
         26 Key "加" [368,565,86,80]
        """

        // Exact quoted label lookup on 5-column Duo keypad must deterministically resolve "1" -> 17 (never 18).
        XCTAssertEqual(FastVoiceActions.findExactElementRef(matching: "1", in: duoCalcScreen), 17)
        XCTAssertEqual(FastVoiceActions.findExactElementRef(matching: "2", in: duoCalcScreen), 18)
        XCTAssertEqual(FastVoiceActions.findExactElementRef(matching: "3", in: duoCalcScreen), 19)

        var prompts: [String] = []
        var lookCount = 0
        var tappedRefs: [Int] = []
        let actions = FastVoiceActions(
            tool: { name, args in
                if name == "look" {
                    lookCount += 1
                    let text = lookCount <= 2 ? duoCalcScreen : calcScreen38
                    return PokiCore.ToolAnswer(text: text, jpeg: nil, isError: false, readApp: "com.apple.calculator")
                }
                if let parsed = try? JSON.parse(args),
                   let tapRef = parsed["actions"]?.array?.first?["tap"]?.int {
                    tappedRefs.append(tapRef)
                }
                return PokiCore.ToolAnswer(
                    text: "app: Calculator (com.apple.calculator)\ndid: tap\nstream_step: same_screen_dispatched",
                    jpeg: nil,
                    isError: false,
                    readApp: "com.apple.calculator",
                    actionFinishedAt: Date(),
                    actionFinishedUptime: 20.1
                )
            },
            resolveModel: { stubSelection },
            streamTurn: { _, instructions, messages, _ in
                XCTAssertTrue(instructions.contains(#"tap @"1""#))
                var promptText = ""
                for msg in messages {
                    if case .user(let u) = msg, case .text(let t) = u.content { promptText += t }
                }
                prompts.append(promptText)
                let callIndex = prompts.count
                return AsyncStream { continuation in
                    if callIndex == 1 {
                        // Prior turn completes in Calculator to set `lastCompletedTurnApp`.
                        continuation.yield(.textDelta("done\n"))
                    } else if callIndex == 2 {
                        // Turn 2 Round 1: tap @"加" / @"1" / @"3" / @"等于" without trailing done.
                        continuation.yield(.textDelta("tap @\"加\"\n"))
                        continuation.yield(.textDelta("tap @\"1\"\n"))
                        continuation.yield(.textDelta("tap @\"3\"\n"))
                        continuation.yield(.textDelta("tap @\"等于\"\n"))
                    } else {
                        // Turn 2 Round 2: sees labeled history + continuation context + 38 -> done.
                        continuation.yield(.textDelta("done\n"))
                    }
                    continuation.yield(.done(.normal))
                    continuation.finish()
                }
            }
        )

        let turn1 = await actions.run("算5乘5等于") { _ in }
        XCTAssertEqual(turn1, .completed)
        let turn2 = await actions.run("在加13等于。") { _ in }
        XCTAssertEqual(turn2, .completed)
        XCTAssertEqual(tappedRefs, [26, 17, 19, 25], "Quoted label taps must hit ref 17 ('1') rather than 18 ('2')")
        XCTAssertEqual(prompts.count, 3)
        if prompts.count == 3 {
            let round2Prompt = prompts[2]
            XCTAssertTrue(round2Prompt.contains("Continuation context:"), "Round 2 must retain continuation context: \(round2Prompt)")
            XCTAssertTrue(round2Prompt.contains("started from displayed value 25"), round2Prompt)
            XCTAssertTrue(round2Prompt.contains("(\"加\")") && round2Prompt.contains("(\"1\")") && round2Prompt.contains("(\"3\")") && round2Prompt.contains("(\"等于\")"), round2Prompt)
        }
    }

    @MainActor
    func testFastVoiceTerraNormalizationStableSessionAndCompactScreenText() async throws {
        // 1. Stable session ID reused across turns within a FastVoiceActions instance.
        let implicit = FastVoiceActions(tool: { _, _ in PokiCore.ToolAnswer(text: "ok", jpeg: nil, isError: false) })
        XCTAssertTrue(implicit.voiceSessionID.hasPrefix("fast-voice-"))
        let explicit = FastVoiceActions(sessionID: "fv-sticky-42", tool: { _, _ in PokiCore.ToolAnswer(text: "ok", jpeg: nil, isError: false) })
        XCTAssertEqual(explicit.voiceSessionID, "fv-sticky-42")

        // 2. Fast Voice stream options normalize OpenAI Codex off-mode payloads and pass x-session-id for OpenRouter.
        let codexTerra = Model(
            id: "gpt-6.1-terra", name: "GPT-6.1 Terra", api: .openAICodexResponses,
            provider: "openai-codex", baseUrl: "https://chatgpt.com/backend-api",
            reasoning: true, input: [.text, .image],
            cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
            contextWindow: 200_000, maxTokens: 16_000
        )
        let codexOpts = FastVoiceActions.fastStreamOptions(
            SimpleStreamOptions(),
            provider: .chatgpt,
            model: codexTerra,
            thinkingLevel: .off,
            sessionID: "fv-sticky-42"
        )
        let codexTransform = try XCTUnwrap(codexOpts.onPayload)
        let codexRawResult = try await codexTransform(PayloadSnapshot(
            json: #"{"reasoning":{"effort":"medium","summary":"auto"},"include":["reasoning.encrypted_content"],"input":[{"role":"user","content":"tap 1"},{"type":"configuration_update","configuration":{"reasoning":{"effort":"none"}}}]}"#
        ))
        let codexUpdated = try XCTUnwrap(codexRawResult)
        let codexObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(codexUpdated.json.utf8)) as? [String: Any])
        XCTAssertEqual((codexObj["reasoning"] as? [String: Any])?["effort"] as? String, "none")
        XCTAssertNil((codexObj["reasoning"] as? [String: Any])?["summary"])
        XCTAssertNil(codexObj["include"])
        XCTAssertEqual((codexObj["input"] as? [[String: Any]])?.count, 1)

        let openRouterTerra = Self.makeStubModel(id: "openai/gpt-6.1-terra", reasoning: true)
        let orOpts = FastVoiceActions.fastStreamOptions(
            SimpleStreamOptions(),
            provider: .openrouter,
            model: openRouterTerra,
            thinkingLevel: .off,
            sessionID: "fv-sticky-42"
        )
        XCTAssertEqual(orOpts.headers?["x-session-id"], "fv-sticky-42")

        // 3. formattedScreenText strips volatile inline read timestamps and repeated screenshot
        // boilerplate from Computer.swift's real output format while preserving app, screen size,
        // notes, unknown-size warnings, Duo Split View, did/error, unconfirmed touch, and elements.
        let rawScreenT1 = """
        app: Contacts (com.apple.MobileAddressBook)   read: 2026-12-17T08:30:12Z (145 ms)   screen: 402x874 pt   note: screenshot cached
        Duo Split View: Poki is on the left. The picture, elements and input are for the right pane.
        screenshot: 402 px wide, 1 px = 1 screen point (logical points x 0..402, y 0..874; the same points as the frames and taps, never 0..1000 normalized)
        did: tap 1
        error: transient warning
        touch effect: unconfirmed (sent reports the input request, not the app’s response). Verify the expected screen or element before repeating the touch or continuing.
         1 Button "Add" [336,804,48,48]
         2 StaticText "Financial Services Inc." [20,240,210,18]
        """
        let rawScreenT2 = """
        app: Contacts (com.apple.MobileAddressBook)   read: 2026-12-17T08:30:17Z (98 ms)   screen: 402x874 pt   note: screenshot cached
        Duo Split View: Poki is on the left. The picture, elements and input are for the right pane.
        screenshot: 402 px wide, 1 px = 1 screen point (logical points x 0..402, y 0..874; the same points as the frames and taps, never 0..1000 normalized)
        did: tap 1
        error: transient warning
        touch effect: unconfirmed (sent reports the input request, not the app’s response). Verify the expected screen or element before repeating the touch or continuing.
         1 Button "Add" [336,804,48,48]
         2 StaticText "Financial Services Inc." [20,240,210,18]
        """
        let compactT1 = FastVoiceActions.formattedScreenText(for: rawScreenT1)
        let compactT2 = FastVoiceActions.formattedScreenText(for: rawScreenT2)
        XCTAssertEqual(compactT1, compactT2, "Identical screens read at different timestamps must normalize identically for prompt cache reuse")
        XCTAssertFalse(compactT1.contains("read: 2026-"))
        XCTAssertFalse(compactT1.contains("(145 ms)"))
        XCTAssertFalse(compactT1.contains("1 px = 1 screen point"))
        XCTAssertTrue(compactT1.contains("app: Contacts (com.apple.MobileAddressBook)   screen: 402x874 pt   note: screenshot cached"))
        XCTAssertTrue(compactT1.contains("Duo Split View: Poki is on the left."))
        XCTAssertTrue(compactT1.contains("did: tap 1"))
        XCTAssertTrue(compactT1.contains("error: transient warning"))
        XCTAssertTrue(compactT1.contains("touch effect: unconfirmed"))
        XCTAssertTrue(compactT1.contains(#" 1 Button "Add" [336,804,48,48]"#))
        XCTAssertTrue(compactT1.contains(#" 2 StaticText "Financial Services Inc." [20,240,210,18]"#))

        let unknownSizeScreen = """
        app: Contacts (com.apple.MobileAddressBook)   read: 2026-12-17T08:30:22Z (210 ms)
        screenshot: 402 px wide; screen size unknown
        read: failed (no runner)
         1 Button "Add" [336,804,48,48]
        """
        let compactUnknown = FastVoiceActions.formattedScreenText(for: unknownSizeScreen)
        XCTAssertFalse(compactUnknown.contains("read: 2026-"))
        XCTAssertTrue(compactUnknown.contains("app: Contacts (com.apple.MobileAddressBook)"))
        XCTAssertTrue(compactUnknown.contains("screenshot: 402 px wide; screen size unknown"))
        XCTAssertTrue(compactUnknown.contains("read: failed (no runner)"))
    }
}
