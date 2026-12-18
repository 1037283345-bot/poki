import AVFoundation
import Foundation
import PiSwiftAI
import PokiCore
import XCTest
@testable import Poki

@MainActor
private final class E2EAudioSessionAdapter: FastVoiceAudioSessionAdapter {
    var allowsRecording = true
    var onRecordingAccess: (@MainActor () -> Void)?
    func requestRecordingAccess() async -> Bool {
        onRecordingAccess?()
        return allowsRecording
    }
    var active = false
    var configureCount = 0
    var activationDenials = 0
    var backgroundActivations = 0
    var deactivateCount = 0
    var sessionState = VoiceAudioSessionPolicy.SessionAudioState.idle

    func configureForBackgroundCapture() throws {
        backgroundActivations += 1
        try configureForCapture()
    }

    func configureForCapture() throws {
        configureCount += 1
        if activationDenials > 0 {
            activationDenials -= 1
            throw NSError(domain: NSOSStatusErrorDomain, code: AVAudioSession.ErrorCode.cannotInterruptOthers.rawValue)
        }
        active = true
    }

    func deactivateNotifyingOthers() {
        active = false
        deactivateCount += 1
    }

    func currentSessionState() -> VoiceAudioSessionPolicy.SessionAudioState {
        sessionState
    }
}

@MainActor
private final class E2EAudioEngineAdapter: FastVoiceAudioEngineAdapter {
    var running = false
    var hasSustainedSilence = false
    var startError: Error?
    var onStart: (@MainActor () -> Void)?
    private(set) var emitPCM: (@MainActor (Data) -> Void)?

    func start(sampleRate: Double, onFailure: @escaping @MainActor (Error) -> Void, onPCM: @escaping @MainActor (Data) -> Void) throws {
        if let startError {
            throw startError
        }
        running = true
        emitPCM = onPCM
        onStart?()
    }

    func stop() {
        running = false
    }
}

@MainActor
private final class E2ESystemRecognizer: FastVoiceSystemRecognizerTransport {
    private var onResult: (@MainActor (String, Bool) -> Void)?
    private var onError: (@MainActor (Error) -> Void)?
    private var startGate: CheckedContinuation<Void, Error>?
    var suspendStart = false
    var cancelled = false
    var startCount = 0
    var appendedChunks: [Data] = []

    var isStartSuspended: Bool { startGate != nil }

    func start(
        locale: Locale,
        onResult: @escaping @MainActor (String, Bool) -> Void,
        onError: @escaping @MainActor (Error) -> Void
    ) async throws {
        startCount += 1
        self.onResult = onResult
        self.onError = onError
        if suspendStart {
            try await withCheckedThrowingContinuation { continuation in
                startGate = continuation
            }
        }
    }

    func releaseStart() {
        startGate?.resume()
        startGate = nil
    }

    func failStart(_ error: Error) {
        startGate?.resume(throwing: error)
        startGate = nil
    }

    func appendPCM16(_ data: Data, sampleRate: Double) {
        appendedChunks.append(data)
    }

    func endAudio() {}

    func cancel() {
        cancelled = true
    }

    func emit(_ text: String, isFinal: Bool) {
        onResult?(text, isFinal)
    }

    func emitError(_ error: Error) {
        onError?(error)
    }
}

final class FastVoiceEndToEndTests: XCTestCase {
    @MainActor
    func testFastVoiceSettingsDefaultDisabledKeychainIsolatedAndNeverStoredInUserDefaults() throws {
        let storage = try IsolatedTestStorage(prefix: "fast-voice-settings")
        defer { try? storage.tearDown() }

        XCTAssertFalse(FastVoiceSettings.isEnabled(in: storage.storage), "Fast Voice must default to off so legacy Voice stays unchanged")
        XCTAssertNil(FastVoiceSettings.apiKey(in: storage.storage))
        XCTAssertFalse(FastVoiceSettings.hasAPIKey(in: storage.storage))

        FastVoiceSettings.setEnabled(true, in: storage.storage)
        XCTAssertTrue(FastVoiceSettings.isEnabled(in: storage.storage))

        try FastVoiceSettings.saveAPIKey("  test-soniox-key  ", in: storage.storage)
        XCTAssertEqual(FastVoiceSettings.apiKey(in: storage.storage), "test-soniox-key")
        XCTAssertTrue(FastVoiceSettings.hasAPIKey(in: storage.storage))

        // API key must never leak into UserDefaults.
        let defaultsDump = storage.storage.defaults.dictionaryRepresentation()
        XCTAssertFalse(
            defaultsDump.values.contains { ($0 as? String)?.contains("test-soniox-key") == true },
            "Soniox API key must live strictly in Keychain, never UserDefaults"
        )

        FastVoiceSettings.removeAPIKey(in: storage.storage)
        XCTAssertNil(FastVoiceSettings.apiKey(in: storage.storage))
        XCTAssertFalse(FastVoiceSettings.hasAPIKey(in: storage.storage))
    }

    @MainActor
    func testFastVoiceEndToEndStaysListeningAcrossTurnDrivesDynamicIslandAndReleasesMicOnManualStop() async throws {
        let storage = try IsolatedTestStorage(prefix: "fast-voice-e2e")
        defer { try? storage.tearDown() }

        // Enable Fast Voice with a non-realtime DeepSeek key (no OpenAI Realtime key, no voice bridge).
        FastVoiceSettings.setEnabled(true, in: storage.storage)
        ModelKeys.choose(.deepseek, model: "deepseek-flash", in: storage.storage)
        try ModelKeys.save("test-deepseek-key", for: .deepseek, storage: storage.storage)

        let sessionAdapter = E2EAudioSessionAdapter()
        let engineAdapter = E2EAudioEngineAdapter()
        let recognizer = E2ESystemRecognizer()
        var micHoldTransitions: [Bool] = []
        var toolLog: [(name: String, args: String, micActiveAtCall: Bool, islandState: PokiState.Voice?)] = []
        var voiceRef: VoiceModel?

        let stubModel = PiSwiftAI.Model(
            id: "deepseek-flash",
            name: "DeepSeek V4.1 Flash",
            api: .openAICompletions,
            provider: "deepseek",
            baseUrl: "https://example.invalid/v1",
            reasoning: true,
            input: [.text, .image],
            cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
            contextWindow: 128_000,
            maxTokens: 4096
        )

        let uptime = LockedClock(100)
        var modelCalls = 0
        var note = "Note"
        func noteScreen() -> String {
            "app: Notes (com.apple.mobilenotes)\n 12 TextField \"\(note)\" [20,100,300,40] (input field)\n 16 Key \"Return\" [300,765,80,40]"
        }
        let voice = VoiceModel(
            clearTap: { _, _, _ in .clear },
            phoneTool: { name, args, _ in
                toolLog.append((name, args, sessionAdapter.active, voiceRef.flatMap { TalkActivity.state(of: $0) }))
                return (noteScreen(), false, nil)
            },
            phoneToolResult: { name, args, _ in
                toolLog.append((name, args, sessionAdapter.active, voiceRef.flatMap { TalkActivity.state(of: $0) }))
                if name == "do" {
                    // Input finishes in 120 ms, followed by an 800 ms delayed post-action screen refresh.
                    uptime.now += 0.12
                    let confirmedInputUptime = uptime.read()
                    uptime.now += 0.80
                    if let text = try? JSON.parse(args)["actions"]?.array?.first?["type"]?.text {
                        note = "Note = \(text)"
                    }
                    return VoicePhoneResult(
                        text: noteScreen(),
                        failed: false,
                        screen: nil,
                        readApp: "com.apple.mobilenotes",
                        actionFinishedAt: Date(),
                        actionFinishedUptime: confirmedInputUptime
                    )
                }
                return VoicePhoneResult(text: noteScreen(), failed: false, screen: nil)
            },
            holdMicrophone: { micHoldTransitions.append($0) },
            readyCue: {},
            monotonicUptime: { uptime.read() },
            storage: storage.storage,
            fastVoiceAudioFactory: {
                FastVoiceAudio(
                    sessionAdapter: sessionAdapter,
                    engineAdapter: engineAdapter,
                    zeroInputWatchEnabled: false
                )
            },
            fastVoiceTranscriberFactory: { apiKey, onPartial, onFinal, onError in
                FastVoiceTranscriber(
                    apiKey: apiKey,
                    systemRecognizerFactory: { recognizer },
                    onPartial: onPartial,
                    onFinal: onFinal,
                    onError: onError
                )
            },
            fastVoiceActionsFactory: { storage, tool, openLink in
                FastVoiceActions(
                    storage: storage,
                    tool: tool,
                    openLink: openLink,
                    resolveModel: {
                        FastVoiceModelSelection(
                            provider: .deepseek,
                            model: stubModel,
                            thinkingLevel: .off,
                            apiReasoning: nil
                        )
                    },
                    streamTurn: { _, _, _, _ in
                        modelCalls += 1
                        let launch = toolLog.allSatisfy { $0.name != "do" }
                        if launch { uptime.now += 0.25 }
                        return AsyncStream { continuation in
                            if launch {
                                continuation.yield(.textDelta("launch com.apple.mobilenotes\n"))
                                continuation.yield(.done(.normal))
                                continuation.finish()
                                return
                            }
                            continuation.yield(.textDelta("tap 12\n"))
                            continuation.yield(.textDelta("type \"hello\" ref 12\n"))
                            continuation.yield(.textDelta("key enter\n"))
                            continuation.yield(.textDelta("done\n"))
                            continuation.yield(.done(.normal))
                            continuation.finish()
                        }
                    }
                )
            }
        )
        voiceRef = voice

        XCTAssertTrue(voice.canTalkLive, "Fast Voice must work with any configured text/vision model without an OpenAI Realtime key")

        let startedSession = await voice.start(microphone: true)
        XCTAssertNotNil(startedSession)
        XCTAssertTrue(voice.isOn)
        XCTAssertEqual(TalkActivity.state(of: voice), .listening)
        XCTAssertTrue(sessionAdapter.active)
        XCTAssertEqual(micHoldTransitions, [true])

        // Partial triggers read-only prewarm while still Listening.
        recognizer.emit("在备忘录输入", isFinal: false)
        await waitForCondition { !toolLog.isEmpty }
        XCTAssertEqual(toolLog.map(\.name), ["look"])

        // Final utterance keeps microphone active for continuous standby, transitions Working -> Typing -> Listening, and plays no TTS.
        let capture = VoiceLogCapture("fast-timing")
        recognizer.emit("在备忘录输入hello并换行", isFinal: true)
        await waitForCondition {
            toolLog.filter { $0.name == "do" }.count == 4 && voice.fastVoiceStatus == .listening
        }

        XCTAssertTrue(voice.isOn, "Continuous Fast Voice must stay active after completing a turn")
        XCTAssertEqual(voice.phase, .listening)
        XCTAssertEqual(TalkActivity.state(of: voice), .listening)
        XCTAssertTrue(sessionAdapter.active, "Microphone must remain active for follow-up utterances until manual stop")
        XCTAssertTrue(engineAdapter.running)
        XCTAssertEqual(sessionAdapter.deactivateCount, 0)
        XCTAssertEqual(micHoldTransitions, [true])

        let doCalls = toolLog.filter { $0.name == "do" }
        guard doCalls.count == 4 else { return XCTFail("Expected four inputs, got \(doCalls.count)") }
        XCTAssertTrue(doCalls.allSatisfy { $0.micActiveAtCall }, "Continuous Fast Voice keeps the microphone active across action execution")
        XCTAssertEqual(doCalls[0].islandState, .working)
        XCTAssertEqual(doCalls[1].islandState, .working)
        XCTAssertEqual(doCalls[2].islandState, .typing)
        XCTAssertEqual(doCalls[3].islandState, .typing)
        XCTAssertEqual(modelCalls, 2, "One launch turn and one editing turn")
        XCTAssertEqual(note, "Note = hello")
        var workingState = PokiState(phase: .idle, headline: "", thumbnailVersion: 0)
        workingState.voice = .working
        XCTAssertEqual(workingState.face.content, StatusWord.working.text)

        var typingState = PokiState(phase: .idle, headline: "", thumbnailVersion: 0)
        typingState.voice = .typing
        XCTAssertEqual(typingState.face.content, StatusWord.typing.text)

        let measuredMS = try XCTUnwrap(voice.lastEndpointToFirstActionMS)
        XCTAssertEqual(measuredMS, 370, "First-action timing must equal stream (250 ms) + confirmed input (120 ms) and exclude the 800 ms post-action read")
        XCTAssertEqual(voice.lastTurnMS, measuredMS)
        let turn = try XCTUnwrap(startedSession)
        let timing = capture.lines().compactMap { line -> String? in
            guard let prefix = line.range(of: "[voice] fast voice timing ") else { return nil }
            return String(line[prefix.upperBound...])
        }
        // Each next input includes the preceding read, never its own. No arguments may reach the log.
        XCTAssertEqual(timing, [
            "turn=\(turn) step=0 kind=final endpoint_ms=0",
            "turn=\(turn) step=1 kind=launch endpoint_ms=370",
            "turn=\(turn) step=2 kind=tap endpoint_ms=1290",
            "turn=\(turn) step=3 kind=type endpoint_ms=2210",
            "turn=\(turn) step=4 kind=key endpoint_ms=3130",
        ])
        // Zero spoken summary lines in Fast Voice mode.
        XCTAssertTrue(voice.lines.isEmpty)

        // Manual stop immediately releases the microphone and ends the Fast Voice session.
        voice.stop()
        XCTAssertFalse(voice.isOn)
        XCTAssertEqual(voice.phase, .off)
        XCTAssertNil(TalkActivity.state(of: voice))
        XCTAssertFalse(sessionAdapter.active)
        XCTAssertFalse(engineAdapter.running)
        XCTAssertGreaterThanOrEqual(sessionAdapter.deactivateCount, 1)
        XCTAssertEqual(micHoldTransitions, [true, false])
    }

    @MainActor
    func testFastVoiceTimingSkipsUnconfirmedAndApprovalBlockedInputs() async throws {
        let storage = try IsolatedTestStorage(prefix: "fast-voice-timing")
        defer { try? storage.tearDown() }
        FastVoiceSettings.setEnabled(true, in: storage.storage)
        ModelKeys.choose(.deepseek, model: "deepseek-flash", in: storage.storage)
        try ModelKeys.save("test-deepseek-key", for: .deepseek, storage: storage.storage)
        var recognizers: [E2ESystemRecognizer] = []
        var attempts = 0
        let voice = VoiceModel(
            clearTap: { _, _, _ in .clear },
            phoneTool: { _, _, _ in ("ok", false, nil) },
            phoneToolResult: { name, _, _ in
                guard name == "do" else { return VoicePhoneResult(text: "screen", failed: false, screen: nil) }
                attempts += 1
                if attempts == 1 {
                    let page: PhoneAnswer = (" 12 TextField \"approval_required handoff: screen: locked\" (20, 40)", false, nil)
                    var result = VoicePhoneResult(fastVoice: page)
                    result.actionFinishedAt = Date()
                    return result
                }
                // Even a timestamp must not override an approval gate.
                return VoicePhoneResult(text: "waiting for approval", failed: false, screen: nil,
                                        waitingForOwner: true, actionFinishedUptime: 100.25)
            },
            readyCue: {},
            monotonicUptime: { 100 },
            storage: storage.storage,
            fastVoiceAudioFactory: {
                FastVoiceAudio(sessionAdapter: E2EAudioSessionAdapter(), engineAdapter: E2EAudioEngineAdapter(),
                               zeroInputWatchEnabled: false)
            },
            fastVoiceTranscriberFactory: { key, partial, final, error in
                let recognizer = E2ESystemRecognizer()
                recognizers.append(recognizer)
                return FastVoiceTranscriber(apiKey: key, systemRecognizerFactory: { recognizer },
                                            onPartial: partial, onFinal: final, onError: error)
            },
            fastVoiceActionsFactory: { storage, tool, _ in
                FastVoiceActions(storage: storage, tool: tool, streamTurn: { _, _, _, _ in
                    AsyncStream { continuation in
                        continuation.yield(.textDelta("tap 12\ndone\n"))
                        continuation.yield(.done(.normal))
                        continuation.finish()
                    }
                })
            }
        )
        let session = await voice.start()
        let turn = try XCTUnwrap(session)
        let capture = VoiceLogCapture("fast-blocked")
        let first = try XCTUnwrap(recognizers.first)
        first.emit("tap and send", isFinal: true)
        await waitForCondition { recognizers.count == 2 && voice.fastVoiceStatus == .listening }
        XCTAssertEqual(attempts, 1)
        XCTAssertNil(voice.lastEndpointToFirstActionMS)
        let next = try XCTUnwrap(recognizers.dropFirst().first)
        next.emit("tap and send", isFinal: true)
        await waitForCondition { !voice.isOn }
        XCTAssertEqual(attempts, 2)
        let timings = capture.lines().filter { $0.contains("[voice] fast voice timing ") }
        XCTAssertEqual(timings.count, 2)
        XCTAssertTrue(timings.first?.hasSuffix("turn=\(turn) step=0 kind=final endpoint_ms=0") == true)
        XCTAssertNil(voice.lastEndpointToFirstActionMS)
    }

    @MainActor
    func testFastVoiceYieldsToExternalMediaAndStopsCleanlyOnUserStop() async throws {
        let storage = try IsolatedTestStorage(prefix: "fast-voice-yield")
        defer { try? storage.tearDown() }

        FastVoiceSettings.setEnabled(true, in: storage.storage)
        ModelKeys.choose(.openai, model: "gpt-6.1-terra", in: storage.storage)
        try ModelKeys.save("test-openai-key", for: .openai, storage: storage.storage)

        let center = NotificationCenter()
        let sessionAdapter = E2EAudioSessionAdapter()
        let engineAdapter = E2EAudioEngineAdapter()
        let recognizer = E2ESystemRecognizer()

        let voice = VoiceModel(
            clearTap: { _, _, _ in .clear },
            phoneTool: { _, _, _ in ("ok", false, nil) },
            readyCue: {},
            storage: storage.storage,
            fastVoiceAudioFactory: {
                FastVoiceAudio(
                    sessionAdapter: sessionAdapter,
                    engineAdapter: engineAdapter,
                    notificationCenter: center,
                    zeroInputWatchEnabled: false
                )
            },
            fastVoiceTranscriberFactory: { apiKey, onPartial, onFinal, onError in
                FastVoiceTranscriber(
                    apiKey: apiKey,
                    systemRecognizerFactory: { recognizer },
                    onPartial: onPartial,
                    onFinal: onFinal,
                    onError: onError
                )
            }
        )

        let sessionID = await voice.start(microphone: true)
        XCTAssertNotNil(sessionID)
        XCTAssertTrue(voice.isOn)
        XCTAssertTrue(sessionAdapter.active)

        // External video/music begins: Fast Voice yields immediately and ends cleanly.
        center.post(
            name: AVAudioSession.silenceSecondaryAudioHintNotification,
            object: nil,
            userInfo: [
                AVAudioSessionSilenceSecondaryAudioHintTypeKey:
                    AVAudioSession.SilenceSecondaryAudioHintType.begin.rawValue,
            ]
        )
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertFalse(voice.isOn)
        XCTAssertFalse(sessionAdapter.active)
        XCTAssertTrue(recognizer.cancelled)
    }

