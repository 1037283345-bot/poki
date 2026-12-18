import PiSwiftAI
import PokiCore
import XCTest
@testable import Poki

@MainActor
final class FastVoiceTurnTests: XCTestCase {
    private let model = FastVoiceModelSelection(
        provider: .openai,
        model: PiSwiftAI.Model(
            id: "offline", name: "offline", api: .openAICompletions, provider: "test",
            baseUrl: "https://example.invalid", reasoning: false, input: [.text],
            cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
            contextWindow: 4096, maxTokens: 160
        ),
        thinkingLevel: .off, apiReasoning: nil
    )

    func testInterruptCancelsPendingInputAndDropsLateEventsWithoutEndingSession() async {
        let screen = PokiCore.ToolAnswer(text: " 10 Button \"First\" (10, 10)\n 11 Button \"Next\" (20, 20)", jpeg: nil, isError: false)
        let (stream, reply) = AsyncStream<FastVoiceStreamEvent>.makeStream()
        let started = expectation(description: "First input suspended")
        var gate: CheckedContinuation<Void, Never>?
        var operation: PhoneOperationCancellation?
        var token: CancellationToken?
        var inputs = 0
        var cancellations = 0
        var callbacks: [String] = []
        let actions = FastVoiceActions(
            tool: { name, _ in
                if name == "do" {
                    inputs += 1
                    if inputs == 1 {
                        operation = PhoneOperationCancellation.current
                        await withCheckedContinuation {
                            gate = $0
                            started.fulfill()
                        }
                    }
                }
                return screen
            },
            resolveModel: { self.model },
            streamTurn: { _, _, _, cancel in
                token = cancel
                return stream
            },
            onCancelOperation: { cancellations += 1 }
        )
        let old = Task {
            await actions.run("Tap both buttons") { _ in callbacks.append("event") }
        }
        reply.yield(.textDelta("tap 10\ntap 11\n"))
        await fulfillment(of: [started], timeout: 3)
        XCTAssertEqual(operation?.isCancelled, false)
        XCTAssertEqual(token?.isCancelled, false)
        actions.interruptCurrentTurn()
        XCTAssertEqual(operation?.isCancelled, true)
        XCTAssertEqual(token?.isCancelled, true)
        XCTAssertEqual(cancellations, 0)

        let next = await actions.run("Go home") { _ in }
        XCTAssertEqual(next, .completed)
        callbacks.removeAll()
        actions.onActionTargetResolved = { _ in callbacks.append("target") }
        actions.decisionLog = { _ in callbacks.append("decision") }
        reply.yield(.textDelta("tap 11\n"))
        reply.finish()
        gate?.resume()
        let prior = await old.value
        XCTAssertEqual(prior, .cancelled)
        XCTAssertEqual(inputs, 2)
        XCTAssertEqual(callbacks, [])

        actions.cancel()
        XCTAssertEqual(cancellations, 1)
        let afterCancel = await actions.run("Go home") { _ in }
        XCTAssertEqual(afterCancel, .cancelled)
    }

    func testInterruptDiscardsCachedAndPendingPrewarms() async {
        var reads = 0
        var pending: PhoneOperationCancellation?
        var gate: CheckedContinuation<Void, Never>?
        let started = expectation(description: "Second prewarm started")
        let actions = FastVoiceActions(
            tool: { name, _ in
                XCTAssertEqual(name, "look")
                reads += 1
                if reads == 2 {
                    pending = PhoneOperationCancellation.current
                    await withCheckedContinuation {
                        gate = $0
                        started.fulfill()
                    }
                }
                return PokiCore.ToolAnswer(text: " 1 Button \"OK\" (10, 10)", jpeg: nil, isError: false)
            },
            resolveModel: { self.model },
            streamTurn: { _, _, _, _ in
                AsyncStream { reply in
                    reply.yield(.textDelta("done\n"))
                    reply.finish()
                }
            }
        )
        await actions.prewarm("First screen")
        actions.interruptCurrentTurn()
        let prewarm = Task { await actions.prewarm("Second screen") }
        await fulfillment(of: [started], timeout: 3)
        actions.interruptCurrentTurn()
        XCTAssertEqual(pending?.isCancelled, true)
        await actions.prewarm("New screen")
        gate?.resume()
        await prewarm.value
        let outcome = await actions.run("Check the screen") { _ in }
        XCTAssertEqual(outcome, .completed)
        XCTAssertEqual(reads, 3)
    }

