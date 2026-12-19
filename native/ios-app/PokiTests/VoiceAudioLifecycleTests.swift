import AVFAudio
import AVFoundation
import PiSwiftAI
import PokiCore
import Security
import WebRTC
import XCTest
@testable import Poki

@MainActor
final class VoiceAudioLifecycleTests: XCTestCase {
    override func setUpWithError() throws {
        try super.setUpWithError()
        URLProtocol.registerClass(BridgeStub.self)
    }

    override func tearDownWithError() throws {
        URLProtocol.unregisterClass(BridgeStub.self)
        try super.tearDownWithError()
    }

    private final class MinimalSocketAdapter: VoiceSocketAdapter {
        private let onHandshake: (@MainActor () async throws -> Void)?

        init(onHandshake: (@MainActor () async throws -> Void)? = nil) {
            self.onHandshake = onHandshake
        }

        func makeRequest(secret: String) throws -> URLRequest {
            URLRequest(url: URL(string: "ws://127.0.0.1:9")!)
        }
        func handshake(send: (String) async throws -> Void,
                       receive: () async throws -> [String: Any]) async throws {
            if let onHandshake { try await onHandshake() }
        }
        func encodeMicrophonePCM(_ pcm16LE: Data) -> [String: Any]? { nil }
        func translateClientEvent(_ event: [String: Any], controls: VoiceSocketControls) -> [[String: Any]] { [] }
        func translateServerMessage(_ message: [String: Any], controls: VoiceSocketControls) {}
        func mapConnectionError(_ error: Error, httpStatus: Int, closeCode: Int, closeReason: String, secret: String?) -> Error { error }
    }

    @MainActor
    private final class ControllableVoiceTaskExecutor: VoiceTaskExecuting {
        let entered = TestSignal()
        let release = TestSignal()
        var outcome: VoiceDelegationOutcome = .completed("Opened Notes")
        private(set) var cancelCount = 0
        private(set) var resetCount = 0

        func run(
            goal _: String,
            account _: VoiceAccount,
            storage _: PokiStorage,
            macTools _: MacForwardSessionSnapshot,
            performTool _: @escaping @MainActor (Poki.ToolCall) async -> PokiCore.ToolAnswer
        ) async -> VoiceDelegationOutcome {
            entered.signal()
            _ = await release.wait(timeout: .seconds(5), description: "release delegated Gemini task")
            return outcome
        }

        func cancel() { cancelCount += 1 }
        func resetSession() { resetCount += 1 }
    }

    private func withIsolatedChatGPTStorage(_ run: (PokiStorage) async throws -> Void) async throws {
        let isolated = try IsolatedTestStorage(prefix: "voice-audio-lifecycle")
        var caught: Error?
        do {
            VoiceDirect.setEnabled(false, in: isolated.storage)
            try isolated.seedCodexCredential(
                accessToken: "fixture-codex-voice-access",
                account: nil,
                accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            )
            ModelKeys.setSelectedProvider(.chatgpt, in: isolated.storage)
            try await run(isolated.storage)
        } catch {
            caught = error
        }
        try isolated.tearDown()
        if let caught { throw caught }
    }