    @MainActor
    func testFastVoiceEndToEndWithBailianProviderRunsWithoutModifyingExecutionLayer() async throws {
        let storage = try IsolatedTestStorage(prefix: "fast-voice-bailian-e2e")
        defer { try? storage.tearDown() }

        FastVoiceSettings.setEnabled(true, in: storage.storage)
        FastVoiceTranscriptionStore.setSelectedProvider(.bailian, in: storage.storage)
        FastVoiceTranscriptionStore.setBailianRegion(.beijing, in: storage.storage)
        FastVoiceTranscriptionStore.setBailianWorkspaceID("llm-e2e01", in: storage.storage)
        try FastVoiceTranscriptionStore.saveAPIKey("test-bailian-e2e-key", for: .bailian, storage: storage.storage)

        ModelKeys.choose(.deepseek, model: "deepseek-flash", in: storage.storage)
        try ModelKeys.save("test-deepseek-key", for: .deepseek, storage: storage.storage)

        let sessionAdapter = E2EAudioSessionAdapter()
        let engineAdapter = E2EAudioEngineAdapter()
        var bailianTransports: [E2EBailianTransport] = []
        let registry = FastVoiceTranscriptionRegistry.makeDefault(
            bailianTransportFactory: {
                let transport = E2EBailianTransport()
                bailianTransports.append(transport)
                return transport
            }
        )

        var toolNames: [String] = []
        var micActiveAtDo: [Bool] = []
        let launchPCM = Data([0x31, 0x06])
        let voice = VoiceModel(
            clearTap: { _, _, _ in .clear },
            phoneTool: { _, _, _ in ("ok", false, nil) },
            phoneToolResult: { name, args, _ in
                toolNames.append(name)
                if name == "do" {
                    micActiveAtDo.append(sessionAdapter.active)
                    if args.contains("com.tencent.xin") {
                        engineAdapter.emitPCM?(launchPCM)
                        return VoicePhoneResult(text: "did: launch com.tencent.xin", failed: false, screen: nil, readApp: "com.tencent.xin")
                    }
                }
                if name == "look" {
                    return VoicePhoneResult(text: "screen: 393x852 pt\n[12] button Calculator", failed: false, screen: nil)
                }
                return VoicePhoneResult(text: "did action", failed: false, screen: nil)
            },
            readyCue: {},
            storage: storage.storage,
            fastVoiceAudioFactory: {
                FastVoiceAudio(
                    sessionAdapter: sessionAdapter,
                    engineAdapter: engineAdapter,
                    zeroInputWatchEnabled: false
                )
            },
            fastVoiceTranscriptionRegistry: registry,
            fastVoiceActionsFactory: { storage, tool, openLink in
                FastVoiceActions(
                    storage: storage,
                    tool: tool,
                    openLink: openLink,
                    streamTurn: { _, _, _, _ in
                        return AsyncStream { continuation in
                            continuation.yield(.textDelta("tap 12\n"))
                            continuation.yield(.textDelta("done\n"))
                            continuation.yield(.done(.normal))
                            continuation.finish()
                        }
                    }
                )
            }
        )

        let started = await voice.start(microphone: true)
        XCTAssertNotNil(started)
        let firstTransport = try XCTUnwrap(bailianTransports.first)
        XCTAssertEqual(
            firstTransport.connectedRequest?.url?.absoluteString,
            "wss://llm-e2e01.cn-beijing.maas.aliyuncs.com/api-ws/v1/inference"
        )
        let taskID = try XCTUnwrap(firstTransport.capturedTaskID)

        // Feed 16 kHz mono Int16LE PCM from FastVoiceAudio; buffered until task-started arrives.
        let pcmFrame = Data([0x20, 0x05, 0x20, 0x05, 0x20, 0x05, 0x20, 0x05])
        engineAdapter.emitPCM?(pcmFrame)
        XCTAssertTrue(firstTransport.sentBinaries.isEmpty)

        firstTransport.push(BailianStreamingFixtures.taskStarted(taskID: taskID))
        let deadlineStart = ContinuousClock.now + .seconds(2)
        while firstTransport.sentBinaries != [pcmFrame], ContinuousClock.now < deadlineStart {
            await Task.yield()
        }
        XCTAssertEqual(firstTransport.sentBinaries, [pcmFrame])

        // Partial prewarms read-only look without executing actions.
        firstTransport.push(BailianStreamingFixtures.partialResult(taskID: taskID, text: "点一下"))
        let deadlinePartial = ContinuousClock.now + .seconds(2)
        while !toolNames.contains("look"), ContinuousClock.now < deadlinePartial {
            await Task.yield()
        }
        XCTAssertEqual(toolNames, ["look"])
        XCTAssertTrue(micActiveAtDo.isEmpty)

        // Final utterance executes while keeping mic active and arms a fresh Bailian turn for standby.
        firstTransport.push(BailianStreamingFixtures.finalResult(taskID: taskID, text: "点一下计算器"))
        let deadlineStandby = ContinuousClock.now + .seconds(2)
        while !(micActiveAtDo.count == 1 && voice.fastVoiceStatus == .listening && bailianTransports.count == 2),
              ContinuousClock.now < deadlineStandby {
            await Task.yield()
        }
        XCTAssertTrue(voice.isOn)
        XCTAssertEqual(voice.fastVoiceStatus, .listening)
        XCTAssertEqual(micActiveAtDo, [true], "Continuous Fast Voice keeps the microphone active across action execution")
        XCTAssertTrue(firstTransport.closed)
        XCTAssertEqual(bailianTransports.count, 2)
        XCTAssertTrue(voice.lines.isEmpty, "Fast Voice must stay silent with zero TTS summary")

        // Second turn over the new Bailian session works without re-waking, and manual stop closes cleanly.
        let secondTransport = bailianTransports[1]
        let secondTaskID = try XCTUnwrap(secondTransport.capturedTaskID)
        XCTAssertNotEqual(secondTaskID, taskID)
        secondTransport.push(BailianStreamingFixtures.taskStarted(taskID: secondTaskID))
        let pcmFrame2 = Data([0x30, 0x06, 0x30, 0x06])
        engineAdapter.emitPCM?(pcmFrame2)
        let deadlinePCM2 = ContinuousClock.now + .seconds(2)
        while secondTransport.sentBinaries != [pcmFrame2], ContinuousClock.now < deadlinePCM2 {
            await Task.yield()
        }
        XCTAssertEqual(secondTransport.sentBinaries, [pcmFrame2])

        secondTransport.push(BailianStreamingFixtures.finalResult(taskID: secondTaskID, text: "打开微信"))
        await waitForCondition { bailianTransports.count == 3 && voice.fastVoiceStatus == .listening }
        let thirdTransport = try XCTUnwrap(bailianTransports.last)
        let thirdTaskID = try XCTUnwrap(thirdTransport.capturedTaskID)
        XCTAssertTrue(thirdTransport.sentBinaries.isEmpty)
        thirdTransport.push(BailianStreamingFixtures.taskStarted(taskID: thirdTaskID))
        await waitForCondition { thirdTransport.sentBinaries.contains(launchPCM) }
        XCTAssertEqual(thirdTransport.sentBinaries, [launchPCM])

        voice.stop()
        XCTAssertTrue(thirdTransport.closed)
        XCTAssertFalse(voice.isOn)
        XCTAssertFalse(sessionAdapter.active)
        XCTAssertTrue(secondTransport.closed)
    }

    @MainActor
    func testFastVoiceStaleStartCompletionAfterStopAndRestartDoesNotCancelNewSession() async throws {
        // Case A: stale start returns normally after stop() + restart().
        do {
            let storage = try IsolatedTestStorage(prefix: "fast-voice-stale-ok")
            defer { try? storage.tearDown() }
            FastVoiceSettings.setEnabled(true, in: storage.storage)
            ModelKeys.choose(.deepseek, model: "deepseek-flash", in: storage.storage)
            try ModelKeys.save("test-deepseek-key", for: .deepseek, storage: storage.storage)

            let standardAudio = NotificationCenter()
            let session1Audio = E2EAudioSessionAdapter()
            let session2Audio = E2EAudioSessionAdapter()
            let recognizer1 = E2ESystemRecognizer()
            recognizer1.suspendStart = true
            let recognizer2 = E2ESystemRecognizer()
            var audioIndex = 0
            var recognizerIndex = 0

            let voice = VoiceModel(
                clearTap: { _, _, _ in .clear },
                phoneTool: { _, _, _ in ("ok", false, nil) },
                readyCue: {},
                storage: storage.storage,
                audioNotificationCenter: standardAudio,
                fastVoiceAudioFactory: {
                    audioIndex += 1
                    let sessionAdapter = audioIndex == 1 ? session1Audio : session2Audio
                    return FastVoiceAudio(
                        sessionAdapter: sessionAdapter,
                        engineAdapter: E2EAudioEngineAdapter(),
                        zeroInputWatchEnabled: false
                    )
                },
                fastVoiceTranscriberFactory: { apiKey, onPartial, onFinal, onError in
                    recognizerIndex += 1
                    let target = recognizerIndex == 1 ? recognizer1 : recognizer2
                    return FastVoiceTranscriber(
                        apiKey: apiKey,
                        systemRecognizerFactory: { target },
                        onPartial: onPartial,
                        onFinal: onFinal,
                        onError: onError
                    )
                }
            )

            let firstStartTask = Task { @MainActor in
                await voice.start(microphone: true)
            }
            let deadline = ContinuousClock.now + .seconds(2)
            while !recognizer1.isStartSuspended, ContinuousClock.now < deadline {
                await Task.yield()
            }
            XCTAssertTrue(recognizer1.isStartSuspended)

            // A notification delivered only to the standard monitor must not own this startup.
            standardAudio.post(name: AVAudioSession.interruptionNotification, object: nil, userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue
            ])
            XCTAssertTrue(voice.isOn)
            XCTAssertFalse(recognizer1.cancelled)

            // Stop session #1 while connecting, then start session #2 immediately.
            voice.stop()
            let secondSession = await voice.start(microphone: true)
            XCTAssertNotNil(secondSession)
            XCTAssertTrue(voice.isOn)
            XCTAssertTrue(session2Audio.active)
            XCTAssertFalse(recognizer2.cancelled)

            // Now session #1's stale start() finishes late: must NOT cancel session #2.
            recognizer1.releaseStart()
            let firstResult = await firstStartTask.value
            XCTAssertNil(firstResult)
            XCTAssertTrue(voice.isOn, "Stale start completion must not tear down the newer Fast Voice session")
            XCTAssertEqual(TalkActivity.state(of: voice), .listening)
            XCTAssertTrue(session2Audio.active)
            XCTAssertFalse(recognizer2.cancelled)
            XCTAssertTrue(recognizer1.cancelled)

            voice.selectMode(fast: false)
            XCTAssertFalse(session2Audio.active)
            XCTAssertTrue(recognizer2.cancelled)
            XCTAssertFalse(voice.isOn)
            voice.stop()
        }