    func testProgressingFeedRunsUntilManualStopWithoutLateInputsOrCallbacks() async {
        let goal = "Keep scrolling down until I stop"
        let started = expectation(description: "Still scrolling after fifty rounds")
        var rounds = 0
        var inputs = 0
        var gate: CheckedContinuation<Void, Never>?
        var operation: PhoneOperationCancellation?
        var callbacks = 0
        let actions = FastVoiceActions(
            tool: { name, _ in
                if name == "do" {
                    inputs += 1
                    if inputs == 55 {
                        operation = PhoneOperationCancellation.current
                        await withCheckedContinuation {
                            gate = $0
                            started.fulfill()
                        }
                    }
                }
                return PokiCore.ToolAnswer(
                    text: "screen_changed: true\n 1 Cell \"Item \(inputs)\" [0,80,400,200]",
                    jpeg: nil, isError: false, screen: "item-\(inputs)", readApp: "com.example.feed"
                )
            },
            resolveModel: { self.model },
            streamTurn: { _, _, messages, _ in
                rounds += 1
                XCTAssertEqual(messages.count, 1)
                guard case .user(let user) = messages.first, case .text(let prompt) = user.content else {
                    XCTFail("Expected a text request")
                    throw CancellationError()
                }
                XCTAssertTrue(prompt.contains(goal))
                XCTAssertTrue(prompt.contains("Item \(inputs)"))
                XCTAssertLessThanOrEqual(prompt.components(separatedBy: " -> ").count, 12)
                return AsyncStream { reply in
                    reply.yield(.textDelta("scroll down\n"))
                    reply.yield(.done(.normal))
                    reply.finish()
                }
            }
        )
        actions.onModelInputBuilt = { _ in callbacks += 1 }
        actions.onActionTargetResolved = { _ in callbacks += 1 }
        actions.onTurnGoalResolved = { _, _, _, _ in callbacks += 1 }
        actions.decisionLog = { _ in callbacks += 1 }
        let task = Task { await actions.run(goal) { _ in callbacks += 1 } }
        await fulfillment(of: [started], timeout: 5)
        let beforeStop = callbacks
        actions.cancel()
        XCTAssertEqual(operation?.isCancelled, true)
        gate?.resume()
        let outcome = await task.value
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(rounds, 55)
        XCTAssertEqual(inputs, 55)
        XCTAssertEqual(callbacks, beforeStop)
    }

    func testRepeatedTruncationWithoutAnActionStopsOnTheSameScreen() async {
        var replies = ["tap 1", "tap 1", "tap 1"].makeIterator()
        let actions = FastVoiceActions(
            tool: { name, _ in
                XCTAssertEqual(name, "look")
                return PokiCore.ToolAnswer(text: " 1 Button \"Next\" (10, 20)", jpeg: nil, isError: false)
            },
            resolveModel: { self.model },
            streamTurn: { _, _, _, _ in
                let fragment = replies.next()
                return AsyncStream { reply in
                    reply.yield(.textDelta(fragment ?? "done\n"))
                    reply.yield(.done(fragment == nil ? .normal : .truncated))
                    reply.finish()
                }
            }
        )
        let outcome = await actions.run("Select the next item") { _ in }
        guard case .failed = outcome else { return XCTFail("No complete input was available: \(outcome)") }
    }