    func testStaleWebRTCAudioLevelWithoutMediaProgressStopsPlaybackInsteadOfStalling() async throws {
        // 1. Unit contract on RemoteAudioPlaybackTracker: active advancing packets stay fresh across 40s,
        // frozen post-tail audioLevel (including PLC-only concealed samples) turns stale, and late callbacks are ignored.
        var tracker = RemoteAudioPlaybackTracker(staleProgressGrace: 0.8)
        var t: TimeInterval = 100.0
        var packets: UInt64 = 10
        var samples: UInt64 = 9_600
        var energy = 0.1
        for step in 1...40 {
            packets += 50
            samples += 48_000
            energy += 0.25
            t += 1.0
            let sample = RemoteAudioStatsSample.from(
                inboundAudioValues: [
                    "audioLevel": 0.08,
                    "packetsReceived": packets,
                    "bytesReceived": packets * 120,
                    "totalSamplesReceived": samples,
                    "concealedSamples": UInt64(0),
                    "totalAudioEnergy": energy,
                ],
                timestampUS: t * 1_000_000
            )
            XCTAssertEqual(tracker.evaluate(sample, at: t), .active(freshMedia: true), "Advancing media at second \(step) must stay active")
        }

        // Remote stops sending packets after tail loss, leaving audioLevel stuck at 0.08 and only PLC concealedSamples growing.
        let frozenBeforeGrace = RemoteAudioStatsSample.from(
            inboundAudioValues: [
                "audioLevel": 0.08,
                "packetsReceived": packets,
                "bytesReceived": packets * 120,
                "totalSamplesReceived": samples + 960,
                "concealedSamples": UInt64(960),
                "totalAudioEnergy": energy,
            ],
            timestampUS: (t + 0.4) * 1_000_000
        )
        XCTAssertEqual(tracker.evaluate(frozenBeforeGrace, at: t + 0.4), .active(freshMedia: false),
                       "Brief pause within grace window must not cut off speech or refresh freshMedia")

        let frozenPastGrace = RemoteAudioStatsSample.from(
            inboundAudioValues: [
                "audioLevel": 0.08,
                "packetsReceived": packets,
                "bytesReceived": packets * 120,
                "totalSamplesReceived": samples + 1_920,
                "concealedSamples": UInt64(1_920),
                "totalAudioEnergy": energy,
            ],
            timestampUS: (t + 0.9) * 1_000_000
        )
        XCTAssertEqual(tracker.evaluate(frozenPastGrace, at: t + 0.9), .stale,
                       "Frozen audioLevel with no real media progress past grace must become .stale")

        // A late out-of-order statistics callback with an older timestamp must not revive active playback.
        let lateOldStats = RemoteAudioStatsSample.from(
            inboundAudioValues: [
                "audioLevel": 0.2,
                "packetsReceived": packets + 1,
                "bytesReceived": (packets + 1) * 120,
                "totalSamplesReceived": samples + 2_400,
                "concealedSamples": UInt64(0),
                "totalAudioEnergy": energy + 0.1,
            ],
            timestampUS: (t + 0.2) * 1_000_000
        )
        XCTAssertEqual(tracker.evaluate(lateOldStats, at: t + 1.0), .stale,
                       "Late out-of-order statistics callbacks must not revive stale playback")

        // 2. End-to-end VoiceModel contract: .stale exits .speaking and releases background session immediately.
        try await withIsolatedChatGPTStorage { storage in
            let codex = FakeSubscriptionVoice()
            let h = VoiceHarness(codex: codex, storage: storage)
            defer { h.voice.stop(); h.enterForeground() }
            h.enterBackground()
            await h.connect()
            let link = try XCTUnwrap(h.links.last)

            codex.userSaid("Check status")
            await h.startRemoteSpeech()
            XCTAssertEqual(h.voice.phase, .speaking)

            link.remoteSpeechSampleOverride = .stale
            await h.time.advance(0.2)
            XCTAssertFalse(h.voice.isOn, "Stale remote audio level must end playback and release the background session immediately")
            XCTAssertTrue(link.closed)
            XCTAssertEqual(h.microphone, [true, false])
        }
    }