        // Case B: stale start throws late after stop() + restart() -> still must NOT cancel session #2.
        do {
            let storage = try IsolatedTestStorage(prefix: "fast-voice-stale-err")
            defer { try? storage.tearDown() }
            FastVoiceSettings.setEnabled(true, in: storage.storage)
            ModelKeys.choose(.deepseek, model: "deepseek-flash", in: storage.storage)
            try ModelKeys.save("test-deepseek-key", for: .deepseek, storage: storage.storage)

            let session2Audio = E2EAudioSessionAdapter()
            let recognizer1 = E2ESystemRecognizer()
            recognizer1.suspendStart = true
            let recognizer2 = E2ESystemRecognizer()
            var audioIndex = 0
            var recognizerIndex = 0

            let voice = VoiceModel(
                clearTap: { _, _, _ in .clear },
                phoneTool: { _, _, _ in ("ok", false, nil) },
                readyCue: {},
                storage: storage.storage,
                fastVoiceAudioFactory: {
                    audioIndex += 1
                    let sessionAdapter = audioIndex == 1 ? E2EAudioSessionAdapter() : session2Audio
                    return FastVoiceAudio(
                        sessionAdapter: sessionAdapter,
                        engineAdapter: E2EAudioEngineAdapter(),
                        zeroInputWatchEnabled: false
                    )
                },
                fastVoiceTranscriberFactory: { apiKey, onPartial, onFinal, onError in
                    recognizerIndex += 1
                    let target = recognizerIndex == 1 ? recognizer1 : recognizer2
                    return FastVoiceTranscriber(
                        apiKey: apiKey,
                        systemRecognizerFactory: { target },
                        onPartial: onPartial,
                        onFinal: onFinal,
                        onError: onError
                    )
                }
            )

            let firstStartTask = Task { @MainActor in
                await voice.start(microphone: true)
            }
            let deadline = ContinuousClock.now + .seconds(2)
            while !recognizer1.isStartSuspended, ContinuousClock.now < deadline {
                await Task.yield()
            }
            voice.stop()
            let secondSession = await voice.start(microphone: true)
            XCTAssertNotNil(secondSession)

            recognizer1.failStart(URLError(.timedOut))
            let firstResult = await firstStartTask.value
            XCTAssertNil(firstResult)
            XCTAssertTrue(voice.isOn, "Stale start failure must not tear down the newer Fast Voice session")
            XCTAssertEqual(TalkActivity.state(of: voice), .listening)
            XCTAssertTrue(session2Audio.active)
            XCTAssertFalse(recognizer2.cancelled)

            voice.stop()
        }
    }

    func testFastVoiceDynamicIslandShowsWorkingAndTypingWhileActivityPhaseIsWorking() {
        // After prewarm/toolStarted flips activity phase to .working (AppModel.swift:2380-2398),
        // ActivityFace must still render Fast Voice Working and Typing rather than falling back to Running.
        var typingWhileWorking = PokiState(
            phase: .working,
            headline: "Look at the screen",
            app: "com.apple.mobilenotes",
            thumbnailVersion: 0
        )
        typingWhileWorking.voice = .typing
        let typingFace = typingWhileWorking.face
        XCTAssertEqual(typingFace.content, StatusWord.typing.text)
        XCTAssertEqual(typingFace.symbol, "keyboard")
        XCTAssertEqual(typingFace.compact, .symbol("keyboard", .accent))

        var workingWhileWorking = PokiState(
            phase: .working,
            headline: "Look at the screen",
            app: "com.apple.mobilenotes",
            thumbnailVersion: 0
        )
        workingWhileWorking.voice = .working
        let workingFace = workingWhileWorking.face
        XCTAssertEqual(workingFace.content, StatusWord.working.text)
        XCTAssertEqual(workingFace.symbol, "bolt.fill")
        XCTAssertEqual(workingFace.compact, .symbol("bolt.fill", .accent))

        // Standard Voice states (e.g. .thinking) during .working remain untouched.
        var standardVoiceWorking = PokiState(
            phase: .working,
            headline: "Look at the screen",
            app: nil,
            thumbnailVersion: 0
        )
        standardVoiceWorking.voice = .thinking
        let standardFace = standardVoiceWorking.face
        XCTAssertEqual(standardFace.symbol, "waveform")
        XCTAssertEqual(standardFace.content, StatusWord.running.text)
    }

    @MainActor
    func testEndingRecordingActivityReleasesFastVoiceBeforeRemovingIt() async throws {
        let storage = try IsolatedTestStorage(prefix: "fast-voice-activity-end")
        defer { try? storage.tearDown() }
        FastVoiceSettings.setEnabled(true, in: storage.storage)
        ModelKeys.choose(.deepseek, model: "deepseek-flash", in: storage.storage)
        try ModelKeys.save("test-deepseek-key", for: .deepseek, storage: storage.storage)
        let activity = ActivityController()
        activity.canStart = { false }
        let session = E2EAudioSessionAdapter()
        let engine = E2EAudioEngineAdapter()
        let recognizer = E2ESystemRecognizer()
        var releasedWhileVisible = false
        let voice = VoiceModel(
            clearTap: { _, _, _ in .clear },
            phoneTool: { _, _, _ in ("ok", false, nil) },
            holdMicrophone: { held in
                if held {
                    XCTAssertFalse(session.active, "Pause playback before activating the recorder")
                } else {
                    releasedWhileVisible = activity.isRunning && !session.active && !engine.running
                }
            },
            readyCue: {},
            storage: storage.storage,
            fastVoiceAudioFactory: {
                FastVoiceAudio(sessionAdapter: session, engineAdapter: engine, zeroInputWatchEnabled: false)
            },
            fastVoiceTranscriberFactory: { key, partial, final, error in
                FastVoiceTranscriber(apiKey: key, systemRecognizerFactory: { recognizer },
                                      onPartial: partial, onFinal: final, onError: error)
            }
        )
        let talk = TalkActivity(voice: voice, activity: activity, deviceName: { "Test" }, keepsActivity: { false })
        defer { voice.stop(); activity.end() }
        let outcome = await talk.startHere()
        XCTAssertEqual(outcome, .started)
        XCTAssertTrue(session.active && engine.running)
        withExtendedLifetime(talk) { _ = activity.end() }
        XCTAssertTrue(releasedWhileVisible)
        XCTAssertFalse(session.active || engine.running || voice.isOn)
        XCTAssertFalse(activity.isRunning)
    }

    @MainActor
    func testSilentForegroundRecoverySendsSpeechOnTheOriginalSonioxConnection() async throws {
        let storage = try IsolatedTestStorage(prefix: "fast-mic-recovery")
        defer { try? storage.tearDown() }
        FastVoiceSettings.setEnabled(true, in: storage.storage)
        ModelKeys.choose(.deepseek, model: "deepseek-flash", in: storage.storage)
        try ModelKeys.save("test-deepseek-key", for: .deepseek, storage: storage.storage)
        let session = E2EAudioSessionAdapter()
        let engine = E2EAudioEngineAdapter()
        let transport = E2ESonioxTransport()
        var starts = 0
        var connections = 0
        transport.onConnect = { connections += 1 }
        let speech = Data([42, 0])
        engine.onStart = {
            starts += 1
            if starts == 2 { Task { @MainActor in engine.emitPCM?(speech) } }
        }
        defer { engine.onStart = nil }
        let voice = VoiceModel(
            clearTap: { _, _, _ in .clear },
            phoneTool: { _, _, _ in ("ok", false, nil) },
            readyCue: {},
            storage: storage.storage,
            fastVoiceAudioFactory: {
                FastVoiceAudio(
                    sessionAdapter: session, engineAdapter: engine, notificationCenter: NotificationCenter(),
                    zeroInputWatchEnabled: true, foregroundRoute: { "builtin" },
                    sleep: { duration in
                        if duration == .milliseconds(1500) { return }
                        try await Task.sleep(for: duration)
                    }, isInputMuted: { false }
                )
            },
            fastVoiceTranscriberFactory: { _, partial, final, error in
                FastVoiceTranscriber(apiKey: "test-key", webSocketFactory: { transport },
                                     onPartial: partial, onFinal: final, onError: error)
            }
        )
        defer { voice.stop() }
        let number = await voice.start(microphone: true)
        XCTAssertNotNil(number)
        await waitForCondition { transport.sentBinaries.contains(speech) }
        XCTAssertEqual(transport.sentBinaries, [speech])
        XCTAssertEqual(starts, 2)
        XCTAssertEqual(session.configureCount, 1)
        XCTAssertEqual(connections, 1)
        XCTAssertFalse(transport.closed)
    }

    @MainActor
    func testSonioxCaptureOwnsAudioBeforeHandshakeAndReportsEngineFailure() async throws {
        let storage = try IsolatedTestStorage(prefix: "fast-handoff")
        defer { try? storage.tearDown() }
        FastVoiceSettings.setEnabled(true, in: storage.storage)
        ModelKeys.choose(.deepseek, model: "deepseek-flash", in: storage.storage)
        try ModelKeys.save("test-deepseek-key", for: .deepseek, storage: storage.storage)
        let center = NotificationCenter()
        let adapter = E2EAudioSessionAdapter()
        let engine = E2EAudioEngineAdapter()
        let transport = E2ESonioxTransport()
        var microphoneHeld = false
        transport.onConnect = { XCTAssertTrue(engine.running && microphoneHeld) }
        let voice = VoiceModel(
            clearTap: { _, _, _ in .clear },
            phoneTool: { _, _, _ in ("ok", false, nil) },
            holdMicrophone: { microphoneHeld = $0 },
            readyCue: {},
            storage: storage.storage,
            fastVoiceAudioFactory: {
                FastVoiceAudio(sessionAdapter: adapter, engineAdapter: engine,
                               notificationCenter: center, zeroInputWatchEnabled: false)
            },
            fastVoiceTranscriberFactory: { _, partial, final, error in
                FastVoiceTranscriber(apiKey: "test-key", webSocketFactory: { transport },
                                     onPartial: partial, onFinal: final, onError: error)
            },
            onFastVoicePrepare: { XCTAssertTrue(microphoneHeld) }
        )
        defer { voice.stop() }
        let capture = VoiceLogCapture("fast-restart")
        let started = await voice.start(microphone: true)
        XCTAssertNotNil(started)
        engine.startError = NSError(domain: NSOSStatusErrorDomain, code: -10875,
                                    userInfo: [NSLocalizedDescriptionKey: "private-device-name"])
        center.post(name: .AVAudioEngineConfigurationChange, object: nil)
        await waitForCondition { !voice.isOn }
        XCTAssertFalse(microphoneHeld || adapter.active)
        XCTAssertTrue(transport.closed)
        guard case .lost(let reason) = voice.phase else {
            return XCTFail("Engine failure must stay visible after cleanup")
        }
        for detail in ["-10875", "in=", "out=", "streaming"] {
            XCTAssertTrue(reason.contains(detail), reason)
        }
        XCTAssertFalse(reason.contains("private-device-name"))
        XCTAssertTrue(capture.lines().contains {
            $0.contains("-10875") && $0.contains("in=") && $0.contains("out=") && $0.contains("streaming")
        })
        XCTAssertFalse(capture.lines().contains { $0.contains("private-device-name") })
    }

    @MainActor
    func testForegroundMicDenialAndZeroInputLeaveListeningWithAnError() async throws {
        let storage = try IsolatedTestStorage(prefix: "fast-mic")
        defer { try? storage.tearDown() }
        FastVoiceSettings.setEnabled(true, in: storage.storage)
        ModelKeys.choose(.deepseek, model: "deepseek-flash", in: storage.storage)
        try ModelKeys.save("test-deepseek-key", for: .deepseek, storage: storage.storage)
        for allowed in [false, true] {
            let adapter = E2EAudioSessionAdapter()
            adapter.allowsRecording = allowed
            let engine = E2EAudioEngineAdapter()
            let recognizer = E2ESystemRecognizer()
            let voice = VoiceModel(
                clearTap: { _, _, _ in .clear },
                phoneTool: { _, _, _ in ("ok", false, nil) },
                readyCue: {},
                storage: storage.storage,
                fastVoiceAudioFactory: {
                    FastVoiceAudio(sessionAdapter: adapter, engineAdapter: engine, zeroInputWatchEnabled: true,
                                   sleep: { _ in }, isInputMuted: { false })
                },
                fastVoiceTranscriberFactory: { key, partial, final, error in
                    FastVoiceTranscriber(apiKey: key, systemRecognizerFactory: { recognizer },
                                         onPartial: partial, onFinal: final, onError: error)
                }
            )
            defer { voice.stop() }
            let started = await voice.start(microphone: true)
            XCTAssertNil(started)
            XCTAssertEqual(recognizer.startCount, allowed ? 1 : 0)
            XCTAssertEqual(adapter.configureCount, allowed ? 1 : 0)
            XCTAssertFalse(engine.running || adapter.active || voice.isOn || voice.needsRecordingActivity)
            guard case .lost(let reason) = voice.phase else {
                XCTFail("Expected microphone failure, got \(voice.phase)")
                continue
            }
            XCTAssertFalse(reason.isEmpty)
            XCTAssertTrue(reason.contains(allowed ? "zero_input" : "permission_denied"))
        }
    }

    @MainActor
    func testActivityLossSharesFastVoiceRecoveryWithBackgroundActivation() async throws {
        let storage = try IsolatedTestStorage(prefix: "fast-voice-activity-recovery")
        defer { try? storage.tearDown() }
        FastVoiceSettings.setEnabled(true, in: storage.storage)
        ModelKeys.choose(.deepseek, model: "deepseek-flash", in: storage.storage)
        try ModelKeys.save("test-deepseek-key", for: .deepseek, storage: storage.storage)

        for scenario in ["retried", "backoff", "beforeCapture", "normal", "cancelled", "timeout", "silent"] {
            let activity = ActivityController()
            activity.canStart = { false }
            let session = E2EAudioSessionAdapter()
            session.activationDenials = ["retried", "backoff"].contains(scenario) ? 1 : 0
            if scenario == "beforeCapture" {
                session.onRecordingAccess = { activity.end() }
            }
            let engine = E2EAudioEngineAdapter()
            let voice = VoiceModel(
                clearTap: { _, _, _ in .clear },
                phoneTool: { _, _, _ in ("ok", false, nil) },
                readyCue: {},
                time: VoiceClock(sleep: { delay in
                    if scenario == "backoff", delay == .milliseconds(100) { activity.end() }
                }),
                storage: storage.storage,
                fastVoiceAudioFactory: {
                    FastVoiceAudio(
                        sessionAdapter: session, engineAdapter: engine, notificationCenter: NotificationCenter(),
                        zeroInputWatchEnabled: true, foregroundRoute: { nil },
                        sleep: { _ in
                            await MainActor.run {
                                if session.configureCount > session.backgroundActivations {
                                    engine.emitPCM?(Data([1, 0]))
                                } else if scenario != "timeout" {
                                    engine.hasSustainedSilence = scenario == "silent"
                                    activity.end()
                                }
                            }
                        }, isInputMuted: { false }
                    )
                },
                fastVoiceTranscriberFactory: { key, partial, final, error in
                    FastVoiceTranscriber(apiKey: key, systemRecognizerFactory: { E2ESystemRecognizer() },
                                         onPartial: partial, onFinal: final, onError: error)
                }
            )
            let talk = TalkActivity(voice: voice, activity: activity, deviceName: { "Test" }, keepsActivity: { false })
            defer { voice.stop(); activity.end() }
            let outcome = await talk.startHere()
            session.onRecordingAccess = nil
            XCTAssertFalse(engine.running || session.active, scenario)
            let expectedActivations = ["retried": 2, "beforeCapture": 0][scenario] ?? 1
            XCTAssertEqual(session.backgroundActivations, expectedActivations, scenario)
            switch scenario {
            case "timeout": XCTAssertEqual(outcome, .microphoneUnavailable)
            case "retried", "backoff", "silent": XCTAssertEqual(outcome, .ended, scenario)
            default: XCTAssertEqual(outcome, .liveActivityUnavailable, scenario)
            }
            if outcome == .liveActivityUnavailable || outcome == .microphoneUnavailable {
                let entry = PokiEntry()
                try await entry.requestTalkRecovery {}
                guard case .recoverTalk(let id) = entry.take() else { return XCTFail("Missing retry") }
                if scenario == "cancelled" { entry.cancelTalkRecovery() }
                await voice.start(captureOpening: true, foregroundRecovery: { entry.claimTalkRecovery(id) })
            }
            let continued = ["normal", "beforeCapture", "timeout"].contains(scenario)
            XCTAssertEqual(session.configureCount, session.backgroundActivations + (continued ? 1 : 0), scenario)
            XCTAssertEqual(engine.running, continued, scenario)
            XCTAssertEqual(session.active, continued, scenario)
            XCTAssertEqual(voice.isOn, continued, scenario)
            if !continued {
                let manual = await voice.start()
                XCTAssertNotNil(manual, scenario)
                XCTAssertTrue(engine.running && session.active, scenario)
            }
        }
    }

    @MainActor
    func testBackgroundActivationRetriesInsideGrantWithoutOpeningPoki() async throws {
        let storage = try IsolatedTestStorage(prefix: "fast-voice-activation")
        defer { try? storage.tearDown() }
        FastVoiceSettings.setEnabled(true, in: storage.storage)
        ModelKeys.choose(.deepseek, model: "deepseek-flash", in: storage.storage)
        try ModelKeys.save("test-deepseek-key", for: .deepseek, storage: storage.storage)
        for scenario in ["recover", "expired", "lostActivity", "exhausted", "foreground"] {
            let adapter = E2EAudioSessionAdapter()
            adapter.activationDenials = scenario == "recover" ? 1 : 10
            let engine = E2EAudioEngineAdapter()
            let transport = E2ESonioxTransport()
            let uptime = LockedClock(100)
            var waits = 0
            var foregroundRequests = 0
            let voice = VoiceModel(
                clearTap: { _, _, _ in .clear },
                phoneTool: { _, _, _ in ("ok", false, nil) },
                readyCue: {},
                time: VoiceClock(sleep: { _ in
                    waits += 1
                    if scenario == "expired" { uptime.now += 4 }
                }),
                monotonicUptime: { uptime.read() },
                storage: storage.storage,
                fastVoiceAudioFactory: {
                    FastVoiceAudio(sessionAdapter: adapter, engineAdapter: engine, zeroInputWatchEnabled: false)
                },
                fastVoiceTranscriberFactory: { _, partial, final, error in
                    FastVoiceTranscriber(apiKey: "test-key", webSocketFactory: { transport },
                                         onPartial: partial, onFinal: final, onError: error)
                }
            )
            defer { voice.stop() }
            let grant = scenario == "foreground" ? nil : voice.makeBackgroundRecordingGrant(token: UUID())
            let started = await voice.start(
                microphone: true, backgroundRecordingGrant: grant,
                canStartBackgroundCapture: { scenario != "lostActivity" || waits == 0 },
                onBackgroundCaptureFailure: { foregroundRequests += 1 }
            )
            XCTAssertEqual(foregroundRequests, 0, scenario)
            XCTAssertEqual(adapter.backgroundActivations, scenario == "foreground" ? 0 : adapter.configureCount, scenario)
            XCTAssertEqual(started != nil, scenario == "recover", scenario)
            XCTAssertEqual(transport.connectedRequest != nil, scenario == "recover", scenario)
            XCTAssertEqual(engine.running, scenario == "recover", scenario)
            if scenario == "recover" {
                XCTAssertEqual(adapter.configureCount, 2)
                XCTAssertEqual(waits, 1)
            } else if scenario == "exhausted" {
                XCTAssertEqual(adapter.configureCount, 2)
                guard case .lost(let reason) = voice.phase else { return XCTFail("Missing activation error") }
                XCTAssertTrue(reason.contains("560557684"))
            } else {
                XCTAssertEqual(adapter.configureCount, 1, scenario)
            }
        }
    }

    @MainActor
    func testFastVoiceBackgroundCaptureFailureAndZeroInputTimeoutRequestForegroundRecovery() async throws {
        // Case A: background audio.start() throws -> invokes onBackgroundCaptureFailure without marking lost.
        do {
            let storage = try IsolatedTestStorage(prefix: "fast-voice-bg-start-fail")
            defer { try? storage.tearDown() }
            FastVoiceSettings.setEnabled(true, in: storage.storage)
            ModelKeys.choose(.deepseek, model: "deepseek-flash", in: storage.storage)
            try ModelKeys.save("test-deepseek-key", for: .deepseek, storage: storage.storage)

            let engineAdapter = E2EAudioEngineAdapter()
            let capture = VoiceLogCapture("background-failure")
            engineAdapter.startError = NSError(domain: NSOSStatusErrorDomain, code: -10875)
            let recognizer = E2ESystemRecognizer()
            var recoveryRequested = 0

            let voice = VoiceModel(
                clearTap: { _, _, _ in .clear },
                phoneTool: { _, _, _ in ("ok", false, nil) },
                readyCue: {},
                storage: storage.storage,
                fastVoiceAudioFactory: {
                    FastVoiceAudio(
                        sessionAdapter: E2EAudioSessionAdapter(),
                        engineAdapter: engineAdapter,
                        zeroInputWatchEnabled: false
                    )
                },
                fastVoiceTranscriberFactory: { apiKey, onPartial, onFinal, onError in
                    FastVoiceTranscriber(
                        apiKey: apiKey,
                        systemRecognizerFactory: { recognizer },
                        onPartial: onPartial,
                        onFinal: onFinal,
                        onError: onError
                    )
                }
            )

            let grant = voice.makeBackgroundRecordingGrant(token: UUID())
            let started = await voice.start(
                microphone: true,
                backgroundRecordingGrant: grant,
                onBackgroundCaptureFailure: { recoveryRequested += 1 }
            )
            XCTAssertNil(started)
            XCTAssertEqual(recoveryRequested, 1)
            XCTAssertTrue(capture.lines().contains {
                $0.contains("-10875") && $0.contains("state=streaming") && $0.contains("in=") && $0.contains("out=")
            })
            XCTAssertEqual(voice.phase, .off)
            XCTAssertTrue(recognizer.cancelled)
        }

        // A foreground route can already be visible during the background recording grant.
        func checkTimeout(route: String?, silentCallbacks: Bool) async throws {
            let storage = try IsolatedTestStorage(prefix: "fast-voice-bg-timeout")
            defer { try? storage.tearDown() }
            FastVoiceSettings.setEnabled(true, in: storage.storage)
            ModelKeys.choose(.deepseek, model: "deepseek-flash", in: storage.storage)
            try ModelKeys.save("test-deepseek-key", for: .deepseek, storage: storage.storage)

            let recognizer = E2ESystemRecognizer()
            let engine = E2EAudioEngineAdapter()
            var starts = 0
            engine.onStart = { starts += 1 }
            var recoveryRequested = 0

            let voice = VoiceModel(
                clearTap: { _, _, _ in .clear },
                phoneTool: { _, _, _ in ("ok", false, nil) },
                readyCue: {},
                storage: storage.storage,
                fastVoiceAudioFactory: {
                    FastVoiceAudio(
                        sessionAdapter: E2EAudioSessionAdapter(),
                        engineAdapter: engine,
                        zeroInputWatchEnabled: true,
                        foregroundRoute: { route },
                        sleep: { _ in
                            await MainActor.run {
                                guard silentCallbacks, !engine.hasSustainedSilence else { return }
                                let silence = Data(repeating: 0, count: 16_000)
                                engine.emitPCM?(silence)
                                engine.emitPCM?(silence)
                                engine.hasSustainedSilence = true
                            }
                        },
                        isInputMuted: { false }
                    )
                },
                fastVoiceTranscriberFactory: { apiKey, onPartial, onFinal, onError in
                    FastVoiceTranscriber(
                        apiKey: apiKey,
                        systemRecognizerFactory: { recognizer },
                        onPartial: onPartial,
                        onFinal: onFinal,
                        onError: onError
                    )
                }
            )

            let grant = voice.makeBackgroundRecordingGrant(token: UUID())
            let started = await voice.start(
                microphone: true,
                backgroundRecordingGrant: grant,
                onBackgroundCaptureFailure: { recoveryRequested += 1 }
            )
            XCTAssertNil(started)
            XCTAssertEqual(starts, 1)
            XCTAssertFalse(engine.running)
            XCTAssertTrue(recognizer.cancelled)
            if silentCallbacks {
                XCTAssertEqual(recoveryRequested, 0)
                guard case .lost = voice.phase else { return XCTFail("Expected silent input failure") }
            } else {
                XCTAssertEqual(recoveryRequested, 1)
                XCTAssertEqual(voice.phase, .off)
            }
        }
        for route in [nil, "builtin"] {
            try await checkTimeout(route: route, silentCallbacks: false)
            try await checkTimeout(route: route, silentCallbacks: true)
        }
    }

    @MainActor
    func testFastVoiceWithOnlyMacVoiceBridgeDoesNotReportAvailable() throws {
        let storage = try IsolatedTestStorage(prefix: "fast-voice-bridge-only")
        defer { try? storage.tearDown() }

        let voice = VoiceModel(
            clearTap: { _, _, _ in .clear },
            phoneTool: { _, _, _ in ("ok", false, nil) },
            readyCue: {},
            storage: storage.storage
        )

        // Configure only a Mac voice bridge with no on-device model API key.
        XCTAssertTrue(voice.setBridge(BridgeStub.address))
        XCTAssertFalse(ModelKeys.hasUsableKey(in: storage.storage))

        // Standard Voice remains available via the Mac voice bridge.
        FastVoiceSettings.setEnabled(false, in: storage.storage)
        XCTAssertTrue(voice.canTalk)
        XCTAssertTrue(voice.canTalkLive)

        // Fast Voice does not use the Mac voice bridge and must not report available without a model key.
        FastVoiceSettings.setEnabled(true, in: storage.storage)
        XCTAssertFalse(voice.canTalk)
        XCTAssertFalse(voice.canTalkLive)
    }

    @MainActor
    func testFastVoiceTriggersImmediateWarmUpOnMicOpenAndSkipsIrrelevantLookForAppLaunch() async throws {
        let storage = try IsolatedTestStorage(prefix: "fast-voice-warmup")
        defer { try? storage.tearDown() }

        FastVoiceSettings.setEnabled(true, in: storage.storage)
        ModelKeys.choose(.deepseek, model: "deepseek-flash", in: storage.storage)
        try ModelKeys.save("test-deepseek-key", for: .deepseek, storage: storage.storage)

        let sessionAdapter = E2EAudioSessionAdapter()
        let engineAdapter = E2EAudioEngineAdapter()
        let recognizer = E2ESystemRecognizer()
        recognizer.suspendStart = true

        var prepareCalls = 0
        var toolLog: [(name: String, args: String)] = []
        var uptimeNow: TimeInterval = 500.0

        let voice = VoiceModel(
            clearTap: { _, _, _ in .clear },
            phoneTool: { _, _, _ in ("ok", false, nil) },
            phoneToolResult: { name, args, _ in
                toolLog.append((name, args))
                uptimeNow += 0.14
                return VoicePhoneResult(
                    text: "app: Calculator (com.apple.calculator)\ndid: launch com.apple.calculator (sent, 140 ms)",
                    failed: false,
                    screen: nil,
                    readApp: "com.apple.calculator",
                    actionFinishedAt: Date(),
                    actionFinishedUptime: uptimeNow
                )
            },
            readyCue: {},
            monotonicUptime: { uptimeNow },
            storage: storage.storage,
            fastVoiceAudioFactory: {
                FastVoiceAudio(
                    sessionAdapter: sessionAdapter,
                    engineAdapter: engineAdapter,
                    zeroInputWatchEnabled: false
                )
            },
            fastVoiceTranscriberFactory: { apiKey, onPartial, onFinal, onError in
                FastVoiceTranscriber(
                    apiKey: apiKey,
                    systemRecognizerFactory: { recognizer },
                    onPartial: onPartial,
                    onFinal: onFinal,
                    onError: onError
                )
            },
            onFastVoicePrepare: {
                prepareCalls += 1
            }
        )

        let startTask = Task { await voice.start(microphone: true) }
        let startDeadline = ContinuousClock.now + .seconds(2)
        while !recognizer.isStartSuspended, ContinuousClock.now < startDeadline {
            await Task.yield()
        }
        XCTAssertEqual(prepareCalls, 1, "Automation warm-up must fire immediately on mic open, before STT handshake finishes")

        recognizer.suspendStart = false
        recognizer.releaseStart()
        _ = await startTask.value
        XCTAssertEqual(voice.fastVoiceStatus, .listening)

        // Streaming app-launch partials must not trigger any irrelevant look call.
        recognizer.emit("打开", isFinal: false)
        recognizer.emit("打开计算器", isFinal: false)
        await Task.yield()
        XCTAssertTrue(toolLog.isEmpty, "App-launch partials must not issue irrelevant look calls")

        recognizer.emit("打开计算器，", isFinal: true)
        let finishDeadline = ContinuousClock.now + .seconds(2)
        while !(toolLog.count == 1 && voice.fastVoiceStatus == .listening), ContinuousClock.now < finishDeadline {
            await Task.yield()
        }
        XCTAssertEqual(toolLog.map(\.name), ["do"])
        XCTAssertTrue(toolLog[0].args.contains(#""bundle":"com.apple.calculator""#), toolLog[0].args)
        XCTAssertTrue(toolLog[0].args.contains(#""fast_voice_dispatch_only":true"#), toolLog[0].args)
        XCTAssertEqual(voice.lastEndpointToFirstActionMS, 140)
        XCTAssertTrue(voice.isOn)
        XCTAssertEqual(voice.fastVoiceStatus, .listening)
        XCTAssertTrue(sessionAdapter.active)

        voice.stop()
        XCTAssertFalse(voice.isOn)
        XCTAssertFalse(sessionAdapter.active)
    }

    @MainActor
    func testFastVoiceRepeatedPartialsDoNotCancelOrDuplicateInFlightPrewarm() async throws {
        let storage = try IsolatedTestStorage(prefix: "fast-voice-single-prewarm")
        defer { try? storage.tearDown() }

        FastVoiceSettings.setEnabled(true, in: storage.storage)
        ModelKeys.choose(.deepseek, model: "deepseek-flash", in: storage.storage)
        try ModelKeys.save("test-deepseek-key", for: .deepseek, storage: storage.storage)

        let sessionAdapter = E2EAudioSessionAdapter()
        let engineAdapter = E2EAudioEngineAdapter()
        let recognizer = E2ESystemRecognizer()
        let stubModel = PiSwiftAI.Model(
            id: "deepseek-flash",
            name: "DeepSeek V4.1 Flash",
            api: .openAICompletions,
            provider: "deepseek",
            baseUrl: "https://example.invalid/v1",
            reasoning: false,
            input: [.text],
            cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
            contextWindow: 128_000,
            maxTokens: 4096
        )

        var lookCount = 0
        var doCount = 0
        var lookCancelled = false
        var lookGate: CheckedContinuation<VoicePhoneResult, Never>?

        let voice = VoiceModel(
            clearTap: { _, _, _ in .clear },
            phoneTool: { _, _, _ in ("ok", false, nil) },
            phoneToolResult: { name, _, cancellation in
                if name == "look" {
                    lookCount += 1
                    let result = await withCheckedContinuation { continuation in
                        lookGate = continuation
                    }
                    if cancellation?.isCancelled == true { lookCancelled = true }
                    return result
                }
                doCount += 1
                return VoicePhoneResult(text: "did: tap 1", failed: false, screen: nil, actionFinishedAt: Date(), actionFinishedUptime: 10.1)
            },
            readyCue: {},
            storage: storage.storage,
            fastVoiceAudioFactory: {
                FastVoiceAudio(
                    sessionAdapter: sessionAdapter,
                    engineAdapter: engineAdapter,
                    zeroInputWatchEnabled: false
                )
            },
            fastVoiceTranscriberFactory: { apiKey, onPartial, onFinal, onError in
                FastVoiceTranscriber(
                    apiKey: apiKey,
                    systemRecognizerFactory: { recognizer },
                    onPartial: onPartial,
                    onFinal: onFinal,
                    onError: onError
                )
            },
            fastVoiceActionsFactory: { storage, tool, openLink in
                FastVoiceActions(
                    storage: storage,
                    tool: tool,
                    openLink: openLink,
                    resolveModel: {
                        FastVoiceModelSelection(provider: .deepseek, model: stubModel, thinkingLevel: .off, apiReasoning: nil)
                    },
                    streamTurn: { _, _, _, _ in
                        return AsyncStream { continuation in
                            continuation.yield(.textDelta("tap 1\ndone\n"))
                            continuation.yield(.done(.normal))
                            continuation.finish()
                        }
                    }
                )
            }
        )

        _ = await voice.start(microphone: true)
        recognizer.emit("点击", isFinal: false)
        let waitLook = ContinuousClock.now + .seconds(2)
        while lookGate == nil, ContinuousClock.now < waitLook {
            await Task.yield()
        }
        // Subsequent partials must keep the first prewarm running rather than cancelling it into a second round.
        recognizer.emit("点击确", isFinal: false)
        recognizer.emit("点击确认按钮", isFinal: false)
        await Task.yield()

        lookGate?.resume(returning: VoicePhoneResult(text: " 1 Button \"确认\" (10, 10)", failed: false, screen: nil))
        lookGate = nil

        recognizer.emit("点击确认按钮", isFinal: true)
        let finishDeadline = ContinuousClock.now + .seconds(2)
        while !(doCount == 1 && voice.fastVoiceStatus == .listening), ContinuousClock.now < finishDeadline {
            await Task.yield()
        }
        XCTAssertFalse(lookCancelled, "Subsequent partials must not cancel an in-flight prewarm")
        XCTAssertEqual(lookCount, 1, "Prewarm must run once and be reused by the finalized utterance")
        XCTAssertTrue(voice.isOn)
        XCTAssertEqual(voice.fastVoiceStatus, .listening)
        voice.stop()
        XCTAssertFalse(voice.isOn)
    }

    @MainActor
    func testFastVoiceRoutesOnlyThroughTrustedFastVoicePathAndCancelStaysIsolated() async throws {
        let storage = try IsolatedTestStorage(prefix: "fast-voice-trusted-route")
        defer { try? storage.tearDown() }

        FastVoiceSettings.setEnabled(true, in: storage.storage)
        ModelKeys.choose(.deepseek, model: "deepseek-flash", in: storage.storage)
        try ModelKeys.save("test-deepseek-key", for: .deepseek, storage: storage.storage)

        let sessionAdapter = E2EAudioSessionAdapter()
        let engineAdapter = E2EAudioEngineAdapter()
        let recognizer = E2ESystemRecognizer()
        let stubModel = PiSwiftAI.Model(
            id: "deepseek-flash",
            name: "DeepSeek V4.1 Flash",
            api: .openAICompletions,
            provider: "deepseek",
            baseUrl: "https://example.invalid/v1",
            reasoning: false,
            input: [.text],
            cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
            contextWindow: 128_000,
            maxTokens: 4096
        )

        var standardToolCalls: [String] = []
        var fastVoiceToolCalls: [String] = []
        var clearTapCalls = 0
        var activeCancellation: PhoneOperationCancellation?
        var holdDoGate: CheckedContinuation<VoicePhoneResult, Never>?
        var shouldHoldDo = false
        var showingPayment = false

        let voice = VoiceModel(
            clearTap: { _, _, _ in
                clearTapCalls += 1
                return .clear
            },
            phoneTool: { name, _, _ in
                standardToolCalls.append("phoneTool:\(name)")
                return ("ok", false, nil)
            },
            phoneToolResult: { name, _, _ in
                standardToolCalls.append("phoneToolResult:\(name)")
                return VoicePhoneResult(text: "ok", failed: false, screen: nil)
            },
            fastVoicePhoneToolResult: { name, _, cancellation in
                fastVoiceToolCalls.append(name)
                activeCancellation = cancellation
                if name == "do", shouldHoldDo {
                    return await withCheckedContinuation { continuation in
                        holdDoGate = continuation
                    }
                }
                if name == "look" {
                    let title = showingPayment ? "Pay $500" : "Open catalog"
                    return VoicePhoneResult(text: "app: Shop (com.example.shop)\n 1 Button \"\(title)\" (16, 160)", failed: false, screen: nil, readApp: "com.example.shop")
                }
                return VoicePhoneResult(text: "app: Shop (com.example.shop)\ndid: tap 1\nstream_step: same_screen_dispatched", failed: false, screen: nil, readApp: "com.example.shop", actionFinishedAt: Date(), actionFinishedUptime: 20.1)
            },
            readyCue: {},
            storage: storage.storage,
            fastVoiceAudioFactory: {
                FastVoiceAudio(
                    sessionAdapter: sessionAdapter,
                    engineAdapter: engineAdapter,
                    zeroInputWatchEnabled: false
                )
            },
            fastVoiceTranscriberFactory: { apiKey, onPartial, onFinal, onError in
                FastVoiceTranscriber(
                    apiKey: apiKey,
                    systemRecognizerFactory: { recognizer },
                    onPartial: onPartial,
                    onFinal: onFinal,
                    onError: onError
                )
            },
            fastVoiceActionsFactory: { storage, tool, openLink in
                FastVoiceActions(
                    storage: storage,
                    tool: tool,
                    openLink: openLink,
                    resolveModel: {
                        FastVoiceModelSelection(provider: .deepseek, model: stubModel, thinkingLevel: .off, apiReasoning: nil)
                    },
                    streamTurn: { _, _, _, _ in
                        AsyncStream { continuation in
                            continuation.yield(.textDelta("tap 1\ndone\n"))
                            continuation.yield(.done(.normal))
                            continuation.finish()
                        }
                    }
                )
            }
        )

        // Payment labels on the simulated shop screen use the same owner Fast Voice route.
        showingPayment = true
        _ = await voice.start(microphone: true)
        recognizer.emit("点击支付按钮", isFinal: true)
        let paymentDeadline = ContinuousClock.now + .seconds(2)
        while !(fastVoiceToolCalls == ["look", "do"] && voice.fastVoiceStatus == .listening), ContinuousClock.now < paymentDeadline {
            await Task.yield()
        }
        XCTAssertEqual(fastVoiceToolCalls, ["look", "do"])
        XCTAssertTrue(standardToolCalls.isEmpty)
        XCTAssertEqual(clearTapCalls, 0)
        XCTAssertTrue(voice.isOn)
        XCTAssertTrue(voice.isFastVoiceActive)
        XCTAssertEqual(voice.fastVoiceStatus, .listening)
        voice.stop()
        fastVoiceToolCalls.removeAll()
        showingPayment = false

        // 1. Fast Voice executes strictly through `fastVoicePhoneToolResult`, never standard `phoneToolResult` or `clearTap`.
        _ = await voice.start(microphone: true)
        XCTAssertTrue(voice.isFastVoiceActive)
        recognizer.emit("点击商品目录", isFinal: true)
        let deadline1 = ContinuousClock.now + .seconds(2)
        while !(fastVoiceToolCalls == ["look", "do"] && voice.fastVoiceStatus == .listening), ContinuousClock.now < deadline1 {
            await Task.yield()
        }
        XCTAssertTrue(voice.isFastVoiceActive, "Continuous Fast Voice remains active in standby after Turn 1")
        XCTAssertEqual(fastVoiceToolCalls, ["look", "do"])
        XCTAssertTrue(standardToolCalls.isEmpty, "Fast Voice must never route through standard Voice tool handlers: \(standardToolCalls)")
        XCTAssertEqual(clearTapCalls, 0, "Fast Voice must never invoke clearTap approval prompts")

        // 2. Stopping Fast Voice mid-action on a continuous follow-up turn cancels its own PhoneOperationCancellation cleanly and resets `isFastVoiceActive`.
        fastVoiceToolCalls.removeAll()
        activeCancellation = nil
        shouldHoldDo = true
        recognizer.emit("点击商品目录", isFinal: true)
        let waitHold = ContinuousClock.now + .seconds(2)
        while holdDoGate == nil, ContinuousClock.now < waitHold {
            await Task.yield()
        }
        let suspendedDoGate = try XCTUnwrap(holdDoGate, "Fast Voice do action must be suspended in flight before stop() cancels it")
        XCTAssertEqual(fastVoiceToolCalls, ["look", "do"], "Fast Voice must have reached and suspended inside the do step before stop()")
        let opCancel = try XCTUnwrap(activeCancellation)
        XCTAssertFalse(opCancel.isCancelled)

        voice.stop()
        XCTAssertFalse(voice.isFastVoiceActive)
        XCTAssertTrue(opCancel.isCancelled, "Stopping Fast Voice must immediately cancel its in-flight operation")
        holdDoGate = nil
        suspendedDoGate.resume(returning: VoicePhoneResult(text: "cancelled: stopped", failed: true, screen: nil))
        XCTAssertTrue(standardToolCalls.isEmpty)
        XCTAssertEqual(clearTapCalls, 0)
    }

    @MainActor
    func testFastVoiceTalkActivityAndAppIdlePreserveNormalRunAndHandoff() async throws {
        // 1. TalkActivity running Fast Voice must NEVER fold an active normal run or touch its stepCount/approval.
        do {
            let storage = try IsolatedTestStorage(prefix: "fast-voice-talk-activity-isolation")
            defer { try? storage.tearDown() }
            FastVoiceSettings.setEnabled(true, in: storage.storage)
            ModelKeys.choose(.deepseek, model: "deepseek-flash", in: storage.storage)
            try ModelKeys.save("test-deepseek-key", for: .deepseek, storage: storage.storage)

            let activity = ActivityController()
            activity.canStart = { false }
            activity.update {
                $0.phase = .working
                $0.headline = "Look at Shop"
                $0.since = Date()
            }
            activity.record(step: "Look at Shop", ok: true)
            XCTAssertEqual(activity.state.phase, .working)
            XCTAssertEqual(activity.state.stepCount, 1)
            XCTAssertEqual(activity.state.previous, "Look at Shop")

            let sessionAdapter = E2EAudioSessionAdapter()
            let engineAdapter = E2EAudioEngineAdapter()
            let recognizer = E2ESystemRecognizer()
            let stubModel = PiSwiftAI.Model(
                id: "deepseek-flash",
                name: "DeepSeek V4.1 Flash",
                api: .openAICompletions,
                provider: "deepseek",
                baseUrl: "https://example.invalid/v1",
                reasoning: false,
                input: [.text],
                cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
                contextWindow: 128_000,
                maxTokens: 4096
            )
            var completedFastDo = false
            let voice = VoiceModel(
                clearTap: { _, _, _ in .clear },
                phoneTool: { _, _, _ in ("ok", false, nil) },
                fastVoicePhoneToolResult: { name, _, _ in
                    if name == "look" {
                        return VoicePhoneResult(text: "app: Shop\n 1 Button \"Confirm\" (16, 160)", failed: false, screen: nil, readApp: "com.example.shop")
                    }
                    completedFastDo = true
                    return VoicePhoneResult(text: "did: tap 1", failed: false, screen: nil, readApp: "com.example.shop", actionFinishedAt: Date(), actionFinishedUptime: 10.1)
                },
                readyCue: {},
                storage: storage.storage,
                fastVoiceAudioFactory: {
                    FastVoiceAudio(sessionAdapter: sessionAdapter, engineAdapter: engineAdapter, zeroInputWatchEnabled: false)
                },
                fastVoiceTranscriberFactory: { apiKey, onPartial, onFinal, onError in
                    FastVoiceTranscriber(apiKey: apiKey, systemRecognizerFactory: { recognizer }, onPartial: onPartial, onFinal: onFinal, onError: onError)
                },
                fastVoiceActionsFactory: { storage, tool, openLink in
                    FastVoiceActions(
                        storage: storage,
                        tool: tool,
                        openLink: openLink,
                        resolveModel: { FastVoiceModelSelection(provider: .deepseek, model: stubModel, thinkingLevel: .off, apiReasoning: nil) },
                        streamTurn: { _, _, _, _ in
                            return AsyncStream { continuation in
                                continuation.yield(.textDelta("tap 1\ndone\n"))
                                continuation.yield(.done(.normal))
                                continuation.finish()
                            }
                        }
                    )
                }
            )
            let talkActivity = TalkActivity(voice: voice, activity: activity, deviceName: { "iPhone" }, keepsActivity: { true })
            _ = talkActivity

            _ = await voice.start(microphone: true)
            let listenDeadline = ContinuousClock.now + .seconds(2)
            while activity.state.voice != .listening, ContinuousClock.now < listenDeadline {
                await Task.yield()
            }
            XCTAssertEqual(activity.state.voice, .listening)

            recognizer.emit("点击确认", isFinal: true)
            let standbyDeadline = ContinuousClock.now + .seconds(2)
            while !(completedFastDo && voice.fastVoiceStatus == .listening && activity.state.voice == .listening),
                  ContinuousClock.now < standbyDeadline {
                await Task.yield()
            }
            XCTAssertEqual(activity.state.voice, .listening)
            XCTAssertEqual(activity.state.phase, .working, "Returning to standby must never fold an unrelated normal task's working run")
            XCTAssertEqual(activity.state.stepCount, 1, "Fast Voice steps must never increment a normal task's stepCount")

            voice.stop()
            let endDeadline = ContinuousClock.now + .seconds(2)
            while voice.isOn || activity.state.voice != nil, ContinuousClock.now < endDeadline {
                await Task.yield()
            }

            XCTAssertNil(activity.state.voice)
            XCTAssertEqual(activity.state.phase, .working, "Manual Fast Voice stop must never fold an unrelated normal task's working run")
            XCTAssertEqual(activity.state.stepCount, 1, "Fast Voice steps must never increment a normal task's stepCount")
            XCTAssertEqual(activity.state.previous, "Look at Shop")
        }

        // 2. AppModel 60 s idle cleanup after Fast Voice wakes an in-process session while a normal
        // task holds an active handoff MUST NOT end the handoff or switch back to the origin app.
        do {
            try XCTSkipUnless(AutomationPath.current == .inProcess, "Poki Runner path")
            let storage = try IsolatedTestStorage(prefix: "fast-voice-idle-handoff")
            defer { try? storage.tearDown() }
            InProcessWDA.gate.withLock { $0 = InProcessWDA.OpenGate() }
            let session = FakeAutomation()
            let transport = FastVoiceIdleSpyTransport(session: session)
            let model = AppModel(
                launcher: FakeLauncher(),
                pairer: FakePairing(),
                automation: session,
                transport: transport,
                storage: storage.storage
            )
            defer { model.stopSession() }

            model.loopback.simulate(.working(ms: 9))
            model.setup.loopback = .proxy
            XCTAssertTrue(model.setRelay("https://relay.invalid"))
            model.startSession()
            model.idleStopSeconds = 60

            // Each simulator launch probes the local runner, including a wake after handoff.
            @MainActor func finishRunnerProbe(by deadline: ContinuousClock.Instant) async throws {
                while !["failed", "running"].contains(model.runner.state) {
                    guard ContinuousClock.now < deadline else {
                        return XCTFail("The simulator runner probe did not finish")
                    }
                    try await Task.sleep(for: .milliseconds(20))
                }
                model.runnerChanged(RunnerStatus(state: "running", code: "local_ddi"))
            }

            model.wakeRunner()
            try await finishRunnerProbe(by: ContinuousClock.now + .seconds(5))
            let openDeadline = ContinuousClock.now + .seconds(5)
            while !model.hasOpenInProcessSession, ContinuousClock.now < openDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }

            XCTAssertTrue(session.isOpen && model.hasOpenInProcessSession)
            _ = await model.runTool("look", arguments: "{}")
            let closesBeforeHandoff = model.lastInProcessClose?.number ?? 0
            _ = await model.runTool("do", arguments: #"{"actions":[{"handoff":{"kind":"password","text":"Enter password"}}]}"#)
            let handoffDeadline = ContinuousClock.now + .seconds(5)
            while model.handoffText == nil || !model.runnerPaused || (model.lastInProcessClose?.number ?? 0) <= closesBeforeHandoff,
                  ContinuousClock.now < handoffDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertNotNil(model.handoffText)
            XCTAssertGreaterThan(try XCTUnwrap(model.lastInProcessClose).number, closesBeforeHandoff)
            XCTAssertTrue(model.runnerPaused)
            XCTAssertFalse(model.hasOpenInProcessSession)

            // Leave origin app, simulate Fast Voice waking automation and then idling past 60 s.
            await transport.leaveOrigin()
            let preparesBeforeWake = session.prepares
            model.warmUpForFastVoice()
            let wakeDeadline = ContinuousClock.now + .seconds(5)
            try await finishRunnerProbe(by: wakeDeadline)
            while !model.hasOpenInProcessSession || model.runnerPaused, ContinuousClock.now < wakeDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }

            XCTAssertGreaterThan(session.prepares, preparesBeforeWake)
            XCTAssertTrue(session.isOpen && model.hasOpenInProcessSession)
            XCTAssertFalse(model.runnerPaused)
            XCTAssertNotNil(model.handoffText)
            XCTAssertEqual(model.idleStopSeconds, 60)
            XCTAssertEqual(model.activityText, "Idle")
            XCTAssertTrue(model.approvals.isEmpty)
            XCTAssertFalse(model.voice.isOn)
            model.checkIdle(now: Date().addingTimeInterval(120))
            try await Task.sleep(for: .milliseconds(150))

            XCTAssertNotNil(model.handoffText, "Idle standby after Fast Voice must never terminate a normal task's active handoff")
            let activations = await transport.activationCount
            XCTAssertEqual(activations, 0, "Idle standby during an active handoff must never switch back to the origin app")
            XCTAssertTrue(model.runnerPaused, "Idle in-process session should still rest quietly")
        }
    }

    @MainActor
    func testFastVoiceCanInterruptOrStopAfterSixteenScrolls() async throws {
        for manual in [false, true] {
            let storage = try IsolatedTestStorage(prefix: "fast-voice-long-scroll")
            defer { try? storage.tearDown() }
            FastVoiceSettings.setEnabled(true, in: storage.storage)
            ModelKeys.choose(.deepseek, model: "deepseek-flash", in: storage.storage)
            try ModelKeys.save("test-deepseek-key", for: .deepseek, storage: storage.storage)

            var recognizers: [E2ESystemRecognizer] = []
            let engine = E2EAudioEngineAdapter()
            var rounds = 0
            var scrolls = 0
            var photoLaunches = 0
            var operation: PhoneOperationCancellation?
            var pending: CheckedContinuation<Void, Never>?
            let voice = VoiceModel(
                clearTap: { _, _, _ in .clear },
                phoneTool: { _, _, _ in ("", true, nil) },
                fastVoicePhoneToolResult: { name, args, token in
                    if name == "do" {
                        if args.contains("com.apple.mobileslideshow") {
                            XCTAssertTrue(operation?.isCancelled == true)
                            photoLaunches += 1
                            return VoicePhoneResult(text: "did: launch com.apple.mobileslideshow", failed: false,
                                                    screen: nil, readApp: "com.apple.mobileslideshow")
                        }
                        XCTAssertTrue(args.contains("swipe") || args.contains("scroll"))
                        scrolls += 1
                        if scrolls == 16 {
                            operation = token
                            await withCheckedContinuation { pending = $0 }
                        }
                    }
                    return VoicePhoneResult(
                        text: "screen_changed: true\n 1 Cell \"Item \(scrolls)\" [0,80,400,200]",
                        failed: false, screen: nil, stallScreen: "item-\(scrolls)", readApp: "com.example.feed",
                        actionFinishedAt: name == "do" ? Date() : nil,
                        actionFinishedUptime: name == "do" ? ProcessInfo.processInfo.systemUptime : nil
                    )
                },
                readyCue: {},
                storage: storage.storage,
                fastVoiceAudioFactory: {
                    FastVoiceAudio(sessionAdapter: E2EAudioSessionAdapter(), engineAdapter: engine, zeroInputWatchEnabled: false)
                },
                fastVoiceTranscriberFactory: { key, partial, final, error in
                    let recognizer = E2ESystemRecognizer()
                    recognizers.append(recognizer)
                    return FastVoiceTranscriber(apiKey: key, systemRecognizerFactory: { recognizer },
                                                onPartial: partial, onFinal: final, onError: error)
                },
                fastVoiceActionsFactory: { storage, tool, _ in
                    FastVoiceActions(storage: storage, tool: tool, streamTurn: { _, _, _, _ in
                        rounds += 1
                        return AsyncStream { reply in
                            reply.yield(.textDelta("scroll down\n"))
                            reply.yield(.done(.normal))
                            reply.finish()
                        }
                    })
                }
            )
            defer {
                voice.stop()
                pending?.resume()
            }
            _ = await voice.start(microphone: true)
            recognizers.first?.emit("一直往下刷视频", isFinal: true)
            await waitForCondition(timeout: 8) { pending != nil || !voice.isOn }
            XCTAssertEqual(rounds, 16)
            XCTAssertEqual(scrolls, 16)
            let token = try XCTUnwrap(operation)
            XCTAssertFalse(token.isCancelled)
            XCTAssertEqual(recognizers.count, 2)
            if manual {
                voice.stop()
                XCTAssertFalse(engine.running)
                XCTAssertTrue(recognizers.last?.cancelled == true)
            } else {
                let next = try XCTUnwrap(recognizers.last)
                next.emit("打开", isFinal: false)
                XCTAssertTrue(token.isCancelled)
                XCTAssertEqual(photoLaunches, 0)
                next.emit("打开相册", isFinal: true)
                await waitForCondition { photoLaunches == 1 && voice.fastVoiceStatus == .listening }
                XCTAssertTrue(engine.running)
                XCTAssertEqual(voice.fastVoiceStatus, .listening)
            }
            XCTAssertTrue(token.isCancelled)
            pending?.resume()
            pending = nil
            await Task.yield()
            XCTAssertEqual(scrolls, 16)
            XCTAssertEqual(voice.isOn, !manual)
            XCTAssertEqual(photoLaunches, manual ? 0 : 1)
            XCTAssertEqual(rounds, 16)
        }
    }

    @MainActor
    func testFastVoiceStopsOnlyStandaloneRequestsAndKeepsListening() async throws {
        let storage = try IsolatedTestStorage(prefix: "fast-voice-stop")
        defer { try? storage.tearDown() }
        FastVoiceSettings.setEnabled(true, in: storage.storage)
        ModelKeys.choose(.deepseek, model: "deepseek-flash", in: storage.storage)
        try ModelKeys.save("test-deepseek-key", for: .deepseek, storage: storage.storage)

        var recognizers: [E2ESystemRecognizer] = []
        var reads = 0
        var streams: [CancellationToken] = []
        var replies: [AsyncStream<FastVoiceStreamEvent>.Continuation] = []
        let engine = E2EAudioEngineAdapter()
        let voice = VoiceModel(
            clearTap: { _, _, _ in .clear },
            phoneTool: { name, _, _ in
                XCTAssertEqual(name, "look")
                reads += 1
                return ("app: Notes (com.apple.mobilenotes)\n 1 TextField \"\" [10,80,200,40]", false, nil)
            },
            readyCue: {},
            storage: storage.storage,
            fastVoiceAudioFactory: {
                FastVoiceAudio(sessionAdapter: E2EAudioSessionAdapter(), engineAdapter: engine, zeroInputWatchEnabled: false)
            },
            fastVoiceTranscriberFactory: { key, partial, final, error in
                let recognizer = E2ESystemRecognizer()
                recognizers.append(recognizer)
                return FastVoiceTranscriber(apiKey: key, systemRecognizerFactory: { recognizer },
                                            onPartial: partial, onFinal: final, onError: error)
            },
            fastVoiceActionsFactory: { storage, tool, _ in
                FastVoiceActions(storage: storage, tool: tool, streamTurn: { _, _, _, token in
                    streams.append(token)
                    let (stream, reply) = AsyncStream<FastVoiceStreamEvent>.makeStream()
                    replies.append(reply)
                    return stream
                })
            }
        )
        defer {
            voice.stop()
            for reply in replies { reply.finish() }
        }
        _ = await voice.start(microphone: true)
        let cases = [("停一下，打开相册", "停"), ("输入停止", "取消任务"), ("输入「停一下」", "停一下。"), ("写下“停止”", "别刷了")]
        for (index, pair) in cases.enumerated() {
            recognizers.last?.emit(pair.0, isFinal: true)
            await waitForCondition { streams.count == index + 1 && recognizers.count == index * 2 + 2 }
            let token = try XCTUnwrap(streams.last)
            XCTAssertFalse(token.isCancelled, pair.0)
            let current = try XCTUnwrap(recognizers.last)
            current.emit(pair.1, isFinal: false)
            XCTAssertTrue(token.isCancelled, pair.1)
            await Task.yield()
            current.emit(pair.1, isFinal: true)
            await waitForCondition { recognizers.count == index * 2 + 3 }
            XCTAssertEqual(voice.fastVoiceStatus, .listening)
            XCTAssertEqual(reads, index + 1, pair.1)
            XCTAssertEqual(streams.count, index + 1, pair.1)
        }
        XCTAssertTrue(engine.running)
    }

    @MainActor
    func testFastVoiceKeepsNextUtteranceWhileWaitingForAppLaunch() async throws {
        try await checkLaunchAudio(.partial)
    }

    @MainActor
    func testFastVoiceInterruptsOnFinalWithoutPartial() async throws {
        try await checkLaunchAudio(.finalOnly)
    }

    @MainActor
    func testFastVoiceKeepsListeningAfterFailedLaunchAndDiscardsAudioOnRestart() async throws {
        for scenario in [LaunchScenario.failed, .stopAndRestart] {
            try await checkLaunchAudio(scenario)
        }
    }

    private enum LaunchScenario { case partial, finalOnly, failed, stopAndRestart }

    @MainActor
    private func checkLaunchAudio(_ scenario: LaunchScenario) async throws {
        let storage = try IsolatedTestStorage(prefix: "fast-voice-launch-gap")
        defer { try? storage.tearDown() }
        FastVoiceSettings.setEnabled(true, in: storage.storage)
        ModelKeys.choose(.deepseek, model: "deepseek-flash", in: storage.storage)
        try ModelKeys.save("test-deepseek-key", for: .deepseek, storage: storage.storage)

        let engine = E2EAudioEngineAdapter()
        let clock = LockedClock(100)
        var recognizers: [E2ESystemRecognizer] = []
        var launches: [String] = []
        var launchCancellation: PhoneOperationCancellation?
        var receipt: CheckedContinuation<Void, Never>?
        let voice = VoiceModel(
            clearTap: { _, _, _ in .clear },
            phoneTool: { _, _, _ in
                XCTFail("Unexpected standard tool")
                return ("", true, nil)
            },
            fastVoicePhoneToolResult: { name, args, cancellation in
                XCTAssertEqual(name, "do")
                guard let actions = try? JSON.parse(args)["actions"]?.array,
                      let bundle = actions.first?["launch"]?["bundle"]?.string,
                      actions == [["launch": ["bundle": .string(bundle)]]] else {
                    XCTFail("Expected only a launch, got \(args)")
                    return VoicePhoneResult(text: "unexpected action", failed: true, screen: nil)
                }
                launches.append(bundle)
                if launches.count == 1 {
                    launchCancellation = cancellation
                    await withCheckedContinuation { receipt = $0 }
                    if scenario == .failed {
                        return VoicePhoneResult(text: "Launch failed", failed: true, screen: nil)
                    }
                }
                return VoicePhoneResult(text: "did: launch \(bundle)", failed: false, screen: nil, readApp: bundle,
                                        actionFinishedAt: Date(), actionFinishedUptime: clock.read())
            },
            readyCue: {},
            monotonicUptime: { clock.read() },
            storage: storage.storage,
            fastVoiceAudioFactory: {
                FastVoiceAudio(sessionAdapter: E2EAudioSessionAdapter(), engineAdapter: engine, zeroInputWatchEnabled: false)
            },
            fastVoiceTranscriberFactory: { key, partial, final, error in
                let recognizer = E2ESystemRecognizer()
                recognizers.append(recognizer)
                return FastVoiceTranscriber(apiKey: key, systemRecognizerFactory: { recognizer },
                                            onPartial: partial, onFinal: final, onError: error)
            },
            fastVoiceActionsFactory: { storage, tool, _ in
                FastVoiceActions(storage: storage, tool: tool, resolveModel: {
                    XCTFail("Direct launches must skip the model")
                    return nil
                }, streamTurn: { _, _, _, _ in
                    XCTFail("Unexpected model request")
                    return AsyncStream { $0.finish() }
                })
            }
        )
        defer {
            voice.stop()
            receipt?.resume()
        }

        _ = await voice.start(microphone: true)
        let first = try XCTUnwrap(recognizers.first)
        engine.emitPCM?(Data([1, 1]))
        first.emit("打开微信", isFinal: true)
        let prefix = Data([2, 2])
        engine.emitPCM?(prefix)
        await waitForCondition { receipt != nil }
        let cancellation = try XCTUnwrap(launchCancellation)
        clock.now += 3
        let middle = Data([3, 3])
        engine.emitPCM?(middle)
        XCTAssertEqual(launches, ["com.tencent.xin"])
        XCTAssertEqual(first.appendedChunks, [Data([1, 1])])
        await waitForCondition { recognizers.count == 2 }
        guard recognizers.count == 2 else {
            return XCTFail("The next recognizer must start before the first launch returns")
        }
        let second = recognizers[1]
        XCTAssertEqual(second.appendedChunks, [prefix, middle])
        XCTAssertEqual(voice.fastVoiceStatus, .working)
        let oldPCM = engine.emitPCM
        if scenario == .stopAndRestart {
            voice.stop()
            XCTAssertTrue(cancellation.isCancelled)
            _ = await voice.start(microphone: true)
        }
        if scenario == .failed || scenario == .stopAndRestart {
            receipt?.resume()
            receipt = nil
            if scenario == .failed {
                await waitForCondition { voice.fastVoiceStatus == .listening }
                XCTAssertTrue(engine.running)
                XCTAssertFalse(second.cancelled)
                XCTAssertEqual(voice.fastVoiceLiveCaption, AppLocalization.text("Poki couldn’t open the app."))
                second.emit("打开计算器", isFinal: true)
                await waitForCondition { launches.count == 2 && voice.fastVoiceStatus == .listening }
                XCTAssertEqual(launches, ["com.tencent.xin", "com.apple.calculator"])
                XCTAssertNil(voice.fastVoiceLiveCaption)
                return
            }
            XCTAssertTrue(second.cancelled)
            oldPCM?(Data([7, 7]))
            second.emit("打开相册", isFinal: true)
            engine.emitPCM?(Data([4, 4]))
            XCTAssertEqual(recognizers.last?.appendedChunks, [Data([4, 4])])
            XCTAssertEqual(launches, ["com.tencent.xin"])
            return
        }

        first.emit("打开微信", isFinal: true)
        second.emit("  ", isFinal: false)
        second.emit("，。！", isFinal: false)
        XCTAssertFalse(cancellation.isCancelled)
        if scenario == .partial {
            second.emit("打开", isFinal: false)
            XCTAssertTrue(cancellation.isCancelled)
            second.emit("打开", isFinal: false)
            XCTAssertEqual(voice.fastVoiceLiveCaption, "打开")
            XCTAssertEqual(voice.fastVoiceStatus, .listening)
            XCTAssertEqual(launches, ["com.tencent.xin"])
        }
        second.emit("打开相册", isFinal: true)
        XCTAssertTrue(cancellation.isCancelled)
        second.emit("打开相册", isFinal: true)
        await waitForCondition { recognizers.count == 3 && voice.fastVoiceStatus == .listening }
        receipt?.resume()
        receipt = nil
        await Task.yield()
        XCTAssertEqual(launches, ["com.tencent.xin", "com.apple.mobileslideshow"])
        XCTAssertEqual(recognizers.count, 3)
        XCTAssertEqual(recognizers.last?.appendedChunks, [])
        XCTAssertEqual(voice.fastVoiceStatus, .listening)
    }

    @MainActor
    func testFailedInputEndsOnlyTheUtteranceAndTheNextCommandRunsOnce() async throws {
        let storage = try IsolatedTestStorage(prefix: "fast-voice-input-failure")
        defer { try? storage.tearDown() }
        FastVoiceSettings.setEnabled(true, in: storage.storage)
        ModelKeys.choose(.deepseek, model: "deepseek-flash", in: storage.storage)
        try ModelKeys.save("test-deepseek-key", for: .deepseek, storage: storage.storage)
        let engine = E2EAudioEngineAdapter()
        let session = E2EAudioSessionAdapter()
        var recognizers: [E2ESystemRecognizer] = []
        var inputs: [JSON] = []
        var modelCalls = 0
        let voice = VoiceModel(
            clearTap: { _, _, _ in .clear },
            phoneTool: { _, _, _ in ("", true, nil) },
            fastVoicePhoneToolResult: { name, args, _ in
                if name == "look" {
                    return VoicePhoneResult(text: "app: Example\n 2 Other \"Editor\" [50,704,302,40]",
                                            failed: false, screen: nil, readApp: "com.example")
                }
                guard let action = try? JSON.parse(args)["actions"]?.array?.first else {
                    XCTFail(args)
                    return VoicePhoneResult(text: "Invalid action", failed: true, screen: nil)
                }
                inputs.append(action)
                if action["type"] != nil {
                    return VoicePhoneResult(text: "not_sent: target_changed", failed: true, screen: nil,
                                            actionFinishedAt: Date())
                }
                let launch = action["launch"] != nil
                return VoicePhoneResult(text: launch ? "did: launch com.apple.calculator" : "stream_step: same_screen_dispatched",
                                        failed: false, screen: nil, readApp: launch ? "com.apple.calculator" : "com.example",
                                        actionFinishedAt: Date(), actionFinishedUptime: ProcessInfo.processInfo.systemUptime)
            },
            readyCue: {},
            storage: storage.storage,
            fastVoiceAudioFactory: {
                FastVoiceAudio(sessionAdapter: session, engineAdapter: engine, zeroInputWatchEnabled: false)
            },
            fastVoiceTranscriberFactory: { key, partial, final, error in
                let recognizer = E2ESystemRecognizer()
                recognizers.append(recognizer)
                return FastVoiceTranscriber(apiKey: key, systemRecognizerFactory: { recognizer },
                                            onPartial: partial, onFinal: final, onError: error)
            },
            fastVoiceActionsFactory: { storage, tool, _ in
                FastVoiceActions(storage: storage, tool: tool, streamTurn: { _, _, _, _ in
                    modelCalls += 1
                    guard modelCalls == 1 else { throw CancellationError() }
                    return AsyncStream { reply in
                        reply.yield(.textDelta("tap 2\ntype \"Sample\" ref 2\ntap @\"Send\"\ndone\n"))
                        reply.yield(.done(.normal))
                        reply.finish()
                    }
                })
            }
        )
        defer { voice.stop() }
        _ = await voice.start(microphone: true)
        let first = try XCTUnwrap(recognizers.first)
        first.emit("发送 Sample", isFinal: true)
        await waitForCondition { recognizers.count == 2 && voice.fastVoiceStatus == .listening }
        XCTAssertTrue(voice.isOn && engine.running)
        XCTAssertEqual(voice.fastVoiceLiveCaption, AppLocalization.text("Poki couldn’t enter text."))
        let next = try XCTUnwrap(recognizers.dropFirst().first)
        next.emit("打开计算器", isFinal: true)
        await waitForCondition { inputs.count == 3 && voice.fastVoiceStatus == .listening }
        XCTAssertEqual(inputs, [["tap": 2], ["type": "Sample", "ref": 2], ["launch": ["bundle": "com.apple.calculator"]]])
        XCTAssertEqual(modelCalls, 1)
        XCTAssertEqual(session.configureCount, 1)
        XCTAssertNil(voice.fastVoiceLiveCaption)
        XCTAssertTrue(voice.isOn && engine.running)
        voice.stop()
        XCTAssertFalse(voice.isOn)
        XCTAssertFalse(engine.running)
    }

    @MainActor
    func testFastVoiceContinuousListeningOpensCalculatorThenExecutesSecondUtteranceWithoutReWakingOrReplayingTurnOne() async throws {
        let storage = try IsolatedTestStorage(prefix: "fast-voice-continuous-calc")
        defer { try? storage.tearDown() }

        FastVoiceSettings.setEnabled(true, in: storage.storage)
        ModelKeys.choose(.deepseek, model: "deepseek-flash", in: storage.storage)
        try ModelKeys.save("test-deepseek-key", for: .deepseek, storage: storage.storage)

        let activity = ActivityController()
        activity.canStart = { false }
        let sessionAdapter = E2EAudioSessionAdapter()
        let engineAdapter = E2EAudioEngineAdapter()
        var recognizers: [E2ESystemRecognizer] = []
        var micHoldTransitions: [Bool] = []
        var toolCalls: [(name: String, args: String)] = []
        var streamGoals: [String] = []
        let uptime = LockedClock(200)

        let stubModel = PiSwiftAI.Model(
            id: "deepseek-flash",
            name: "DeepSeek V4.1 Flash",
            api: .openAICompletions,
            provider: "deepseek",
            baseUrl: "https://example.invalid/v1",
            reasoning: false,
            input: [.text],
            cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
            contextWindow: 128_000,
            maxTokens: 4096
        )
        // iPhone 16 Pro Calculator keypad, with eN references rendered as numbered look rows.
        let calculatorScreen = """
            app: Calculator (com.apple.calculator)
             6 Key "删除" [16,348,87,86]
             7 Key "全部清除" [111,348,87,86]
             8 Key "百分比" [205,348,87,86]
             9 Key "除" [300,348,87,86]
             10 Key "7" [16,442,87,86]
             11 Key "8" [111,442,87,86]
             12 Key "9" [205,442,87,86]
             13 Key "乘" [300,442,87,86]
             14 Key "4" [16,537,87,86]
             15 Key "5" [111,537,87,86]
             16 Key "6" [205,537,87,86]
             17 Key "减" [300,537,87,86]
             18 Key "1" [16,631,87,86]
             19 Key "2" [111,631,87,86]
             20 Key "3" [205,631,87,86]
             21 Key "加" [300,631,87,86]
             22 Key "更改正负号" [16,726,87,86]
             23 Key "0" [111,726,87,86]
             24 Key "点" [205,726,87,86]
             25 Key "等于" [300,726,87,86]
            """

        let voice = VoiceModel(
            clearTap: { _, _, _ in .clear },
            phoneTool: { _, _, _ in ("ok", false, nil) },
            fastVoicePhoneToolResult: { name, args, _ in
                toolCalls.append((name, args))
                uptime.now += 0.08
                if name == "look" {
                    return VoicePhoneResult(text: calculatorScreen, failed: false, screen: nil, readApp: "com.apple.calculator")
                }
                if args.contains("com.apple.calculator") {
                    return VoicePhoneResult(
                        text: "app: Calculator (com.apple.calculator)\ndid: launch com.apple.calculator (sent, 80 ms)",
                        failed: false,
                        screen: nil,
                        readApp: "com.apple.calculator",
                        actionFinishedAt: Date(),
                        actionFinishedUptime: uptime.read()
                    )
                }
                return VoicePhoneResult(
                    text: "app: Calculator (com.apple.calculator)\ndid: tap\nstream_step: same_screen_dispatched",
                    failed: false,
                    screen: nil,
                    readApp: "com.apple.calculator",
                    actionFinishedAt: Date(),
                    actionFinishedUptime: uptime.read()
                )
            },
            holdMicrophone: { micHoldTransitions.append($0) },
            readyCue: {},
            monotonicUptime: { uptime.read() },
            storage: storage.storage,
            fastVoiceAudioFactory: {
                FastVoiceAudio(
                    sessionAdapter: sessionAdapter,
                    engineAdapter: engineAdapter,
                    zeroInputWatchEnabled: true
                )
            },
            fastVoiceTranscriberFactory: { apiKey, onPartial, onFinal, onError in
                let recognizer = E2ESystemRecognizer()
                recognizers.append(recognizer)
                return FastVoiceTranscriber(
                    apiKey: apiKey,
                    systemRecognizerFactory: { recognizer },
                    onPartial: onPartial,
                    onFinal: onFinal,
                    onError: onError
                )
            },
            fastVoiceActionsFactory: { storage, tool, openLink in
                FastVoiceActions(
                    storage: storage,
                    tool: tool,
                    openLink: openLink,
                    resolveModel: {
                        FastVoiceModelSelection(provider: .deepseek, model: stubModel, thinkingLevel: .off, apiReasoning: nil)
                    },
                    streamTurn: { _, _, messages, _ in
                        if let last = messages.last, case .user(let user) = last, case .text(let text) = user.content {
                            streamGoals.append(text)
                        }
                        return AsyncStream { continuation in
                            for key in ["5", "乘", "5", "等于"] {
                                continuation.yield(.textDelta("tap @\"\(key)\"\n"))
                            }
                            continuation.yield(.textDelta("done\n"))
                            continuation.yield(.done(.normal))
                            continuation.finish()
                        }
                    }
                )
            }
        )

        let livePCM1 = Data([0x20, 0x05, 0x20, 0x05])
        engineAdapter.onStart = { [weak engineAdapter] in
            Task { @MainActor in
                engineAdapter?.emitPCM?(livePCM1)
            }
        }

        let talk = TalkActivity(voice: voice, activity: activity, deviceName: { "iPhone" }, keepsActivity: { false })
        defer { voice.stop(); activity.end() }

        let outcome = await talk.startHere()
        XCTAssertEqual(outcome, .started)
        XCTAssertEqual(recognizers.count, 1)
        XCTAssertTrue(voice.isOn)
        XCTAssertTrue(voice.needsRecordingActivity)
        XCTAssertTrue(sessionAdapter.active)
        XCTAssertTrue(engineAdapter.running)
        XCTAssertEqual(micHoldTransitions, [true])
        XCTAssertEqual(recognizers[0].appendedChunks, [livePCM1])

        // Turn 1: open Calculator via direct fast path -> must stay in continuous listening standby.
        recognizers[0].emit("打开计算器", isFinal: true)
        await waitForCondition {
            toolCalls.count == 1 && recognizers.count == 2 && voice.fastVoiceStatus == .listening && activity.state.voice == .listening
        }

        XCTAssertTrue(voice.isOn)
        XCTAssertTrue(voice.isFastVoiceActive)
        XCTAssertEqual(voice.phase, .listening)
        XCTAssertTrue(voice.needsRecordingActivity)
        XCTAssertTrue(activity.isRunning)
        XCTAssertEqual(activity.state.voice, .listening)
        XCTAssertTrue(sessionAdapter.active)
        XCTAssertTrue(engineAdapter.running)
        XCTAssertEqual(sessionAdapter.deactivateCount, 0)
        XCTAssertEqual(micHoldTransitions, [true])
        XCTAssertTrue(recognizers[0].cancelled)
        XCTAssertFalse(recognizers[1].cancelled)
        XCTAssertEqual(toolCalls.count, 1)
        XCTAssertTrue(toolCalls[0].args.contains(#""bundle":"com.apple.calculator""#))

        // Late duplicate final and late error from Turn 1's retired recognizer must never replay Turn 1 or stop the session.
        recognizers[0].emit("打开计算器", isFinal: true)
        recognizers[0].emitError(URLError(.networkConnectionLost))
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(toolCalls.count, 1, "Retired Turn 1 recognizer must never replay the old utterance")
        XCTAssertTrue(voice.isOn)
        XCTAssertEqual(voice.fastVoiceStatus, .listening)

        // Fresh audio flows into Turn 2's active recognizer, never back into Turn 1's retired recognizer.
        let livePCM2 = Data([0x40, 0x06, 0x40, 0x06])
        engineAdapter.emitPCM?(livePCM2)
        XCTAssertEqual(recognizers[0].appendedChunks, [livePCM1])
        XCTAssertEqual(recognizers[1].appendedChunks, [livePCM2])

        // Turn 2: inside Calculator, speak directly without re-waking Poki.
        recognizers[1].emit("算五", isFinal: false)
        await waitForCondition { toolCalls.contains(where: { $0.name == "look" }) }
        recognizers[1].emit("算五乘五", isFinal: true)
        await waitForCondition {
            toolCalls.filter { $0.name == "do" }.count == 5 && recognizers.count == 3 && voice.fastVoiceStatus == .listening
        }

        let launchCalls = toolCalls.filter { $0.name == "do" && $0.args.contains("com.apple.calculator") }
        let tapCalls = toolCalls.filter { $0.name == "do" && $0.args.contains(#""tap""#) }
        XCTAssertEqual(launchCalls.count, 1, "Turn 1's launch must execute only once and never replay on Turn 2")
        XCTAssertEqual(tapCalls.count, 4, "Turn 2 must tap 5, ×, 5, = on Calculator")
        let tapBatches = try tapCalls.map { call in
            let payload = try JSON.parse(call.args)
            return try XCTUnwrap(payload["actions"]?.array)
        }
        XCTAssertEqual(tapBatches, [[["tap": 15]], [["tap": 13]], [["tap": 15]], [["tap": 25]]],
                       "Dispatch exactly one captured key per step: 5, multiply, 5, equals")
        XCTAssertEqual(streamGoals.count, 1)
        XCTAssertTrue(streamGoals[0].contains("算五乘五"))
        XCTAssertTrue(voice.isOn)
        XCTAssertTrue(sessionAdapter.active)
        XCTAssertTrue(recognizers[1].cancelled)
        XCTAssertFalse(recognizers[2].cancelled)

        // Manual one-tap stop immediately halts transcription, releases mic, and ends the idle Live Activity.
        voice.stop()
        XCTAssertFalse(voice.isOn)
        XCTAssertFalse(voice.isFastVoiceActive)
        XCTAssertEqual(voice.phase, .off)
        XCTAssertFalse(sessionAdapter.active)
        XCTAssertFalse(engineAdapter.running)
        XCTAssertEqual(sessionAdapter.deactivateCount, 1)
        XCTAssertEqual(micHoldTransitions, [true, false])
        XCTAssertTrue(recognizers[2].cancelled)
        await waitForCondition { !activity.isRunning && activity.state.voice == nil }
        XCTAssertFalse(activity.isRunning)
        XCTAssertNil(activity.state.voice)
        withExtendedLifetime(talk) {}

        // Late callback after manual stop must do nothing.
        recognizers[2].emit("打开设置", isFinal: true)
        await Task.yield()
        XCTAssertEqual(toolCalls.filter { $0.name == "do" }.count, 5)
        XCTAssertFalse(voice.isOn)
    }

    @MainActor
    func testFastVoiceContinuousListeningWeChatFileTransferAssistantSecondTurnAndManualStopCancelsMidAction() async throws {
        let storage = try IsolatedTestStorage(prefix: "fast-voice-continuous-wechat-fta")
        defer {
            FastVoiceTranscriptionStore.removeAPIKey(for: .soniox, storage: storage.storage)
            try? storage.tearDown()
        }

        FastVoiceSettings.setEnabled(true, in: storage.storage)
        FastVoiceTranscriptionStore.setSelectedProvider(.soniox, in: storage.storage)
        try FastVoiceTranscriptionStore.saveAPIKey("test-soniox-fta-key", for: .soniox, storage: storage.storage)
        ModelKeys.choose(.deepseek, model: "deepseek-flash", in: storage.storage)
        try ModelKeys.save("test-deepseek-key", for: .deepseek, storage: storage.storage)

        let activity = ActivityController()
        activity.canStart = { false }
        let sessionAdapter = E2EAudioSessionAdapter()
        let engineAdapter = E2EAudioEngineAdapter()
        var sonioxTransports: [E2ESonioxTransport] = []
        let registry = FastVoiceTranscriptionRegistry.makeDefault(
            sonioxWebSocketFactory: {
                let transport = E2ESonioxTransport()
                sonioxTransports.append(transport)
                return transport
            }
        )

        let stubModel = PiSwiftAI.Model(
            id: "deepseek-flash",
            name: "DeepSeek V4.1 Flash",
            api: .openAICompletions,
            provider: "deepseek",
            baseUrl: "https://example.invalid/v1",
            reasoning: false,
            input: [.text],
            cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
            contextWindow: 128_000,
            maxTokens: 4096
        )
        let weChatList = """
            app: WeChat (com.tencent.xin)
             10 Cell "文件传输助手" [10,190,340,60]
            """
        func conversation(_ draft: String? = nil) -> String {
            let field = draft.map { "消息 = \($0)" } ?? "消息"
            return """
                app: WeChat (com.tencent.xin)
                 1 NavigationBar "文件传输助手" [0,20,390,44]
                 11 TextField "\(field)" [20,740,260,40] (input field)
                 \(draft == nil ? 12 : 22) Button "发送" [300,740,70,40]
                """
        }
        var modelCalls = 0
        var screen = weChatList

        var toolCalls: [(name: String, args: String)] = []
        var shouldHoldNextDo = false
        var activeStream: CancellationToken?
        var heldDoGate: CheckedContinuation<VoicePhoneResult, Never>?
        var heldDoCancellation: PhoneOperationCancellation?
        let uptime = LockedClock(300)
        let launchPCM = Data([0x10, 0x02])

        let voice = VoiceModel(
            clearTap: { _, _, _ in .clear },
            phoneTool: { _, _, _ in ("ok", false, nil) },
            fastVoicePhoneToolResult: { name, args, cancellation in
                toolCalls.append((name, args))
                uptime.now += 0.05
                if name == "look" {
                    return VoicePhoneResult(text: screen, failed: false, screen: nil, readApp: "com.tencent.xin")
                }
                if shouldHoldNextDo {
                    heldDoCancellation = cancellation
                    return await withCheckedContinuation { cont in
                        heldDoGate = cont
                    }
                }
                if args.contains("com.tencent.xin") {
                    engineAdapter.emitPCM?(launchPCM)
                    return VoicePhoneResult(
                        text: "app: WeChat (com.tencent.xin)\ndid: launch com.tencent.xin (sent, 50 ms)",
                        failed: false,
                        screen: nil,
                        readApp: "com.tencent.xin",
                        actionFinishedAt: Date(),
                        actionFinishedUptime: uptime.read()
                    )
                }
                let action = try? JSON.parse(args)["actions"]?.array?.first
                if action?["tap"]?.int == 10 {
                    screen = conversation()
                } else if let text = action?["type"]?.text {
                    screen = conversation(text)
                } else if action?["tap"]?.int == 22 {
                    screen = conversation() + "\n 23 StaticText \"测试消息\" [20,650,120,40]"
                } else {
                    XCTFail("Unexpected or stale action in File Transfer Assistant")
                }
                return VoicePhoneResult(
                    text: screen,
                    failed: false,
                    screen: nil,
                    readApp: "com.tencent.xin",
                    actionFinishedAt: Date(),
                    actionFinishedUptime: uptime.read()
                )
            },
            readyCue: {},
            monotonicUptime: { uptime.read() },
            storage: storage.storage,
            fastVoiceAudioFactory: {
                FastVoiceAudio(
                    sessionAdapter: sessionAdapter,
                    engineAdapter: engineAdapter,
                    zeroInputWatchEnabled: false
                )
            },
            fastVoiceTranscriptionRegistry: registry,
            fastVoiceActionsFactory: { storage, tool, openLink in
                FastVoiceActions(
                    storage: storage,
                    tool: tool,
                    openLink: openLink,
                    resolveModel: {
                        FastVoiceModelSelection(provider: .deepseek, model: stubModel, thinkingLevel: .off, apiReasoning: nil)
                    },
                    streamTurn: { _, _, _, token in
                        modelCalls += 1
                        activeStream = token
                        return AsyncStream { continuation in
                            if shouldHoldNextDo {
                                continuation.yield(.textDelta("type \"再发一条\" ref 11\nkey return\n"))
                            } else {
                                continuation.yield(.textDelta("tap 10\n"))
                                continuation.yield(.textDelta("type \"测试消息\" ref 11\n"))
                                continuation.yield(.textDelta("tap @\"发送\"\n"))
                            }
                            continuation.yield(.textDelta("done\n"))
                            continuation.yield(.done(.normal))
                            continuation.finish()
                        }
                    }
                )
            }
        )

        let talk = TalkActivity(voice: voice, activity: activity, deviceName: { "iPhone" }, keepsActivity: { false })
        defer { voice.stop(); activity.end() }

        let started = await voice.start(microphone: true)
        XCTAssertNotNil(started)
        XCTAssertEqual(sonioxTransports.count, 1)

        // Turn 1: open WeChat, stay listening continuously, close Turn 1 Soniox socket and open Turn 2 socket.
        let firstTransport = try XCTUnwrap(sonioxTransports.first)
        let firstPCM = Data(repeating: 1, count: 3_200)
        let trailingPCM = Data(repeating: 2, count: 3_200)
        engineAdapter.emitPCM?(firstPCM + trailingPCM)
        let deadline = ContinuousClock.now + .seconds(2)
        while firstTransport.sentBinaries.isEmpty, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertEqual(firstTransport.sentBinaries, [firstPCM + trailingPCM])
        firstTransport.push(#"{"tokens":[{"text":"打开微信","end_ms":90,"is_final":true},{"text":"<end>","is_final":true},{"text":"进","start_ms":100,"is_final":false}]}"#)
        await waitForCondition {
            toolCalls.count == 1 && sonioxTransports.count == 2 && voice.fastVoiceStatus == .listening
        }
        guard sonioxTransports.count == 2, toolCalls.count == 1 else {
            return XCTFail("Expected one launch and a second listening connection, got \(voice.phase)")
        }
        XCTAssertTrue(sonioxTransports[0].closed)
        XCTAssertFalse(sonioxTransports[1].closed)
        XCTAssertTrue(toolCalls[0].args.contains(#""bundle":"com.tencent.xin""#))
        XCTAssertTrue(sessionAdapter.active)

        // Duplicate late frame on Turn 1's retired Soniox socket must never re-launch WeChat.
        sonioxTransports[0].push(#"{"tokens":[{"text":"打开微信","is_final":true},{"text":"<end>","is_final":true}]}"#)
        await Task.yield()
        XCTAssertEqual(toolCalls.count, 1)

        // PCM captured in standby reaches Turn 2's Soniox socket.
        let standbyPCM = Data([0x12, 0x04, 0x12, 0x04])
        engineAdapter.emitPCM?(standbyPCM)
        let secondPCM = trailingPCM + launchPCM + standbyPCM
        await waitForCondition { sonioxTransports[1].sentBinaries.reduce(Data(), +).count >= secondPCM.count }
        XCTAssertEqual(sonioxTransports[1].sentBinaries.reduce(Data(), +), secondPCM)

        // Turn 2: strictly inside WeChat File Transfer Assistant ("文件传输助手"), without re-waking Poki.
        sonioxTransports[1].push(#"{"tokens":[{"text":"进入文件传输助手发测试消息","is_final":true},{"text":"<end>","is_final":true}]}"#)
        await waitForCondition {
            toolCalls.filter { $0.name == "do" }.count == 4 && sonioxTransports.count == 3 && voice.fastVoiceStatus == .listening
        }
        guard sonioxTransports.count == 3 else {
            return XCTFail("Expected a third listening connection after sending, got \(voice.phase)")
        }
        let launchWeChatCalls = toolCalls.filter { $0.name == "do" && $0.args.contains("com.tencent.xin") }
        XCTAssertEqual(launchWeChatCalls.count, 1, "WeChat launch from Turn 1 must not replay on Turn 2")
        XCTAssertTrue(toolCalls.contains { $0.name == "do" && $0.args.contains("测试消息") })
        let sent = try toolCalls.filter { $0.name == "do" }.dropFirst().flatMap { call in
            try XCTUnwrap(JSON.parse(call.args)["actions"]?.array)
        }
        XCTAssertEqual(modelCalls, 1)
        XCTAssertEqual(sent, [["tap": 10], ["type": "测试消息", "ref": 11], ["tap": 22]])
        XCTAssertTrue(sonioxTransports[1].closed)
        XCTAssertFalse(sonioxTransports[2].closed)
        XCTAssertTrue(voice.isOn)
        XCTAssertTrue(sessionAdapter.active)

        shouldHoldNextDo = true
        let typeAgain = #"{"tokens":[{"text":"在文件传输助手再发一条","is_final":true},{"text":"<end>","is_final":true}]}"#
        sonioxTransports[2].push(typeAgain)
        await waitForCondition { heldDoGate != nil && sonioxTransports.count == 4 }
        let typingGate = try XCTUnwrap(heldDoGate)
        let typingCancel = try XCTUnwrap(heldDoCancellation)
        let typingStream = try XCTUnwrap(activeStream)
        XCTAssertTrue(toolCalls.last?.args.contains(#""type":"再发一条""#) == true)
        XCTAssertFalse(typingCancel.isCancelled)
        let beforeStop = toolCalls.count
        let fourth = try XCTUnwrap(sonioxTransports.last)
        fourth.push(#"{"tokens":[{"text":"停","is_final":false}]}"#)
        await waitForCondition { typingCancel.isCancelled && typingStream.isCancelled }
        XCTAssertEqual(toolCalls.count, beforeStop)
        fourth.push(#"{"tokens":[{"text":"停一下","is_final":true},{"text":"<end>","is_final":true}]}"#)
        await waitForCondition { sonioxTransports.count == 5 && voice.fastVoiceStatus == .listening }
        XCTAssertEqual(toolCalls.count, beforeStop)
        heldDoGate = nil
        sonioxTransports.last?.push(typeAgain)
        await waitForCondition { heldDoGate != nil && sonioxTransports.count == 6 }
        let suspendedGate = try XCTUnwrap(heldDoGate)
        let opCancel = try XCTUnwrap(heldDoCancellation)
        typingGate.resume(returning: VoicePhoneResult(text: "did: type", failed: false, screen: nil, readApp: "com.tencent.xin"))
        await Task.yield()
        XCTAssertFalse(opCancel.isCancelled)
        XCTAssertEqual(voice.fastVoiceStatus, .typing)
        XCTAssertFalse(toolCalls.contains { $0.args.contains(#""key":"return""#) })

        voice.stop()
        XCTAssertTrue(opCancel.isCancelled, "Manual stop must cancel in-flight File Transfer Assistant action")
        XCTAssertFalse(voice.isOn)
        XCTAssertFalse(sessionAdapter.active)
        XCTAssertFalse(engineAdapter.running)
        await waitForCondition { !activity.isRunning && activity.state.voice == nil }
        withExtendedLifetime(talk) {}

        // Completing the cancelled tool later must never revive standby listening or reclaim the mic.
        heldDoGate = nil
        suspendedGate.resume(returning: VoicePhoneResult(text: "cancelled: voice session stopped", failed: true, screen: nil))
        await Task.yield()
        await Task.yield()
        XCTAssertFalse(voice.isOn)
        XCTAssertFalse(sessionAdapter.active)
        XCTAssertEqual(sonioxTransports.count, 6)
        XCTAssertTrue(sonioxTransports.allSatisfy(\.closed))
    }

    @MainActor
    func testSwitchToStandardVoiceYieldsMicAndLetsFastActionFinish() async throws {
        try await checkFastActionAudioYield(switchMode: true)
    }

    @MainActor
    private func checkFastActionAudioYield(switchMode: Bool) async throws {
        do {
            let storage = try IsolatedTestStorage(prefix: "fast-voice-media-working")
            defer { try? storage.tearDown() }
            FastVoiceSettings.setEnabled(true, in: storage.storage)
            ModelKeys.choose(.deepseek, model: "deepseek-flash", in: storage.storage)
            try ModelKeys.save("test-deepseek-key", for: .deepseek, storage: storage.storage)

            let center = NotificationCenter()
            let sessionAdapter = E2EAudioSessionAdapter()
            let engineAdapter = E2EAudioEngineAdapter()
            let recognizer = E2ESystemRecognizer()
            var micHoldTransitions: [Bool] = []
            var heldDoGate: CheckedContinuation<VoicePhoneResult, Never>?
            var heldDoCancel: PhoneOperationCancellation?

            let voice = VoiceModel(
                clearTap: { _, _, _ in .clear },
                phoneTool: { _, _, _ in ("ok", false, nil) },
                fastVoicePhoneToolResult: { _, _, cancellation in
                    heldDoCancel = cancellation
                    return await withCheckedContinuation { cont in
                        heldDoGate = cont
                    }
                },
                holdMicrophone: { micHoldTransitions.append($0) },
                readyCue: {},
                storage: storage.storage,
                fastVoiceAudioFactory: {
                    FastVoiceAudio(
                        sessionAdapter: sessionAdapter,
                        engineAdapter: engineAdapter,
                        notificationCenter: center,
                        zeroInputWatchEnabled: switchMode,
                        foregroundRoute: { nil },
                        isInputMuted: { false }
                    )
                },
                fastVoiceTranscriberFactory: { apiKey, onPartial, onFinal, onError in
                    FastVoiceTranscriber(
                        apiKey: apiKey,
                        systemRecognizerFactory: { recognizer },
                        onPartial: onPartial,
                        onFinal: onFinal,
                        onError: onError
                    )
                }
            )

            let startup = Task { @MainActor in await voice.start(microphone: true) }
            defer { startup.cancel(); voice.stop() }
            if switchMode {
                // Deliver the final transcript while startup still waits for the first live PCM.
                await waitForCondition { voice.fastVoiceStatus == .listening }
            } else {
                let started = await startup.value
                XCTAssertNotNil(started)
            }
            recognizer.emit("打开计算器", isFinal: true)
            await waitForCondition { heldDoGate != nil && voice.fastVoiceStatus == .working }
            let gate = try XCTUnwrap(heldDoGate)
            let opCancel = try XCTUnwrap(heldDoCancel)
            XCTAssertTrue(sessionAdapter.active)
            XCTAssertEqual(sessionAdapter.configureCount, 1)

            if switchMode {
                voice.selectMode(fast: false)
                XCTAssertFalse(voice.fastVoiceEnabled)
                XCTAssertFalse(engineAdapter.running)
                if !engineAdapter.running {
                    let ended = await startup.value
                    XCTAssertNil(ended)
                }
            } else {
                let capture = VoiceLogCapture("fast-media-working")
                sessionAdapter.sessionState = VoiceAudioSessionPolicy.SessionAudioState(
                    isOtherAudioPlaying: true,
                    secondaryAudioShouldBeSilencedHint: false
                )
                center.post(
                    name: AVAudioSession.interruptionNotification,
                    object: nil,
                    userInfo: [
                        AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue,
                        AVAudioSessionInterruptionReasonKey: AVAudioSession.InterruptionReason.default.rawValue,
                    ]
                )
                await waitForCondition { !sessionAdapter.active && !engineAdapter.running }

                let audioLogs = capture.lines().filter { $0.contains("fast voice audio ") }
                XCTAssertTrue(
                    audioLogs.contains { $0.contains("event=interruption_began") && $0.contains("action=yield_mic_keep_turn") },
                    "Expected sanitized interruption_began yield_mic_keep_turn log, got: \(audioLogs)"
                )
            }

            XCTAssertTrue(voice.isOn, "Mid-action audio yield must not tear down the active turn")
            XCTAssertFalse(sessionAdapter.active)
            XCTAssertFalse(engineAdapter.running)
            XCTAssertFalse(opCancel.isCancelled, "Mid-action audio yield must never cancel the running action")
            XCTAssertEqual(micHoldTransitions, [true, false])

            // Finishing the in-flight action ends the session cleanly and posting interruption.ended(.shouldResume)
            // must NEVER reclaim the mic.
            heldDoGate = nil
            gate.resume(returning: VoicePhoneResult(text: "app: Calculator\ndid: launch", failed: false, screen: nil, readApp: "com.apple.calculator"))
            await waitForCondition { !voice.isOn }
            sessionAdapter.sessionState = .idle
            center.post(
                name: AVAudioSession.interruptionNotification,
                object: nil,
                userInfo: [
                    AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                    AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue,
                ]
            )
            await Task.yield()
            await Task.yield()
            XCTAssertFalse(voice.isOn)
            XCTAssertFalse(sessionAdapter.active)
            XCTAssertEqual(sessionAdapter.configureCount, 1, "Yielding audio must never reclaim the microphone")
        }
    }

    @MainActor
    func testFastVoiceExternalMediaInterruptionDuringWorkingAndStandbyYieldsWithoutReclaiming() async throws {
        try await checkFastActionAudioYield(switchMode: false)

        // Case B: external media interrupts during continuous Turn 2 standby -> yields mic, cancels Turn 2 recognizer, never reclaims.
        do {
            let storage = try IsolatedTestStorage(prefix: "fast-voice-media-standby")
            defer { try? storage.tearDown() }
            FastVoiceSettings.setEnabled(true, in: storage.storage)
            ModelKeys.choose(.deepseek, model: "deepseek-flash", in: storage.storage)
            try ModelKeys.save("test-deepseek-key", for: .deepseek, storage: storage.storage)

            let center = NotificationCenter()
            let sessionAdapter = E2EAudioSessionAdapter()
            let engineAdapter = E2EAudioEngineAdapter()
            var recognizers: [E2ESystemRecognizer] = []

            let voice = VoiceModel(
                clearTap: { _, _, _ in .clear },
                phoneTool: { _, _, _ in ("ok", false, nil) },
                fastVoicePhoneToolResult: { _, _, _ in
                    VoicePhoneResult(
                        text: "app: Calculator (com.apple.calculator)\ndid: launch com.apple.calculator",
                        failed: false,
                        screen: nil,
                        readApp: "com.apple.calculator",
                        actionFinishedAt: Date(),
                        actionFinishedUptime: 10.1
                    )
                },
                readyCue: {},
                storage: storage.storage,
                fastVoiceAudioFactory: {
                    FastVoiceAudio(
                        sessionAdapter: sessionAdapter,
                        engineAdapter: engineAdapter,
                        notificationCenter: center,
                        zeroInputWatchEnabled: false
                    )
                },
                fastVoiceTranscriberFactory: { apiKey, onPartial, onFinal, onError in
                    let recognizer = E2ESystemRecognizer()
                    recognizers.append(recognizer)
                    return FastVoiceTranscriber(
                        apiKey: apiKey,
                        systemRecognizerFactory: { recognizer },
                        onPartial: onPartial,
                        onFinal: onFinal,
                        onError: onError
                    )
                }
            )

            _ = await voice.start(microphone: true)
            recognizers[0].emit("打开计算器", isFinal: true)
            await waitForCondition { recognizers.count == 2 && voice.fastVoiceStatus == .listening }
            XCTAssertTrue(sessionAdapter.active)
            XCTAssertFalse(recognizers[1].cancelled)

            center.post(
                name: AVAudioSession.silenceSecondaryAudioHintNotification,
                object: nil,
                userInfo: [
                    AVAudioSessionSilenceSecondaryAudioHintTypeKey:
                        AVAudioSession.SilenceSecondaryAudioHintType.begin.rawValue,
                ]
            )
            await waitForCondition { !voice.isOn }

            XCTAssertFalse(voice.isOn)
            XCTAssertFalse(sessionAdapter.active)
            XCTAssertTrue(recognizers[1].cancelled)

            // Secondary audio hint .end must never reclaim the microphone.
            center.post(
                name: AVAudioSession.silenceSecondaryAudioHintNotification,
                object: nil,
                userInfo: [
                    AVAudioSessionSilenceSecondaryAudioHintTypeKey:
                        AVAudioSession.SilenceSecondaryAudioHintType.end.rawValue,
                ]
            )
            await Task.yield()
            await Task.yield()
            XCTAssertFalse(voice.isOn)
            XCTAssertFalse(sessionAdapter.active)
            XCTAssertEqual(sessionAdapter.configureCount, 1)
        }
    }

    @MainActor
    func testFastVoiceManualStopDuringStandbyReconnectCancelsPendingTranscriberAndBlocksLateStart() async throws {
        let storage = try IsolatedTestStorage(prefix: "fast-voice-stop-during-reconnect")
        defer { try? storage.tearDown() }

        FastVoiceSettings.setEnabled(true, in: storage.storage)
        ModelKeys.choose(.deepseek, model: "deepseek-flash", in: storage.storage)
        try ModelKeys.save("test-deepseek-key", for: .deepseek, storage: storage.storage)

        let session1Audio = E2EAudioSessionAdapter()
        let session2Audio = E2EAudioSessionAdapter()
        var audioIndex = 0
        var recognizers: [E2ESystemRecognizer] = []

        let voice = VoiceModel(
            clearTap: { _, _, _ in .clear },
            phoneTool: { _, _, _ in ("ok", false, nil) },
            fastVoicePhoneToolResult: { _, _, _ in
                VoicePhoneResult(
                    text: "app: Calculator (com.apple.calculator)\ndid: launch com.apple.calculator",
                    failed: false,
                    screen: nil,
                    readApp: "com.apple.calculator",
                    actionFinishedAt: Date(),
                    actionFinishedUptime: 10.1
                )
            },
            readyCue: {},
            storage: storage.storage,
            fastVoiceAudioFactory: {
                audioIndex += 1
                let adapter = audioIndex == 1 ? session1Audio : session2Audio
                return FastVoiceAudio(
                    sessionAdapter: adapter,
                    engineAdapter: E2EAudioEngineAdapter(),
                    zeroInputWatchEnabled: false
                )
            },
            fastVoiceTranscriberFactory: { apiKey, onPartial, onFinal, onError in
                let recognizer = E2ESystemRecognizer()
                if recognizers.count == 1 {
                    recognizer.suspendStart = true
                }
                recognizers.append(recognizer)
                return FastVoiceTranscriber(
                    apiKey: apiKey,
                    systemRecognizerFactory: { recognizer },
                    onPartial: onPartial,
                    onFinal: onFinal,
                    onError: onError
                )
            }
        )

        _ = await voice.start(microphone: true)
        XCTAssertEqual(recognizers.count, 1)
        recognizers[0].emit("打开计算器", isFinal: true)
        await waitForCondition { recognizers.count == 2 && recognizers[1].isStartSuspended }
        XCTAssertTrue(session1Audio.active)

        // Manual stop while Turn 2's transcriber handshake is still suspended must immediately release mic and cancel Turn 2.
        voice.stop()
        XCTAssertFalse(voice.isOn)
        XCTAssertFalse(session1Audio.active)
        XCTAssertTrue(recognizers[1].cancelled)

        // Start a fresh Session #2 before the retired Turn 2 handshake finishes late.
        let secondSession = await voice.start(microphone: true)
        XCTAssertNotNil(secondSession)
        XCTAssertEqual(recognizers.count, 3)
        XCTAssertTrue(session2Audio.active)
        XCTAssertFalse(recognizers[2].cancelled)

        // Releasing or failing Session #1's retired Turn 2 start must not disturb Session #2.
        recognizers[1].failStart(URLError(.timedOut))
        await Task.yield()
        await Task.yield()
        XCTAssertTrue(voice.isOn)
        XCTAssertEqual(voice.fastVoiceStatus, .listening)
        XCTAssertTrue(session2Audio.active)
        XCTAssertFalse(recognizers[2].cancelled)

        voice.stop()
        XCTAssertFalse(voice.isOn)
        XCTAssertFalse(session2Audio.active)
    }

    @MainActor
    func testFastVoiceMidTurnAudioEventsKeepWeChatTapTypeSendRunningWhileIdleConfigChangePreservesStandby() async throws {
        // Case 1: Secondary audio hint arrives mid-turn while typing & sending in WeChat -> yields mic only,
        // lets tap + type + send finish without cancellation, logs sanitized event, and never reclaims mic.
        do {
            let storage = try IsolatedTestStorage(prefix: "fast-voice-wechat-secondary-hint")
            defer { try? storage.tearDown() }
            FastVoiceSettings.setEnabled(true, in: storage.storage)
            ModelKeys.choose(.deepseek, model: "deepseek-flash", in: storage.storage)
            try ModelKeys.save("test-deepseek-key", for: .deepseek, storage: storage.storage)

            let center = NotificationCenter()
            let sessionAdapter = E2EAudioSessionAdapter()
            let engineAdapter = E2EAudioEngineAdapter()
            let recognizer = E2ESystemRecognizer()
            var micHoldTransitions: [Bool] = []
            var modelCalls = 0
            var recordedDoArgs: [String] = []
            var tapGate: CheckedContinuation<VoicePhoneResult, Never>?
            var tapCancel: PhoneOperationCancellation?

            let stubSelection = FastVoiceModelSelection(
                provider: .deepseek,
                model: Model(
                    id: "deepseek-flash",
                    name: "DeepSeek Flash",
                    api: .openAICompletions,
                    provider: "deepseek",
                    baseUrl: "https://api.deepseek.com/v1",
                    reasoning: false,
                    input: [.text, .image],
                    cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
                    contextWindow: 64_000,
                    maxTokens: 4_096
                ),
                thinkingLevel: .off,
                apiReasoning: nil
            )

            let voice = VoiceModel(
                clearTap: { _, _, _ in .clear },
                phoneTool: { _, _, _ in ("ok", false, nil) },
                fastVoicePhoneToolResult: { name, args, cancellation in
                    if name == "look" {
                        return VoicePhoneResult(
                            text: "app: 微信\nelements (4):\n 7 Button \"语音\" [8,792,32,36]\n 8 TextField \"\" [54,797,257,30] (empty input field)\n 5 Button \"表情\" [322,796,32,32]\n 6 Button \"更多\" [362,796,32,32]",
                            failed: false,
                            screen: Data([0xFF, 0xD8, 0xFF, 0xD9]),
                            readApp: "com.tencent.xin"
                        )
                    }
                    recordedDoArgs.append(args)
                    if recordedDoArgs.count == 1 {
                        tapCancel = cancellation
                        return await withCheckedContinuation { cont in
                            tapGate = cont
                        }
                    }
                    return VoicePhoneResult(
                        text: "app: 微信\ndid: ok\nelements (4):\n 7 Button \"语音\" [8,525,32,36]\n 8 TextField \"你好\" [54,530,257,30] (input field)\n 9 Key \"发送\" [300,810,90,40]",
                        failed: false,
                        screen: Data([0xFF, 0xD8, 0xFF, 0xD9]),
                        readApp: "com.tencent.xin",
                        actionFinishedAt: Date(),
                        actionFinishedUptime: 20.0
                    )
                },
                holdMicrophone: { micHoldTransitions.append($0) },
                readyCue: {},
                storage: storage.storage,
                fastVoiceAudioFactory: {
                    FastVoiceAudio(
                        sessionAdapter: sessionAdapter,
                        engineAdapter: engineAdapter,
                        notificationCenter: center,
                        zeroInputWatchEnabled: false
                    )
                },
                fastVoiceTranscriberFactory: { apiKey, onPartial, onFinal, onError in
                    FastVoiceTranscriber(
                        apiKey: apiKey,
                        systemRecognizerFactory: { recognizer },
                        onPartial: onPartial,
                        onFinal: onFinal,
                        onError: onError
                    )
                },
                fastVoiceActionsFactory: { storage, tool, openLink in
                    FastVoiceActions(
                        storage: storage,
                        tool: tool,
                        openLink: openLink,
                        resolveModel: { stubSelection },
                        streamTurn: { _, _, _, _ in
                            modelCalls += 1
                            return AsyncStream { continuation in
                                continuation.yield(.textDelta("tap 8\ntype \"你好\" ref 8\ntap @\"发送\"\ndone\n"))
                                continuation.yield(.done(.normal))
                                continuation.finish()
                            }
                        }
                    )
                }
            )

            let started = await voice.start(microphone: true)
            XCTAssertNotNil(started)
            let capture = VoiceLogCapture("fast-wechat-secondary-hint")
            recognizer.emit("在微信发你好", isFinal: true)
            await waitForCondition { tapGate != nil }
            let gate = try XCTUnwrap(tapGate)
            let opCancel = try XCTUnwrap(tapCancel)

            center.post(
                name: AVAudioSession.silenceSecondaryAudioHintNotification,
                object: nil,
                userInfo: [
                    AVAudioSessionSilenceSecondaryAudioHintTypeKey:
                        AVAudioSession.SilenceSecondaryAudioHintType.begin.rawValue,
                ]
            )
            await waitForCondition { !sessionAdapter.active && !engineAdapter.running }

            XCTAssertFalse(opCancel.isCancelled, "Secondary audio hint mid-turn must not cancel WeChat tap/type/send")
            XCTAssertTrue(voice.isOn)
            XCTAssertEqual(micHoldTransitions, [true, false])

            tapGate = nil
            gate.resume(returning: VoicePhoneResult(
                text: "app: 微信\ndid: tap 8\nstream_step: same_screen_dispatched",
                failed: false,
                screen: nil,
                readApp: "com.tencent.xin",
                actionFinishedAt: Date(),
                actionFinishedUptime: 19.5
            ))
            await waitForCondition { !voice.isOn }

            XCTAssertEqual(modelCalls, 1)
            XCTAssertEqual(recordedDoArgs.count, 3, "tap, type, and send must all execute after mid-turn mic yield")
            XCTAssertEqual(recordedDoArgs.dropFirst(1).first?.contains(#""type":"你好""#), true, "Expected type action in step 2: \(recordedDoArgs)")
            XCTAssertEqual(recordedDoArgs.dropFirst(2).first?.contains(#""tap":9"#), true, "Expected send key in step 3: \(recordedDoArgs)")
            XCTAssertEqual(sessionAdapter.configureCount, 1, "Must not reclaim microphone after external secondary audio hint")
            let audioLogs = capture.lines().filter { $0.contains("fast voice audio ") }
            XCTAssertTrue(
                audioLogs.contains { $0.contains("event=secondary_audio_hint") && $0.contains("action=yield_mic_keep_turn") },
                "Expected sanitized secondary_audio_hint log, got: \(audioLogs)"
            )
            XCTAssertFalse(audioLogs.joined().contains("你好"))
        }

        // Case 2: Transient idle `.AVAudioEngineConfigurationChange` mid-turn (e.g. WeChat/keyboard audio init)
        // must neither cancel the turn nor kill continuous standby listening.
        do {
            let storage = try IsolatedTestStorage(prefix: "fast-voice-wechat-config-change")
            defer { try? storage.tearDown() }
            FastVoiceSettings.setEnabled(true, in: storage.storage)
            ModelKeys.choose(.deepseek, model: "deepseek-flash", in: storage.storage)
            try ModelKeys.save("test-deepseek-key", for: .deepseek, storage: storage.storage)

            let center = NotificationCenter()
            let sessionAdapter = E2EAudioSessionAdapter()
            let engineAdapter = E2EAudioEngineAdapter()
            var recognizers: [E2ESystemRecognizer] = []
            var tapGate: CheckedContinuation<VoicePhoneResult, Never>?
            var tapCancel: PhoneOperationCancellation?
            var doCount = 0

            let voice = VoiceModel(
                clearTap: { _, _, _ in .clear },
                phoneTool: { _, _, _ in ("ok", false, nil) },
                fastVoicePhoneToolResult: { _, _, cancellation in
                    doCount += 1
                    tapCancel = cancellation
                    return await withCheckedContinuation { cont in
                        tapGate = cont
                    }
                },
                readyCue: {},
                storage: storage.storage,
                fastVoiceAudioFactory: {
                    FastVoiceAudio(
                        sessionAdapter: sessionAdapter,
                        engineAdapter: engineAdapter,
                        notificationCenter: center,
                        zeroInputWatchEnabled: false
                    )
                },
                fastVoiceTranscriberFactory: { apiKey, onPartial, onFinal, onError in
                    let r = E2ESystemRecognizer()
                    recognizers.append(r)
                    return FastVoiceTranscriber(
                        apiKey: apiKey,
                        systemRecognizerFactory: { r },
                        onPartial: onPartial,
                        onFinal: onFinal,
                        onError: onError
                    )
                }
            )

            let started = await voice.start(microphone: true)
            XCTAssertNotNil(started)
            let capture = VoiceLogCapture("fast-wechat-config-change")
            recognizers[0].emit("打开微信", isFinal: true)
            await waitForCondition { tapGate != nil }
            let gate = try XCTUnwrap(tapGate)
            let opCancel = try XCTUnwrap(tapCancel)

            center.post(name: .AVAudioEngineConfigurationChange, object: nil)
            await waitForCondition {
                capture.lines().contains { $0.contains("fast voice audio ") && $0.contains("event=engine_config_change") }
            }

            XCTAssertFalse(opCancel.isCancelled)
            XCTAssertTrue(sessionAdapter.active)
            XCTAssertTrue(engineAdapter.running)

            tapGate = nil
            gate.resume(returning: VoicePhoneResult(
                text: "app: 微信\ndid: launch com.tencent.xin",
                failed: false,
                screen: nil,
                readApp: "com.tencent.xin",
                actionFinishedAt: Date(),
                actionFinishedUptime: 30.0
            ))
            await waitForCondition { voice.fastVoiceStatus == .listening && recognizers.count == 2 }

            XCTAssertEqual(doCount, 1)
            XCTAssertTrue(voice.isOn, "Idle engine config change must preserve continuous listening standby")
            XCTAssertTrue(sessionAdapter.active)
            XCTAssertTrue(engineAdapter.running)

            // Manual stop still cancels and releases microphone immediately.
            voice.stop()
            XCTAssertFalse(voice.isOn)
            XCTAssertFalse(sessionAdapter.active)
            XCTAssertFalse(engineAdapter.running)
        }
    }

    @MainActor
    func testFastVoiceResumeListeningBuffersPreConnectPCMAndWritesIsolatedLocalPrivateTurnDiagnostic() async throws {
        let storage = try IsolatedTestStorage(prefix: "fast-voice-private-diag-and-resume")
        defer {
            FastVoiceTranscriptionStore.removeAPIKey(for: .soniox, storage: storage.storage)
            try? storage.tearDown()
        }
        FastVoiceSettings.setEnabled(true, in: storage.storage)
        FastVoiceTranscriptionStore.setSelectedProvider(.soniox, in: storage.storage)
        try FastVoiceTranscriptionStore.saveAPIKey("sk-soniox-secret-diag-test", for: .soniox, storage: storage.storage)
        ModelKeys.choose(.deepseek, model: "deepseek-flash", in: storage.storage)
        try ModelKeys.save("sk-deepseek-secret-diag-test", for: .deepseek, storage: storage.storage)

        let sessionAdapter = E2EAudioSessionAdapter()
        let engineAdapter = E2EAudioEngineAdapter()
        var sonioxTransports: [E2ESonioxTransport] = []
        var secondConnectGate: CheckedContinuation<Void, Error>?

        let stubSelection = FastVoiceModelSelection(
            provider: .deepseek,
            model: Model(
                id: "deepseek-flash",
                name: "DeepSeek Flash",
                api: .openAICompletions,
                provider: "deepseek",
                baseUrl: "https://api.deepseek.com/v1",
                reasoning: false,
                input: [.text, .image],
                cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
                contextWindow: 64_000,
                maxTokens: 4_096
            ),
            thinkingLevel: .off,
            apiReasoning: nil
        )

        @MainActor
        final class GatedSonioxTransport: FastVoiceWebSocketTransport {
            let inner = E2ESonioxTransport()
            var onSuspendConnect: (@MainActor (CheckedContinuation<Void, Error>) -> Void)?
            var sentBinaries: [Data] { inner.sentBinaries }
            var closed: Bool { inner.closed }

            func connect(request: URLRequest) async throws {
                if let hook = onSuspendConnect {
                    try await withCheckedThrowingContinuation { cont in
                        hook(cont)
                    }
                }
                try await inner.connect(request: request)
            }
            func sendText(_ text: String) async throws { try await inner.sendText(text) }
            func sendData(_ data: Data) async throws { try await inner.sendData(data) }
            func receive() async throws -> FastVoiceWebSocketMessage { try await inner.receive() }
            func close() { inner.close() }
            func push(_ text: String) { inner.push(text) }
        }

        var gatedTransports: [GatedSonioxTransport] = []
        let registry = FastVoiceTranscriptionRegistry.makeDefault(
            sonioxWebSocketFactory: {
                let transport = GatedSonioxTransport()
                if gatedTransports.count == 1 {
                    transport.onSuspendConnect = { cont in
                        secondConnectGate = cont
                    }
                }
                gatedTransports.append(transport)
                sonioxTransports.append(transport.inner)
                return transport
            }
        )

        var actionGate: CheckedContinuation<VoicePhoneResult, Never>?
        let syntheticRawFinal = "打开计算器算五乘五"
        let voice = VoiceModel(
            clearTap: { _, _, _ in .clear },
            phoneTool: { _, _, _ in ("ok", false, nil) },
            fastVoicePhoneToolResult: { _, args, _ in
                if args.contains("com.apple.calculator") && args.contains("launch") {
                    return await withCheckedContinuation { cont in
                        actionGate = cont
                    }
                }
                return VoicePhoneResult(
                    text: "app: Calculator\ndid: tap\nstream_step: same_screen_dispatched",
                    failed: false,
                    screen: nil,
                    readApp: "com.apple.calculator",
                    actionFinishedAt: Date(),
                    actionFinishedUptime: 10.2
                )
            },
            readyCue: {},
            storage: storage.storage,
            fastVoiceAudioFactory: {
                FastVoiceAudio(
                    sessionAdapter: sessionAdapter,
                    engineAdapter: engineAdapter,
                    zeroInputWatchEnabled: false
                )
            },
            fastVoiceTranscriptionRegistry: registry,
            fastVoiceActionsFactory: { storage, tool, openLink in
                FastVoiceActions(
                    storage: storage,
                    tool: tool,
                    openLink: openLink,
                    resolveModel: { stubSelection },
                    streamTurn: { _, _, _, _ in
                        AsyncStream { continuation in
                            continuation.yield(.textDelta("tap 12\ntap 13\ntap 12\ntap 14\ndone\n"))
                            continuation.yield(.done(.normal))
                            continuation.finish()
                        }
                    }
                )
            }
        )

        let capture = VoiceLogCapture("fast-private-diag")
        let started = await voice.start(microphone: true)
        XCTAssertNotNil(started)
        await waitForCondition { gatedTransports.count == 1 }

        // Turn 1 final with leading-launch split ("打开计算器算五乘五" -> remainingGoal "算五乘五").
        gatedTransports[0].push(#"{"tokens":[{"text":"打开计算器算五乘五","is_final":true},{"text":"<end>","is_final":true}]}"#)
        await waitForCondition { actionGate != nil }

        await waitForCondition { secondConnectGate != nil && gatedTransports.count == 2 }
        let duringAction = Data([0x11, 0x01, 0x11, 0x01])
        engineAdapter.emitPCM?(duringAction)

        let gate = try XCTUnwrap(actionGate)
        actionGate = nil
        gate.resume(returning: VoicePhoneResult(
            text: "app: Calculator (com.apple.calculator)\nPRIVATE_SCREEN_TOKEN_DO_NOT_LOG\nelements (3):\n 12 Key \"5\" [111,537,87,86]\n 13 Key \"×\" [306,537,87,86]\n 14 Key \"=\" [306,727,87,86]",
            failed: false,
            screen: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            readApp: "com.apple.calculator",
            actionFinishedAt: Date(),
            actionFinishedUptime: 10.1
        ))

        await waitForCondition { voice.fastVoiceStatus == .listening }
        let preConnectFrame = Data([0x22, 0x02, 0x22, 0x02])
        engineAdapter.emitPCM?(preConnectFrame)

        secondConnectGate?.resume()
        secondConnectGate = nil
        await waitForCondition { gatedTransports[1].sentBinaries.reduce(Data(), +).count >= duringAction.count + preConnectFrame.count }
        XCTAssertEqual(gatedTransports[1].sentBinaries.reduce(Data(), +), duringAction + preConnectFrame)

        // Verify local-only private turn diagnostic log file exists, correlates Turn 1 raw STT vs model goal,
        // excludes iCloud backup, and leaks nothing into AppLog or DebugBundle.
        let diagURL = storage.storage.pairingFileURL
            .deletingLastPathComponent()
            .appendingPathComponent("fast-voice-private-turns.jsonl")
        XCTAssertTrue(FileManager.default.fileExists(atPath: diagURL.path), "Expected private local diagnostic file at \(diagURL.path)")
        let values = try diagURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true, "Private local diagnostic file must be excluded from backups")

        let rawContent = try String(contentsOf: diagURL, encoding: .utf8)
        let lines = rawContent.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 1, rawContent)
        let jsonData = try XCTUnwrap(lines.first?.data(using: .utf8))
        let record = try XCTUnwrap(try JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
        XCTAssertEqual(record["provider"] as? String, "soniox")
        XCTAssertEqual(record["sttFinalRaw"] as? String, syntheticRawFinal)
        XCTAssertEqual(record["modelGoalSent"] as? String, "打开计算器算五乘五")
        XCTAssertEqual(record["modelRemainingGoal"] as? String, "算五乘五")
        XCTAssertEqual(record["differs"] as? Bool, true)

        // Strict allow-list & privacy isolation checks.
        XCTAssertFalse(rawContent.contains("PRIVATE_SCREEN_TOKEN_DO_NOT_LOG"))
        XCTAssertFalse(rawContent.contains("sk-soniox-secret-diag-test"))
        XCTAssertFalse(rawContent.contains("sk-deepseek-secret-diag-test"))
        XCTAssertFalse(rawContent.contains("Current screen:"))
        XCTAssertFalse(rawContent.contains("Poki Fast Voice"))
        XCTAssertFalse(capture.lines().joined(separator: "\n").contains("打开计算器算五乘五"), "Transcript must never leak into general AppLog")
        XCTAssertFalse(DebugBundle.fileNames.contains("fast-voice-private-turns.jsonl"), "Private local diagnostic file must never be exported in DebugBundle")

        voice.stop()
        XCTAssertFalse(voice.isOn)
        XCTAssertFalse(sessionAdapter.active)
    }

    @MainActor
    func testFastVoiceForegroundLiveCaptionLifecycleAndPrivatePartialSegmentDiagnostics() async throws {
        let storage = try IsolatedTestStorage(prefix: "fast-voice-caption-partials")
        defer { try? storage.tearDown() }
        FastVoiceSettings.setEnabled(true, in: storage.storage)
        FastVoiceTranscriptionStore.setSelectedProvider(.soniox, in: storage.storage)
        try FastVoiceTranscriptionStore.saveAPIKey("test-soniox-caption-key", for: .soniox, storage: storage.storage)
        ModelKeys.choose(.deepseek, model: "deepseek-flash", in: storage.storage)
        try ModelKeys.save("test-deepseek-key", for: .deepseek, storage: storage.storage)

        let sessionAdapter = E2EAudioSessionAdapter()
        let engineAdapter = E2EAudioEngineAdapter()
        var transports: [E2ESonioxTransport] = []
        let registry = FastVoiceTranscriptionRegistry.makeDefault(
            sonioxWebSocketFactory: {
                let transport = E2ESonioxTransport()
                transports.append(transport)
                return transport
            }
        )

        let stubSelection = FastVoiceModelSelection(
            provider: .deepseek,
            model: Model(
                id: "deepseek-flash",
                name: "DeepSeek Flash",
                api: .openAICompletions,
                provider: "deepseek",
                baseUrl: "https://api.deepseek.com/v1",
                reasoning: false,
                input: [.text, .image],
                cost: ModelCost(input: 0, output: 0, cacheRead: 0, cacheWrite: 0),
                contextWindow: 64_000,
                maxTokens: 4_096
            ),
            thinkingLevel: .off,
            apiReasoning: nil
        )

        var launchGate: CheckedContinuation<VoicePhoneResult, Never>?
        let voice = VoiceModel(
            clearTap: { _, _, _ in .clear },
            phoneTool: { _, _, _ in ("ok", false, nil) },
            fastVoicePhoneToolResult: { _, args, _ in
                if args.contains("com.xingin.discover") && args.contains("launch") {
                    return await withCheckedContinuation { cont in
                        launchGate = cont
                    }
                }
                return VoicePhoneResult(
                    text: "app: 小红书\ndid: ok",
                    failed: false,
                    screen: nil,
                    readApp: "com.xingin.discover",
                    actionFinishedAt: Date(),
                    actionFinishedUptime: 10.2
                )
            },
            readyCue: {},
            storage: storage.storage,
            fastVoiceAudioFactory: {
                FastVoiceAudio(
                    sessionAdapter: sessionAdapter,
                    engineAdapter: engineAdapter,
                    zeroInputWatchEnabled: false
                )
            },
            fastVoiceTranscriptionRegistry: registry,
            fastVoiceActionsFactory: { storage, tool, openLink in
                FastVoiceActions(
                    storage: storage,
                    tool: tool,
                    openLink: openLink,
                    resolveModel: { stubSelection },
                    streamTurn: { _, _, _, _ in
                        AsyncStream { continuation in
                            continuation.yield(.textDelta("done\n"))
                            continuation.yield(.done(.normal))
                            continuation.finish()
                        }
                    }
                )
            }
        )

        let capture = VoiceLogCapture("fast-live-caption-partials")
        let started = await voice.start(microphone: true)
        XCTAssertNotNil(started)
        await waitForCondition { transports.count == 1 }
        XCTAssertNil(voice.fastVoiceLiveCaption)

        // Partial updates drive the foreground one-line live caption without pushing text to Lock Screen Live Activity.
        transports[0].push(#"{"tokens":[{"text":"打开","is_final":true}]}"#)
        await waitForCondition { voice.fastVoiceLiveCaption == "打开" }
        XCTAssertEqual(TalkActivity.state(of: voice), .listening)

        transports[0].push(#"{"tokens":[{"text":"小","is_final":false}]}"#)
        await waitForCondition { voice.fastVoiceLiveCaption == "打开小" }

        transports[0].push(#"{"tokens":[{"text":"小红书","is_final":true},{"text":"<end>","is_final":true}]}"#)
        await waitForCondition { launchGate != nil }
        XCTAssertEqual(voice.fastVoiceLiveCaption, "打开小红书")
        XCTAssertEqual(TalkActivity.state(of: voice), .working)

        // Foreground TalkBar accepts the one-line live caption.
        let bar = TalkBar(
            state: .listening,
            since: nil,
            muted: false,
            liveCaption: voice.fastVoiceLiveCaption,
            toggleMute: {},
            interrupt: {},
            end: {},
            retry: {},
            dismiss: {}
        )
        XCTAssertEqual(bar.liveCaption, "打开小红书")

        // Finish Turn 1 -> returning to listening clears the previous turn's live caption.
        let gate = try XCTUnwrap(launchGate)
        launchGate = nil
        gate.resume(returning: VoicePhoneResult(
            text: "app: 小红书 (com.xingin.discover)\nelements (1):\n 1 Button \"发现\" [10,820,60,40]",
            failed: false,
            screen: nil,
            readApp: "com.xingin.discover",
            actionFinishedAt: Date(),
            actionFinishedUptime: 10.1
        ))
        await waitForCondition { transports.count == 2 && voice.fastVoiceStatus == .listening }
        XCTAssertNil(voice.fastVoiceLiveCaption, "Caption must clear when resuming standby listening for next turn")

        // Verify a partial emitted in Turn 2 clears immediately when session ends.
        transports[1].push(#"{"tokens":[{"text":"大众点评","is_final":false}]}"#)
        await waitForCondition { voice.fastVoiceLiveCaption == "大众点评" }
        voice.stop()
        XCTAssertNil(voice.fastVoiceLiveCaption, "Caption must clear when Fast Voice ends")

        // Verify local-only private turn log captured Turn 1 partial segments, timing, and final correlation.
        let diagURL = FastVoicePrivateTurnDiagnosticLog.fileURL(in: storage.storage)
        let values = try diagURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)

        let rawContent = try String(contentsOf: diagURL, encoding: .utf8)
        let lines = rawContent.split(separator: "\n", omittingEmptySubsequences: true)
        XCTAssertEqual(lines.count, 1, rawContent)
        let jsonData = try XCTUnwrap(lines.first?.data(using: .utf8))
        let record = try XCTUnwrap(try JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
        XCTAssertEqual(record["sttFinalRaw"] as? String, "打开小红书")
        XCTAssertEqual(record["sttPartials"] as? [String], ["打开", "打开小", "打开小红书"])
        XCTAssertEqual(record["partialCount"] as? Int, 3)
        XCTAssertNotNil(record["firstPartialMs"] as? Int)
        XCTAssertNotNil(record["finalMs"] as? Int)
        XCTAssertEqual(record["partialToFinalDiffers"] as? Bool, false)

        // Confirm zero leakage of partial or final text into public AppLog or DebugBundle.
        let appLogText = capture.lines().joined(separator: "\n")
        XCTAssertFalse(appLogText.contains("打开小红书"))
        XCTAssertFalse(appLogText.contains("打开小"))
        XCTAssertFalse(appLogText.contains("大众点评"))
        XCTAssertFalse(DebugBundle.fileNames.contains(FastVoicePrivateTurnDiagnosticLog.fileName))
    }
}

private actor FastVoiceIdleSpyTransport: HTTPTransport {
    private let screen: SessionScreenTransport
    private var atOrigin = true
    private(set) var activationCount = 0

    init(session: FakeAutomation) { screen = SessionScreenTransport(session: session) }
    func leaveOrigin() { atOrigin = false }

    func send(method: String, url: URL, body: Data?, timeout: Double) async throws -> (status: Int, body: Data) {
        if url.path.hasSuffix("/wda/apps/activate") {
            activationCount += 1
        }
        if url.path.hasSuffix("/wda/activeAppInfo"), !atOrigin {
            let response: JSON = ["value": ["bundleId": "com.apple.calculator", "name": "Calculator"]]
            return (200, response.data())
        }
        return try await screen.send(method: method, url: url, body: body, timeout: timeout)
    }
}

@MainActor
private final class E2EBailianTransport: BailianWebSocketTransport {
    var lastHTTPStatusCode: Int?
    var connectedRequest: URLRequest?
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

    func connect(request: URLRequest) async throws { connectedRequest = request }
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
private final class E2ESonioxTransport: FastVoiceWebSocketTransport {
    var connectedRequest: URLRequest?
    var sentTexts: [String] = []
    var sentBinaries: [Data] = []
    var closed = false

    private let stream: AsyncThrowingStream<FastVoiceWebSocketMessage, Error>
    private let continuation: AsyncThrowingStream<FastVoiceWebSocketMessage, Error>.Continuation
    private var iterator: AsyncThrowingStream<FastVoiceWebSocketMessage, Error>.AsyncIterator?
    private var isReceiving = false

    init() {
        var cont: AsyncThrowingStream<FastVoiceWebSocketMessage, Error>.Continuation!
        stream = AsyncThrowingStream { cont = $0 }
        continuation = cont
    }

    var onConnect: (() -> Void)?
    func connect(request: URLRequest) async throws {
        onConnect?()
        connectedRequest = request
    }
    func sendText(_ text: String) async throws { sentTexts.append(text) }
    func sendData(_ data: Data) async throws { sentBinaries.append(data) }
    func receive() async throws -> FastVoiceWebSocketMessage {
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