    func testLateRefusalRedactsRecentDiagnosticsAndEndsTheRequest() async {
        let capacity = FastVoicePrivateTurnDiagnosticLog.maxStoredStepEntries
        var rounds = 0
        var targets: [FastVoiceActions.ActionTargetDiagnostic] = []
        let actions = FastVoiceActions(
            tool: { name, _ in
                if name == "do", rounds == capacity + 1 {
                    return PokiCore.ToolAnswer(text: "not_sent: target_changed", jpeg: nil, isError: true)
                }
                return PokiCore.ToolAnswer(
                    text: "screen_changed: true\n 1 Button \"Item \(rounds)\" (10, 20)",
                    jpeg: nil, isError: false, screen: "item-\(rounds)"
                )
            },
            resolveModel: { self.model },
            streamTurn: { _, _, _, _ in
                rounds += 1
                let line = rounds <= capacity + 1 ? "tap 1\n" : "done\n"
                return AsyncStream { reply in
                    reply.yield(.textDelta(line))
                    reply.yield(.done(.normal))
                    reply.finish()
                }
            }
        )
        actions.onActionTargetResolved = { targets.append($0) }
        let outcome = await actions.run("Find the last item") { _ in }
        guard case .failed = outcome else { return XCTFail("Unsent tap: \(outcome)") }
        XCTAssertEqual(rounds, capacity + 1)
        XCTAssertEqual(targets.count, capacity)
        XCTAssertEqual(targets.first?.round, 2)
        XCTAssertEqual(targets.last?.round, capacity + 1)
        XCTAssertTrue(targets.allSatisfy { $0.forceRedact && $0.rawLabel == nil })
    }

    private func scrollFeed(
        _ goal: String, change: String, replies: [String], switchApp: Bool = false
    ) async -> (outcome: FastVoiceRunOutcome, inputs: Int, prompts: [String]) {
        var inputs = 0
        var prompts: [String] = []
        var script = replies.makeIterator()
        let actions = FastVoiceActions(
            tool: { name, _ in
                if name == "do" { inputs += 1 }
                return PokiCore.ToolAnswer(
                    text: "\(change)\n 1 Cell \"Post 1\" (20, 40)", jpeg: nil, isError: false,
                    screen: "same elements", readApp: switchApp && inputs > 0 ? "com.example.other" : "com.example.feed"
                )
            },
            resolveModel: { self.model },
            streamTurn: { _, _, messages, _ in
                if case .user(let user) = messages.first, case .text(let prompt) = user.content {
                    prompts.append(prompt)
                }
                let line = script.next()
                return AsyncStream { reply in
                    if let line { reply.yield(.textDelta(line + "\n")) }
                    reply.yield(.done(line == nil ? .aborted : .normal))
                    reply.finish()
                }
            }
        )
        let outcome = await actions.run(goal) { _ in }
        return (outcome, inputs, prompts)
    }

    func testContinuousScrollStopsOnModelDoneWithoutReplayingTheLastAction() async {
        let change = "screen_changed: true (the elements changed)"
        for goal in ["Keep scrolling down until I stop", "持续刷到我说停", "一直下刷", "Keep scrolling down for me until I say stop"] {
            let result = await scrollFeed(
                goal, change: change,
                replies: Array(repeating: "scroll down", count: 16) + ["done", "done", "scroll down"]
            )
            XCTAssertEqual(result.inputs, 16, goal)
            XCTAssertEqual(result.outcome, .completed, goal)
        }
        let changed = await scrollFeed(
            "Keep scrolling down until I stop", change: change,
            replies: ["scroll down", "done", "done"], switchApp: true
        )
        XCTAssertEqual(changed.inputs, 1)
        XCTAssertEqual(changed.outcome, .completed)
    }