    func testBackendCompletionForcesPlaybackEndEvenWhenRemoteLevelRepeats() async throws {
        // Case A: Pre-completion stuck playback level repeats indefinitely across backend turnCompleted(hasSpeech: true).
        try await withIsolatedChatGPTStorage { storage in
            let codex = FakeSubscriptionVoice()
            let h = VoiceHarness(codex: codex, storage: storage)
            defer { h.voice.stop(); h.enterForeground() }
            h.enterBackground()
            await h.connect()
            let link = try XCTUnwrap(h.links.last)

            codex.userSaid("Open Settings")
            codex.notify("thread/realtime/itemAdded", ["item": ["type": "handoff_request"]])
            codex.notify("poki/backend/turnStarted", [:])
            await h.startRemoteSpeech()
            XCTAssertEqual(h.voice.phase, .speaking)

            // Active backend turn stays open for 35 seconds without premature cutoff.
            await h.time.advance(35)
            XCTAssertTrue(h.voice.isOn, "Running backend turn must not be interrupted before turnCompleted")

            // Backend finishes while the old remote audio level stays stuck high (simulating missing playback-end signal).
            codex.notify("poki/backend/turnCompleted", ["status": "completed", "hasSpeech": true])
            await h.time.advance(7)
            XCTAssertFalse(h.voice.isOn, "Independent completion guard must force-end stuck pre-completion playback well before 95s")
            XCTAssertTrue(link.closed)
            XCTAssertEqual(h.microphone, [true, false])
        }

        // Case B: Backend completes with hasSpeech == false while playback level stays stuck high -> force stop in ~2s.
        try await withIsolatedChatGPTStorage { storage in
            let codex = FakeSubscriptionVoice()
            let h = VoiceHarness(codex: codex, storage: storage)
            defer { h.voice.stop(); h.enterForeground() }
            h.enterBackground()
            await h.connect()
            let link = try XCTUnwrap(h.links.last)

            codex.notify("poki/backend/turnStarted", [:])
            await h.startRemoteSpeech()
            codex.notify("poki/backend/turnCompleted", ["status": "completed", "hasSpeech": false])
            await h.time.advance(2.5)
            XCTAssertFalse(h.voice.isOn, "Completed turn with no final speech must force-clear stuck playback and release microphone")
            XCTAssertTrue(link.closed)
            XCTAssertEqual(h.microphone, [true, false])
        }

        // Case C: Non-Live Realtime response.done arrives without output_audio_buffer.stopped:
        // active fresh speech is never cut off early, and once audio stops/stalls the fallback closes cleanly.
        let isolated = try IsolatedTestStorage(prefix: "voice-realtime-missing-stop")
        defer { try? isolated.tearDown() }
        let h = VoiceHarness(storage: isolated.storage)
        defer { h.voice.stop(); h.enterForeground() }
        h.enterBackground()
        await h.talk()
        h.link.remoteSpeechSampleOverride = .active(freshMedia: true)
        h.link.playUserSpeech("Check battery")
        h.link.play(
            ["type": "response.created", "response": ["id": "r-missing-stop"]],
            ["type": "output_audio_buffer.started"],
            ["type": "response.done", "response": ["id": "r-missing-stop"]]
        )
        XCTAssertEqual(h.voice.phase, .speaking)
        await h.time.advance(20)
        XCTAssertTrue(h.voice.isOn, "Active fresh Realtime speech after response.done must not be cut off early")
        h.link.remoteSpeechSampleOverride = .stale
        await h.time.advance(2.5)
        XCTAssertFalse(h.voice.isOn, "Missing output_audio_buffer.stopped after speech stops must force-close in background instead of stalling")
        XCTAssertTrue(h.link.closed)
        XCTAssertEqual(h.microphone, [true, false])
    }

    func testBackgroundLiveOpeningSpeechSurvivesUntilDelegationAndPlaybackFinish() async throws {
        let isolated = try IsolatedTestStorage(prefix: "live-opening-speech")
        defer { try? isolated.tearDown() }
        for sendsSpeechStart in [false, true] {
            let h = VoiceHarness(storage: isolated.storage)
            defer { h.voice.stop(immediately: true); h.enterForeground() }
            h.enterBackground()
            await h.liveTalk()
            await h.time.advance(2)
            if sendsSpeechStart {
                h.link.play(["type": "input_audio_buffer.speech_started", "item_id": "first"])
                XCTAssertTrue(h.voice.isOn)
            }
            h.link.playLiveTranscript("Open", startMS: 0, endMS: 300, itemID: "first")
            XCTAssertTrue(h.voice.isOn)
            h.link.playLiveTranscript(" Settings", startMS: 300, endMS: 900, itemID: "first")
            await h.time.advance(16)
            XCTAssertTrue(h.voice.isOn)
            XCTAssertEqual(h.microphone, [true])
            h.link.playDelegation("d1")
            await h.startRemoteSpeech()
            XCTAssertEqual(h.voice.phase, .speaking)
            await h.stopRemoteSpeech()
            XCTAssertFalse(h.voice.isOn)
            XCTAssertEqual(h.microphone, [true, false])
        }
    }

    func testBackgroundLiveOpeningSpeechWithoutAReplyStillTimesOut() async throws {
        let isolated = try IsolatedTestStorage(prefix: "live-opening-timeout")
        defer { try? isolated.tearDown() }
        let h = VoiceHarness(storage: isolated.storage)
        defer { h.voice.stop(immediately: true); h.enterForeground() }
        h.enterBackground()
        await h.liveTalk()
        h.link.playLiveTranscript("Open Settings")
        await h.time.advance(29)
        XCTAssertTrue(h.voice.isOn)
        await h.time.advance(1)
        XCTAssertFalse(h.voice.isOn)
        XCTAssertEqual(h.microphone, [true, false])
    }

    func testBackgroundCompletedTurnEndsImmediatelyWhileInitialCaptureAndLiveCloseBehaveCleanly() async throws {
        let isolated = try IsolatedTestStorage(prefix: "voice-bg-immediate")
        defer { try? isolated.tearDown() }

        // 1. Fresh background session preserves its initial listen window, then closes on timeout if nobody speaks.
        let initial = VoiceHarness(storage: isolated.storage)
        defer { initial.voice.stop(); initial.enterForeground() }
        initial.enterBackground()
        await initial.talk()
        await initial.time.advance(14)
        XCTAssertTrue(initial.voice.isOn, "Freshly background-started voice must stay open during the initial utterance window")
        await initial.time.advance(1)
        XCTAssertFalse(initial.voice.isOn, "Silent background initial session must close once the initial window expires")
        XCTAssertEqual(initial.microphone, [true, false])
        initial.enterForeground()

        // 2. OpenAI Live stop() releases audio capture and microphone immediately (no 3s hold),
        // and external interruption during the 3s ack window closes the transport immediately.
        let center = NotificationCenter()
        let live = VoiceHarness(storage: isolated.storage, audioNotificationCenter: center)
        defer { live.voice.stop(); live.enterForeground() }
        await live.liveTalk()
        live.voice.stop()
        XCTAssertFalse(live.voice.isOn)
        XCTAssertTrue(live.link.releasedAudioCapture, "Live stop() must release audio capture immediately")
        XCTAssertEqual(live.microphone, [true, false], "Live stop() must release microphone hold immediately without waiting 3s")
        XCTAssertFalse(live.link.closed, "Data channel may remain briefly open for server session.closed")

        center.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        XCTAssertTrue(live.link.closed, "External audio interruption during Live close window must terminate the transport immediately")
    }