    func testCountedScrollDoesNotOverrideModelDone() async {
        for goal in ["Scroll down 20 times", "往下刷二十次", "连续刷２０次。", "往下刷二十下"] {
            let result = await scrollFeed(
                goal, change: "screen_changed: true (the elements changed)",
                replies: Array(repeating: "scroll down", count: 12) + ["done", "done"]
            )
            XCTAssertEqual(result.inputs, 12, goal)
            XCTAssertEqual(result.outcome, .completed, goal)
        }
    }

    func testHorizontalSwipesDoNotCountTowardDownwardScrolling() async {
        let result = await scrollFeed(
            "往下刷两次", change: "screen_changed: true (the elements changed)",
            replies: ["scroll down", "swipe left", "done", "done"]
        )
        XCTAssertEqual(result.inputs, 2)
        XCTAssertTrue(result.prompts.last?.contains("1 scrolls") == true)
        XCTAssertEqual(result.outcome, .completed)
    }

    func testTimedScrollingNeverReplaysAfterDone() async {
        for goal in ["连续刷两分钟", "持續刷三分鐘。", "一直刷半小时", "一直刷十秒钟", "连续刷一会儿"] {
            let result = await scrollFeed(
                goal, change: "screen_changed: true (the elements changed)",
                replies: ["scroll down", "done"]
            )
            XCTAssertEqual(result.inputs, 1, goal)
            XCTAssertEqual(result.outcome, .completed, goal)
        }
    }

    func testUnchangedFeedKeepsDispatchingUntilTheModelStops() async {
        let result = await scrollFeed(
            "Keep scrolling down until I stop", change: "screen_changed: false (the elements and the picture are the same as in the read before)\n 2 StaticText \"screen_changed: true\"",
            replies: (0..<60).map { $0.isMultiple(of: 2) ? "scroll down" : "scroll down long" } + ["done"]
        )
        XCTAssertEqual(result.inputs, 60)
        XCTAssertEqual(result.outcome, .completed)
    }

    func testPictureOnlyProgressCountsBeyondTheRecentHistoryAndFiniteGoalsCanFinish() async {
        for goal in ["Scroll down 20 times", "往下刷二十次", "连续刷到第 20 条", "一直刷到找到目标就停止", "Keep scrolling until you find the post"] {
            let result = await scrollFeed(
                goal, change: "screen_changed: true (only the picture changed, in 94 % of it, within [0, 0, 390, 844]; the elements are the same)",
                replies: Array(repeating: "scroll down", count: 20) + ["done"]
            )
            XCTAssertEqual(result.outcome, .completed, goal)
            XCTAssertEqual(result.inputs, 20, goal)
            XCTAssertTrue(result.prompts.last?.contains("20 scrolls") == true, goal)
        }
    }

    func testFeedRequestsNeverOverrideDone() async {
        let changed = "screen_changed: true (the elements changed)"
        for goal in ["刷小红书", "一直刷到看到猫就停止", "一直刷小红书，看到猫就停", "一直往下刷，出现广告就停"] {
            let result = await scrollFeed(goal, change: changed, replies: ["scroll down", "done"])
            XCTAssertEqual(result.inputs, 1, goal)
            XCTAssertEqual(result.outcome, .completed, goal)
        }
        let ongoing = await scrollFeed("一直刷小红书", change: changed, replies: ["scroll down", "done"])
        XCTAssertEqual(ongoing.inputs, 1)
        XCTAssertEqual(ongoing.outcome, .completed)
    }

    func testQuotedScrollRequestsDoNotOverrideTextTaskCompletion() async {
        for goal in ["输入一直刷小红书", "输入『一直刷小红书』", "发送“一直刷小红书”", "把「一直刷小红书」发给她", "Type \"Keep scrolling down until I stop\""] {
            let result = await scrollFeed(goal, change: "screen_changed: true (the elements changed)", replies: ["done"])
            XCTAssertEqual(result.inputs, 0, goal)
            XCTAssertEqual(result.outcome, .completed, goal)
        }
    }
}