    func testExternalMediaInterruptionReleasesAudioSessionWithoutReclaimingAndLogsAnonymousRouteChange() async throws {
        let isolated = try IsolatedTestStorage(prefix: "voice-external-media")
        defer { try? isolated.tearDown() }
        let center = NotificationCenter()

        // 1. Built-in mic mute interruption does not kill an active voice session; real external interruption releases immediately.
        let h = VoiceHarness(storage: isolated.storage, audioNotificationCenter: center)
        defer { h.voice.stop(); h.enterForeground() }
        await h.talk()
        let logCapture = VoiceLogCapture("external-media")

        center.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue,
                AVAudioSessionInterruptionReasonKey: AVAudioSession.InterruptionReason.builtInMicMuted.rawValue,
            ]
        )
        XCTAssertTrue(h.voice.isOn, "builtInMicMuted interruption alone must not tear down the active session")

        center.post(
            name: AVAudioSession.routeChangeNotification,
            object: nil,
            userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue]
        )
        let routeLogs = logCapture.lines().filter { $0.contains("audio route changed:") }
        XCTAssertFalse(routeLogs.isEmpty, "Route change must emit an anonymous diagnostic log")
        XCTAssertTrue(routeLogs.allSatisfy {
            $0.contains("reason=oldDeviceUnavailable") && $0.contains("cat=") && $0.contains("in=[") && $0.contains("out=[")
        })

        center.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue,
                AVAudioSessionInterruptionReasonKey: AVAudioSession.InterruptionReason.default.rawValue,
            ]
        )
        XCTAssertFalse(h.voice.isOn, "External audio interruption must end the session and release microphone immediately")
        XCTAssertTrue(h.link.closed)
        XCTAssertEqual(h.microphone, [true, false])

        // Interruption end without .shouldResume must not reclaim the session.
        center.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                AVAudioSessionInterruptionOptionKey: UInt(0),
            ]
        )
        XCTAssertFalse(h.voice.isOn)

        // 2. Secondary audio silence hint (.begin) also yields the session immediately.
        let h2 = VoiceHarness(storage: isolated.storage, audioNotificationCenter: center)
        defer { h2.voice.stop(); h2.enterForeground() }
        await h2.talk()
        center.post(
            name: AVAudioSession.silenceSecondaryAudioHintNotification,
            object: nil,
            userInfo: [AVAudioSessionSilenceSecondaryAudioHintTypeKey: AVAudioSession.SilenceSecondaryAudioHintType.begin.rawValue]
        )
        XCTAssertFalse(h2.voice.isOn, "silenceSecondaryAudioHint(.begin) must release the voice session for external media")
        XCTAssertTrue(h2.link.closed)
        XCTAssertEqual(h2.microphone, [true, false])

        // 3. OpeningVoiceAudio: inputMuteStateChange wakes liveInputWaiters immediately with .skippedMuted,
        // and interruptionBegan -> interruptionEnded(options: 0) does not reclaim VPIO or RTCAudioSession.
        let openingCenter = NotificationCenter()
        let sleepControl = ControllableSleep()
        defer { sleepControl.releaseAll() }
        var muted = false
        var externalActive = false
        let lifecycleEvents = TestEventQueue<OpeningAudioRecoveryPolicy.RestartTrigger>()
        let opening = OpeningVoiceAudio(
            session: 1,
            playReadyChime: false,
            zeroInputRecoveryEnabled: true,
            notificationCenter: openingCenter,
            sleep: { try await sleepControl.sleep($0) },
            isInputMuted: { muted },
            isInBackground: { false },
            isExternalAudioActive: { externalActive },
            onLifecycleHandled: { lifecycleEvents.push($0) }
        )
        try opening.startCapture()
        defer { _ = opening.stopCapture(session: 1) }

        let muteWait = opening.startLiveInputWait()
        let waitTask = Task { @MainActor in await opening.awaitLiveInputWait(muteWait, timeout: .seconds(60)) }
        let sleepEntered = await sleepControl.waitForSleepStarted(timeout: .seconds(5), description: "mute wait entry")
        XCTAssertTrue(sleepEntered)
        muted = true
        openingCenter.post(name: AVAudioApplication.inputMuteStateChangeNotification, object: nil)
        let muteOutcome = await awaitTask(waitTask, timeout: .seconds(5), description: "mute wakeup")
        XCTAssertEqual(muteOutcome, .skippedMuted, "inputMuteStateChangeNotification must wake blocked liveInputWaiters immediately")
        muted = false

        externalActive = true
        openingCenter.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        await waitForCondition(timeout: 3) { opening.activeAudioUnitGeneration == nil }
        XCTAssertNil(opening.activeAudioUnitGeneration, "Interruption began must stop VPIO immediately")
        XCTAssertFalse(RTCAudioSession.sharedInstance().isActive, "Interruption began must release RTCAudioSession")

        openingCenter.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                AVAudioSessionInterruptionOptionKey: UInt(0),
            ]
        )
        let handled = await lifecycleEvents.next(timeout: .seconds(5), description: "external interruption ended")
        XCTAssertEqual(handled, .interruptionEnded)
        XCTAssertNil(opening.activeAudioUnitGeneration, "Interruption ended without .shouldResume must not reclaim VPIO")
        XCTAssertFalse(RTCAudioSession.sharedInstance().isActive)

        // Media services reset and ensureRunning after yielding must also stay released even after external audio stops.
        externalActive = false
        openingCenter.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        let resetHandled = await lifecycleEvents.next(timeout: .seconds(5), description: "media services reset while yielded")
        XCTAssertEqual(resetHandled, .mediaServicesReset)
        XCTAssertNil(opening.activeAudioUnitGeneration, "mediaServicesWereReset must not revive a yielded OpeningVoiceAudio")
        XCTAssertFalse(opening.ensureRunning(), "ensureRunning must return false while yielded to external media")
        XCTAssertFalse(RTCAudioSession.sharedInstance().isActive)

        // 4. SocketOpeningAudio also wakes blocked liveInputWaiters immediately on inputMuteStateChange.
        let socketCenter = NotificationCenter()
        let socketSleep = ControllableSleep()
        defer { socketSleep.releaseAll() }
        var socketMuted = false
        let socketAudio = SocketOpeningAudio(
            session: 2,
            zeroInputRecoveryEnabled: true,
            notificationCenter: socketCenter,
            sleep: { try await socketSleep.sleep($0) },
            isInputMuted: { socketMuted }
        )
        defer { _ = socketAudio.stopCapture(session: 2) }
        let socketWaitTask = Task { @MainActor in await socketAudio.waitForLiveInput(timeout: .seconds(60)) }
        let socketSleepEntered = await socketSleep.waitForSleepStarted(timeout: .seconds(5), description: "socket mute wait entry")
        XCTAssertTrue(socketSleepEntered)
        socketMuted = true
        socketCenter.post(name: AVAudioApplication.inputMuteStateChangeNotification, object: nil)
        let socketMuteOutcome = await awaitTask(socketWaitTask, timeout: .seconds(5), description: "socket mute wakeup")
        XCTAssertEqual(socketMuteOutcome, .skippedMuted, "SocketOpeningAudio must wake waiters immediately when muted")
    }

    func testVoiceSocketLinkInterruptionStopsTapWithoutReclaimAndPolicyBlocksBackgroundReclaim() async throws {
        // Pure policy boundary checks for background/external audio recovery denial.
        XCTAssertEqual(
            VoiceAudioInterruptionPolicy.onEnded(
                hasOptionsKey: true,
                shouldResume: false,
                interruptedByExternalAudio: true,
                otherAudioPlaying: false,
                secondaryAudioSilenced: false,
                inBackground: false,
                hasActiveBackgroundGrant: false
            ),
            .stayReleased(reason: "system did not request resume")
        )
        XCTAssertEqual(
            VoiceAudioInterruptionPolicy.onEnded(
                hasOptionsKey: true,
                shouldResume: true,
                interruptedByExternalAudio: true,
                otherAudioPlaying: false,
                secondaryAudioSilenced: false,
                inBackground: true,
                hasActiveBackgroundGrant: false
            ),
            .stayReleased(reason: "background without active recording grant")
        )
        XCTAssertEqual(
            VoiceAudioInterruptionPolicy.onEnded(
                hasOptionsKey: true,
                shouldResume: true,
                interruptedByExternalAudio: false,
                otherAudioPlaying: false,
                secondaryAudioSilenced: false,
                inBackground: false,
                hasActiveBackgroundGrant: false
            ),
            .allowRecovery
        )

        // Real VoiceSocketLink audio engine interruption stops tap and refuses reclaim when shouldResume is absent.
        let center = NotificationCenter()
        var externalActive = false
        let link = VoiceSocketLink(
            adapter: MinimalSocketAdapter(),
            notificationCenter: center,
            isInBackground: { false },
            isExternalAudioActive: { externalActive },
            playbackWatchdogGrace: 0.2,
            onEvent: { _ in },
            onClosed: { _ in }
        )
        defer { link.close() }
        let capture = try XCTUnwrap(try link.startSocketOpeningCapture(session: 1))
        defer { _ = capture.stopCapture(session: 1) }

        externalActive = true
        center.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        XCTAssertFalse(link.tapInstalled, "Audio interruption began must remove VoiceSocketLink's microphone tap immediately")

        center.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                AVAudioSessionInterruptionOptionKey: UInt(0),
            ]
        )
        XCTAssertTrue(link.yieldedToExternalMedia)
        XCTAssertFalse(link.audioStarted)
        XCTAssertFalse(link.tapInstalled, "Interruption ended without .shouldResume must not reinstall the microphone tap")
        XCTAssertFalse(link.ensureSocketOpeningCaptureRunning(capture), "ensureRunning must stay false after external interruption yield")
    }

    func testGeminiHandshakeSuspendYieldThenCompleteAndEnsureRunningNeverReviveMic() async throws {
        // Deterministic ordering: suspend inside VoiceSocketLink.connect() handshake -> yield microphone
        // to external media -> release handshake to succeed -> verify neither connect completion,
        // onEnsureRunning, mediaServicesWereReset, nor interruptionEnded revives recording.
        let center = NotificationCenter()
        let handshakeEntered = TestSignal()
        let releaseHandshake = TestSignal()
        var externalActive = false
        var sessionCreatedEvents = 0

        let adapter = MinimalSocketAdapter(onHandshake: {
            handshakeEntered.signal()
            _ = await releaseHandshake.wait(timeout: .seconds(5), description: "release suspended Gemini handshake")
        })
        let link = VoiceSocketLink(
            adapter: adapter,
            notificationCenter: center,
            isInBackground: { true },
            isExternalAudioActive: { externalActive },
            playbackWatchdogGrace: 0.2,
            onEvent: { event in
                if event["type"] as? String == "session.created" { sessionCreatedEvents += 1 }
            },
            onClosed: { _ in }
        )
        defer { releaseHandshake.signal(); link.close() }

        let capture = try XCTUnwrap(try link.startSocketOpeningCapture(session: 1))
        defer { _ = capture.stopCapture(session: 1) }
        XCTAssertTrue(link.audioStarted)

        let connectTask = Task { @MainActor () -> String in
            do {
                try await link.connect(secret: "fixture-secret", base: nil, microphone: true, direct: false)
                return "connected"
            } catch is CancellationError {
                return "cancelled"
            } catch {
                return "other:\(error)"
            }
        }

        let suspended = await handshakeEntered.wait(timeout: .seconds(5), description: "Gemini handshake suspended")
        XCTAssertTrue(suspended)

        // External media takes over while the WebSocket handshake is still in flight.
        externalActive = true
        center.post(
            name: AVAudioSession.silenceSecondaryAudioHintNotification,
            object: nil,
            userInfo: [AVAudioSessionSilenceSecondaryAudioHintTypeKey: AVAudioSession.SilenceSecondaryAudioHintType.begin.rawValue]
        )
        XCTAssertTrue(link.yieldedToExternalMedia, "External media hint must mark the link yielded")
        XCTAssertFalse(link.audioStarted, "External media hint must stop audio capture immediately")
        XCTAssertFalse(link.tapInstalled, "External media hint must remove the microphone tap immediately")

        // Now let the in-flight handshake succeed.
        releaseHandshake.signal()
        let connectOutcome = await awaitTask(connectTask, timeout: .seconds(5), description: "suspended connect completion")
        XCTAssertEqual(connectOutcome, "cancelled", "Handshake completing after external media yield must abort without reviving recording")
        XCTAssertEqual(sessionCreatedEvents, 0, "Yielded handshake completion must not emit session.created")
        XCTAssertFalse(link.audioStarted, "Handshake completion must not reactivate audio after yield")
        XCTAssertFalse(link.tapInstalled, "Handshake completion must not reinstall the microphone tap")

        // TalkActivity's post-connect ensureRunning check and later system resets must not revive recording either.
        externalActive = false
        XCTAssertFalse(link.ensureSocketOpeningCaptureRunning(capture), "onEnsureRunning must not revive a yielded socket capture")
        center.post(name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        center.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                AVAudioSessionInterruptionOptionKey: UInt(0),
            ]
        )
        XCTAssertFalse(link.audioStarted)
        XCTAssertFalse(link.tapInstalled)
        XCTAssertTrue(link.yieldedToExternalMedia)
    }

    func testSwitchToFastVoiceReleasesStandardCaptureBeforeNextStart() async throws {
        let isolated = try IsolatedTestStorage(prefix: "voice-mode-switch")
        defer { try? isolated.tearDown() }
        let h = VoiceHarness(storage: isolated.storage)
        defer { h.voice.stop() }
        await h.liveTalk()
        h.voice.selectMode(fast: false)
        XCTAssertTrue(h.voice.isOn)
        XCTAssertEqual(h.microphone, [true])
        h.voice.selectMode(fast: true)
        XCTAssertTrue(h.voice.fastVoiceEnabled)
        XCTAssertFalse(h.voice.isOn)
        XCTAssertTrue(h.link.releasedAudioCapture)
        XCTAssertEqual(h.microphone, [true, false])
    }

    func testSwitchToFastVoiceReleasesMicAndLetsGeminiTaskFinish() async throws {
        try await checkGeminiTaskAudioYield(switchMode: true)
    }

    func testExternalMediaDuringRunningGeminiTaskYieldsMicWithoutCancellingTaskAndStopZeroArgRefWorks() async throws {
        try await checkGeminiTaskAudioYield(switchMode: false)
    }

    private func checkGeminiTaskAudioYield(switchMode: Bool) async throws {
        let isolated = try IsolatedTestStorage(prefix: "voice-gemini-external-yield")
        defer { try? isolated.tearDown() }
        try ModelKeys.save("test-gemini-placeholder", for: .gemini, storage: isolated.storage)
        VoiceDirect.set(.gemini, on: true, explicit: true, storage: isolated.storage)

        let center = NotificationCenter()
        let time = FakeTime()
        let executor = ControllableVoiceTaskExecutor()
        var mic: [Bool] = []
        var activeLink: FakeConnection?

        let voice = VoiceModel(
            clearTap: { _, _, _ in .clear },
            phoneTool: { _, _, _ in ("ok", false, nil) },
            holdMicrophone: { mic.append($0) },
            readyCue: {},
            connection: { onEvent, onClosed in
                let link = FakeConnection()
                link.onEvent = onEvent
                link.onClosed = onClosed
                activeLink = link
                return link
            },
            time: time.clock,
            recentAppAudio: { nil },
            localExecutor: executor,
            storage: isolated.storage,
            audioNotificationCenter: center
        )
        defer {
            executor.release.signal()
            voice.stop()
        }

        await voice.start(microphone: true)
        let link = try XCTUnwrap(activeLink)
        link.play(["type": "session.created"])
        XCTAssertEqual(mic, [true])

        link.playToolCall("call-gemini-media", VoiceDirect.delegatePhoneTask, arguments: #"{"goal":"Open Notes"}"#, responseID: "r1")
        let startedTask = await executor.entered.wait(timeout: .seconds(5), description: "Gemini local delegation started")
        XCTAssertTrue(startedTask)
        XCTAssertEqual(voice.calls.first?.state, .running)
        XCTAssertFalse(link.releasedAudioCapture)

        if switchMode {
            voice.selectMode(fast: true)
        } else {
            // External media interrupts while the Gemini task is actively executing.
            center.post(
                name: AVAudioSession.interruptionNotification,
                object: nil,
                userInfo: [
                    AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue,
                    AVAudioSessionInterruptionReasonKey: AVAudioSession.InterruptionReason.default.rawValue,
                ]
            )
            // A follow-up secondary-audio hint after mic is already yielded must also not disturb the running task.
            center.post(
                name: AVAudioSession.silenceSecondaryAudioHintNotification,
                object: nil,
                userInfo: [AVAudioSessionSilenceSecondaryAudioHintTypeKey: AVAudioSession.SilenceSecondaryAudioHintType.begin.rawValue]
            )
        }

        XCTAssertTrue(link.releasedAudioCapture, "Yielding audio must release capture immediately even while preserving a running task")
        XCTAssertEqual(link.remoteVolume, 0, "Yielding audio must mute remote voice playback immediately")
        XCTAssertEqual(mic, [true, false], "Yielding audio must release microphone hold immediately")
        XCTAssertEqual(executor.cancelCount, 0, "Yielding audio must not cancel an actively running Gemini task")
        XCTAssertEqual(executor.resetCount, 0, "Yielding audio must not reset the local executor while a task is running")
        XCTAssertEqual(voice.calls.first?.state, .running, "Running Gemini task must stay .running instead of being marked .failed")
        XCTAssertEqual(voice.phase, .thinking)
        XCTAssertFalse(link.closed, "Session stays open silently until the preserved task finishes")

        // Let the preserved Gemini task finish cleanly.
        executor.release.signal()
        await waitForCondition(timeout: 5) { voice.calls.first?.state == .done && !voice.isOn }
        XCTAssertEqual(voice.calls.first?.state, .done, "Preserved Gemini task must complete as .done after audio yield")
        XCTAssertEqual(voice.calls.first?.output, "Opened Notes")
        XCTAssertFalse(voice.isOn, "Yielded session must close cleanly once its running task finishes")
        XCTAssertTrue(link.closed)
        XCTAssertEqual(mic, [true, false], "Microphone must never be reclaimed after task completion")
        XCTAssertFalse(link.sent.contains { $0["type"] as? String == "response.create" },
                       "Finishing the task must not resume playback")

        guard !switchMode else { return }

        // 2. Non-audio / already-released state ignores external audio notifications cleanly.
        center.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        XCTAssertEqual(mic, [true, false])
        XCTAssertEqual(voice.calls.first?.state, .done)

        // 3. Zero-argument `voice.stop` function reference remains compatible with `TalkBar(end: voice.stop)`.
        let stopStorage = try IsolatedTestStorage(prefix: "voice-stop-ref")
        defer { try? stopStorage.tearDown() }
        let stopHarness = VoiceHarness(storage: stopStorage.storage)
        await stopHarness.talk()
        let endTalk: @MainActor () -> Void = stopHarness.voice.stop
        endTalk()
        XCTAssertFalse(stopHarness.voice.isOn, "Zero-argument voice.stop reference must end an active talk cleanly")
        XCTAssertTrue(stopHarness.link.closed)
        XCTAssertEqual(stopHarness.microphone, [true, false])
    }
}
