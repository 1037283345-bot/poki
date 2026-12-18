import AVFoundation
import WebRTC
import UIKit
import XCTest
@testable import Poki

@MainActor
private final class StubFastVoiceAudioSessionAdapter: FastVoiceAudioSessionAdapter {
    func requestRecordingAccess() async -> Bool { true }
    var configureCount = 0
    var beforeConfigure: (() -> Void)?
    var deactivateNotifyingOthersCount = 0
    var sessionState = VoiceAudioSessionPolicy.SessionAudioState.idle

    func configureForCapture() throws {
        beforeConfigure?()
        configureCount += 1
    }

    func deactivateNotifyingOthers() {
        deactivateNotifyingOthersCount += 1
    }

    func currentSessionState() -> VoiceAudioSessionPolicy.SessionAudioState {
        sessionState
    }
}

@MainActor
private final class StubFastVoiceAudioEngineAdapter: FastVoiceAudioEngineAdapter {
    var hasSustainedSilence = false
    let configurationChangeSource: AnyObject? = NSObject()
    private(set) var fail: (@MainActor (Error) -> Void)?
    var startCount = 0
    var stopCount = 0
    var requestedSampleRates: [Double] = []
    private(set) var emitPCM: (@MainActor (Data) -> Void)?

    func start(sampleRate: Double, onFailure: @escaping @MainActor (Error) -> Void, onPCM: @escaping @MainActor (Data) -> Void) throws {
        fail = onFailure
        startCount += 1
        requestedSampleRates.append(sampleRate)
        emitPCM = onPCM
    }

    func stop() {
        stopCount += 1
    }

    func push(_ data: Data) {
        emitPCM?(data)
    }
}

final class FastVoiceAudioTests: XCTestCase {
    @MainActor
    func testConfigurationChangeUsesTapHistoryAfterHardwareStops() async throws {
        let input = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let pcm = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: input, frameCapacity: 1024))
        buffer.frameLength = 1024
        buffer.floatChannelData![0].initialize(repeating: 0, count: 1024)
        let source = SystemFastVoiceAudioEngineAdapter()
        for callbacks in [48, 0] {
            let tap = source.makeTap(format: input, pcm: pcm, converter: try XCTUnwrap(AVAudioConverter(from: input, to: pcm)),
                                     fail: { XCTFail($0.localizedDescription) }, deliver: { _ in })
            let center = NotificationCenter()
            let engine = StubFastVoiceAudioEngineAdapter()
            let audio = FastVoiceAudio(sessionAdapter: StubFastVoiceAudioSessionAdapter(), engineAdapter: engine,
                                       notificationCenter: center, zeroInputWatchEnabled: false)
            let handled = TestSignal()
            var failures = 0
            audio.onAudioLifecycleEvent = { _ in handled.signal() }
            try audio.start(onPCM: { _ in }, onFailure: { _ in failures += 1; handled.signal() })
            defer { audio.stop() }
            for _ in 0..<callbacks { tap(buffer, AVAudioTime(sampleTime: 0, atRate: input.sampleRate)) }
            // The hardware is no longer running when the notification reaches the main actor.
            engine.hasSustainedSilence = source.hasSustainedSilence
            center.post(name: .AVAudioEngineConfigurationChange, object: engine.configurationChangeSource)
            guard await handled.wait(description: "configuration change") else { return }
            XCTAssertEqual(engine.startCount, callbacks == 0 ? 2 : 1)
            XCTAssertEqual(failures, callbacks == 0 ? 0 : 1)
            XCTAssertEqual(audio.isRunning, callbacks == 0)
            source.stop()
            XCTAssertFalse(source.hasSustainedSilence)
        }
    }

    @MainActor
    func testSustainedSilentCallbacksStopInsteadOfReopeningTheMicrophone() async throws {
        let engine = StubFastVoiceAudioEngineAdapter()
        let audio = FastVoiceAudio(
            sessionAdapter: StubFastVoiceAudioSessionAdapter(), engineAdapter: engine,
            zeroInputWatchEnabled: true, foregroundRoute: { "builtin" },
            sleep: { _ in }, isInputMuted: { false }
        )
        var failures = 0
        try audio.start(onPCM: { _ in }, onFailure: { _ in failures += 1 })
        defer { audio.stop() }
        engine.hasSustainedSilence = true
        engine.push(Data(repeating: 0, count: 48_000))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(engine.startCount, 1)
        XCTAssertEqual(failures, 1)
        XCTAssertFalse(audio.isRunning)
    }

    @MainActor
    func testConfigurationChangeAfterSilentRecoveryCannotRebuildAgainBeforeSpeech() async throws {
        let engine = StubFastVoiceAudioEngineAdapter()
        let center = NotificationCenter()
        let audio = FastVoiceAudio(
            sessionAdapter: StubFastVoiceAudioSessionAdapter(), engineAdapter: engine,
            notificationCenter: center, zeroInputWatchEnabled: true, foregroundRoute: { "builtin" },
            sleep: { _ in }, isInputMuted: { false }
        )
        try audio.start { _ in }
        defer { audio.stop() }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(engine.startCount, 2)
        center.post(name: .AVAudioEngineConfigurationChange, object: engine.configurationChangeSource)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(engine.startCount, 2)
        XCTAssertFalse(audio.isRunning)
    }

    @MainActor
    func testKeepAlivePreservesRecordingBufferPreference() throws {
        let session = AVAudioSession.sharedInstance()
        let previous = session.preferredIOBufferDuration
        let keeper = KeepAlive()
        defer {
            keeper.stop()
            try? session.setPreferredIOBufferDuration(previous)
        }
        try session.setPreferredIOBufferDuration(0.02)
        let recordingPreference = session.preferredIOBufferDuration
        try keeper.start()
        XCTAssertEqual(session.preferredIOBufferDuration, recordingPreference, accuracy: 0.0001)
    }

    @MainActor
    func testNewCaptureReleasesPreviousEngineAndSessionBeforeConfiguring() throws {
        let oldSession = StubFastVoiceAudioSessionAdapter()
        let oldEngine = StubFastVoiceAudioEngineAdapter()
        let old = FastVoiceAudio(sessionAdapter: oldSession, engineAdapter: oldEngine)
        let session = StubFastVoiceAudioSessionAdapter()
        let next = FastVoiceAudio(sessionAdapter: session, engineAdapter: StubFastVoiceAudioEngineAdapter())
        defer { old.stop(); next.stop() }
        try old.start { _ in }
        let stops = oldEngine.stopCount
        session.beforeConfigure = {
            XCTAssertFalse(old.isRunning)
            XCTAssertGreaterThan(oldEngine.stopCount, stops)
            XCTAssertEqual(oldSession.deactivateNotifyingOthersCount, 1)
        }
        try next.start { _ in }
        old.stop()
        XCTAssertTrue(next.isRunning)
        XCTAssertEqual(oldSession.deactivateNotifyingOthersCount, 1)
    }

    @MainActor
    func testSilentRebuildCoolsDownAcrossQuickRestarts() async throws {
        let engine = StubFastVoiceAudioEngineAdapter()
        let audio = FastVoiceAudio(
            sessionAdapter: StubFastVoiceAudioSessionAdapter(), engineAdapter: engine,
            zeroInputWatchEnabled: true, foregroundRoute: { "builtin" },
            sleep: { _ in }, isInputMuted: { false }
        )
        defer { audio.stop() }
        try audio.start { _ in }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(engine.startCount, 2)
        audio.stop()
        try audio.start { _ in }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(engine.startCount, 3, "A quick retry can start normally but must not rebuild again")
    }

    func testVoiceAudioSessionPolicyYieldsToExternalMediaAndNeverReclaimsWithoutResume() {
        var policy = VoiceAudioSessionPolicy()
        let externalPlaying = VoiceAudioSessionPolicy.SessionAudioState(
            isOtherAudioPlaying: true,
            secondaryAudioShouldBeSilencedHint: false
        )
        let secondaryHint = VoiceAudioSessionPolicy.SessionAudioState(
            isOtherAudioPlaying: false,
            secondaryAudioShouldBeSilencedHint: true
        )

        XCTAssertEqual(policy.handleInterruptionBegan(sessionState: externalPlaying), .releaseSession)
        XCTAssertTrue(policy.yieldedToExternalMedia)
        XCTAssertFalse(policy.shouldAllowEngineConfigurationRestart(sessionState: .idle))

        // Even after external playback stops, an ended notification without .shouldResume must not reclaim.
        XCTAssertEqual(
            policy.handleInterruptionEnded(optionsRawValue: nil, sessionState: .idle),
            .remainReleased
        )
        XCTAssertEqual(
            policy.handleInterruptionEnded(optionsRawValue: 0, sessionState: .idle),
            .remainReleased
        )

        // If external media is still active, even .shouldResume must be refused.
        XCTAssertEqual(
            policy.handleInterruptionEnded(
                optionsRawValue: AVAudioSession.InterruptionOptions.shouldResume.rawValue,
                sessionState: externalPlaying
            ),
            .remainReleased
        )
        XCTAssertEqual(
            policy.handleInterruptionEnded(
                optionsRawValue: AVAudioSession.InterruptionOptions.shouldResume.rawValue,
                sessionState: secondaryHint
            ),
            .remainReleased
        )

        // Secondary audio hint begin yields; hint end must remain released.
        policy.reset()
        XCTAssertEqual(policy.handleSecondaryAudioHint(type: .begin), .releaseSession)
        XCTAssertTrue(policy.yieldedToExternalMedia)
        XCTAssertEqual(policy.handleSecondaryAudioHint(type: .end), .remainReleased)

        // Explicit foreground ended without external media or prior external-media yield still resumes.
        policy.reset()
        XCTAssertEqual(
            policy.handleInterruptionEnded(optionsRawValue: nil, sessionState: .idle),
            .resumeCapture
        )
        XCTAssertTrue(policy.shouldAllowEngineConfigurationRestart(sessionState: .idle))
    }

    @MainActor
    func testOpeningVoiceAudioWakesLiveInputWaitImmediatelyOnMidWaitMute() async throws {
        let center = NotificationCenter()
        var muted = false
        let audio = OpeningVoiceAudio(
            session: 1,
            playReadyChime: false,
            zeroInputRecoveryEnabled: true,
            notificationCenter: center,
            sleep: { _ in try await Task.sleep(for: .seconds(30)) },
            isInputMuted: { muted },
            isInBackground: { false },
            renderAudioUnitInput: { _, _, _, _, _, frames, bufferList in
                if let data = bufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Int16.self) {
                    data.update(repeating: 0, count: Int(frames))
                }
                return noErr
            }
        )
        try audio.startCapture()
        defer { _ = audio.stopCapture(session: 1) }

        let wait = audio.startLiveInputWait()
        let resultTask = Task { @MainActor in
            await audio.awaitLiveInputWait(wait, timeout: .seconds(8))
        }
        await Task.yield()

        muted = true
        center.post(name: AVAudioApplication.inputMuteStateChangeNotification, object: nil)

        let outcome = await resultTask.value
        XCTAssertEqual(outcome, .skippedMuted)
    }

    @MainActor
    func testSocketOpeningAudioWakesLiveInputWaitImmediatelyOnMidWaitMute() async {
        let center = NotificationCenter()
        var muted = false
        let audio = SocketOpeningAudio(
            session: 1,
            zeroInputRecoveryEnabled: true,
            notificationCenter: center,
            sleep: { _ in try await Task.sleep(for: .seconds(30)) },
            isInputMuted: { muted },
            isInBackground: { false }
        )
        defer { _ = audio.stopCapture(session: 1) }

        let resultTask = Task { @MainActor in
            await audio.waitForLiveInput(timeout: .seconds(8))
        }
        await Task.yield()

        muted = true
        center.post(name: AVAudioApplication.inputMuteStateChangeNotification, object: nil)

        let outcome = await resultTask.value
        XCTAssertEqual(outcome, .skippedMuted)
    }

    @MainActor
    func testOpeningVoiceAudioYieldsToExternalMediaAndSkipsRestartOnInterruptionEnded() async throws {
        let session = RTCAudioSession.sharedInstance()
        let center = NotificationCenter()
        var externalMediaPlaying = false
        let ended = expectation(description: "Handled interruption end")
        var handledTriggers: [OpeningAudioRecoveryPolicy.RestartTrigger] = []

        let audio = OpeningVoiceAudio(
            session: 1,
            playReadyChime: false,
            zeroInputRecoveryEnabled: true,
            notificationCenter: center,
            isInputMuted: { false },
            isInBackground: { false },
            isExternalAudioActive: { externalMediaPlaying },
            // Keep the live-input waiter pending until the interruption releases it.
            renderAudioUnitInput: { _, _, _, _, _, frames, bufferList in
                if let data = bufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Int16.self) {
                    data.update(repeating: 0, count: Int(frames))
                }
                return noErr
            },
            onLifecycleHandled: { trigger in
                handledTriggers.append(trigger)
                if trigger == .interruptionEnded { ended.fulfill() }
            }
        )
        try audio.startCapture()
        defer { _ = audio.stopCapture(session: 1) }

        XCTAssertNotNil(audio.activeAudioUnitGeneration)
        XCTAssertTrue(session.isActive)

        // External video/music starts playing and interrupts the session.
        let wait = audio.startLiveInputWait()
        externalMediaPlaying = true
        center.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        let result = await audio.awaitLiveInputWait(wait, timeout: .seconds(5))
        XCTAssertEqual(result, .stopped)

        XCTAssertNil(audio.activeAudioUnitGeneration, "Interruption began must stop VPIO immediately")
        XCTAssertFalse(session.isActive, "Interruption began must release RTCAudioSession")
        XCTAssertTrue(audio.isYieldedToExternalAudio)

        // Interruption ended while external media is still playing must not reclaim VPIO.
        center.post(
            name: AVAudioSession.interruptionNotification,
            object: nil,
            userInfo: [
                AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue,
            ]
        )
        await fulfillment(of: [ended], timeout: 5)
        XCTAssertTrue(audio.isYieldedToExternalAudio)

        XCTAssertNil(audio.activeAudioUnitGeneration, "Interruption ended with external media active must not restart VPIO")
        XCTAssertFalse(session.isActive)
        XCTAssertEqual(handledTriggers, [.interruptionEnded])
    }

    @MainActor
    func testFastVoiceAudioLifecycleReleasesSessionOnStopAndExternalMediaWithoutLatePCM() async throws {
        let center = NotificationCenter()
        let session = StubFastVoiceAudioSessionAdapter()
        let engine = StubFastVoiceAudioEngineAdapter()
        let audio = FastVoiceAudio(
            sessionAdapter: session,
            engineAdapter: engine,
            notificationCenter: center,
            zeroInputWatchEnabled: true,
            sleep: { _ in try await Task.sleep(for: .seconds(30)) },
            isInputMuted: { false }
        )

        var received: [Data] = []
        var externalInterruptions = 0
        audio.onExternalMediaInterruption = { externalInterruptions += 1 }

        try audio.start { received.append($0) }
        XCTAssertTrue(audio.isRunning)
        XCTAssertEqual(session.configureCount, 1)
        XCTAssertEqual(engine.requestedSampleRates, [16_000])

        let waitTask = Task { @MainActor in
            await audio.waitForLiveInput(timeout: .seconds(8))
        }
        await Task.yield()

        // Zero PCM does not resolve live input; non-zero PCM resolves immediately.
        let silentFrame = Data(repeating: 0, count: 64)
        engine.push(silentFrame)
        XCTAssertFalse(audio.hasObservedNonZeroInput)

        var sample = Int16(420).littleEndian
        let speechFrame = Data(bytes: &sample, count: MemoryLayout<Int16>.size)
        engine.push(speechFrame)
        XCTAssertTrue(audio.hasObservedNonZeroInput)
        let waitOutcome = await waitTask.value
        XCTAssertEqual(waitOutcome, .live)
        XCTAssertEqual(received, [silentFrame, speechFrame])

        // Stop releases audio session once (idempotent) and drops late PCM callbacks.
        audio.stop()
        audio.stop()
        XCTAssertFalse(audio.isRunning)
        XCTAssertEqual(session.deactivateNotifyingOthersCount, 1)
        engine.push(speechFrame)
        XCTAssertEqual(received.count, 2)

        // Restart and verify external media secondary-audio hint immediately yields and notifies.
        try audio.start { received.append($0) }
        XCTAssertTrue(audio.isRunning)
        center.post(
            name: AVAudioSession.silenceSecondaryAudioHintNotification,
            object: nil,
            userInfo: [
                AVAudioSessionSilenceSecondaryAudioHintTypeKey:
                    AVAudioSession.SilenceSecondaryAudioHintType.begin.rawValue,
            ]
        )
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertFalse(audio.isRunning)
        XCTAssertEqual(session.deactivateNotifyingOthersCount, 2)
        XCTAssertEqual(externalInterruptions, 1)
        engine.push(speechFrame)
        XCTAssertEqual(received.count, 2)
    }

    func testTapPeakIncludesOtherChannelsAndFullScaleNegativeSamples() throws {
        for type in [AVAudioCommonFormat.pcmFormatFloat32, .pcmFormatInt16, .pcmFormatInt32] {
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: type, sampleRate: 48_000, channels: 2, interleaved: false))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2))
            buffer.frameLength = 2
            for channel in 0..<2 {
                buffer.floatChannelData?[channel].initialize(repeating: 0, count: 2)
                buffer.int16ChannelData?[channel].initialize(repeating: 0, count: 2)
                buffer.int32ChannelData?[channel].initialize(repeating: 0, count: 2)
            }
            XCTAssertEqual(SystemFastVoiceAudioEngineAdapter.inputPeak(buffer), 0)
            buffer.floatChannelData?[1][1] = -1
            buffer.int16ChannelData?[1][1] = .min
            buffer.int32ChannelData?[1][1] = .min
            XCTAssertEqual(SystemFastVoiceAudioEngineAdapter.inputPeak(buffer), 1)
        }
    }

    @MainActor
    func testSilentForegroundRebuildPreservesWaitAndRejectsOldTap() async throws {
        let session = StubFastVoiceAudioSessionAdapter()
        let engine = StubFastVoiceAudioEngineAdapter()
        let audio = FastVoiceAudio(
            sessionAdapter: session, engineAdapter: engine, zeroInputWatchEnabled: true,
            foregroundRoute: { "builtin" },
            sleep: { duration in
                if duration == .milliseconds(1500) { return }
                XCTAssertEqual(duration, .seconds(8))
                try await Task.sleep(for: .seconds(3))
            }, isInputMuted: { false }
        )
        var received: [Data] = []
        try audio.start { received.append($0) }
        defer { audio.stop() }
        let stale = try XCTUnwrap(engine.emitPCM)
        engine.push(Data([0, 0]))
        let wait = Task { await audio.waitForLiveInput() }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(engine.startCount, 2)
        XCTAssertEqual(session.configureCount, 1)
        XCTAssertEqual(session.deactivateNotifyingOthersCount, 0)
        stale(Data([2, 0]))
        XCTAssertFalse(audio.hasObservedNonZeroInput)
        engine.push(Data([1, 0]))
        let result = await wait.value
        XCTAssertEqual(result, .live)
        XCTAssertEqual(received, [Data([0, 0]), Data([1, 0])])
    }

    @MainActor
    func testSilentRecoverySkipsUnsafeOrLiveCapture() async throws {
        for change in ["background", "route", "transient", "inactive", "muted", "playing", "live", "stopped"] {
            let center = NotificationCenter()
            let session = StubFastVoiceAudioSessionAdapter()
            let engine = StubFastVoiceAudioEngineAdapter()
            var route: String? = "builtin"
            var muted = false
            let audio = FastVoiceAudio(
                sessionAdapter: session, engineAdapter: engine, notificationCenter: center, zeroInputWatchEnabled: true,
                foregroundRoute: { route }, sleep: { _ in }, isInputMuted: { muted }
            )
            try audio.start { _ in }
            defer { audio.stop() }
            switch change {
            case "background": route = nil
            case "route": route = "headset"
            case "transient":
                route = "headset"
                center.post(name: AVAudioSession.routeChangeNotification, object: nil)
                route = "builtin"
            case "inactive":
                center.post(name: UIApplication.willResignActiveNotification, object: nil)
            case "muted": muted = true
            case "playing": session.sessionState = .init(isOtherAudioPlaying: true, secondaryAudioShouldBeSilencedHint: false)
            case "live": engine.push(Data([1, 0]))
            default: audio.stop()
            }
            try await Task.sleep(for: .milliseconds(20))
            XCTAssertEqual(engine.startCount, 1, change)
        }
    }

    @MainActor
    func testConversionFailureReleasesCaptureOnceAndCannotStopTheNextRecording() throws {
        let session = StubFastVoiceAudioSessionAdapter()
        let engine = StubFastVoiceAudioEngineAdapter()
        let audio = FastVoiceAudio(sessionAdapter: session, engineAdapter: engine)
        var codes: [Int] = []
        try audio.start(onPCM: { _ in }, onFailure: { codes.append(($0 as NSError).code) })
        let previousFailure = try XCTUnwrap(engine.fail)
        let error = NSError(domain: NSOSStatusErrorDomain, code: -50)
        previousFailure(error)
        XCTAssertFalse(audio.isRunning)
        XCTAssertNotNil(audio.failureSnapshot)
        XCTAssertEqual(session.deactivateNotifyingOthersCount, 1)
        try audio.start(onPCM: { _ in }, onFailure: { codes.append(($0 as NSError).code) })
        defer { audio.stop() }
        previousFailure(error)
        XCTAssertNil(audio.failureSnapshot)
        XCTAssertTrue(audio.isRunning)
        XCTAssertEqual(codes, [-50])
    }

    @MainActor
    func testFastVoiceAudioIdleConfigChangeRestartsWithoutExternalMediaYield() async throws {
        let center = NotificationCenter()
        let session = StubFastVoiceAudioSessionAdapter()
        let engine = StubFastVoiceAudioEngineAdapter()
        let audio = FastVoiceAudio(
            sessionAdapter: session,
            engineAdapter: engine,
            notificationCenter: center,
            zeroInputWatchEnabled: false,
            isInputMuted: { false }
        )

        var externalInterruptions = 0
        audio.onExternalMediaInterruption = { externalInterruptions += 1 }
        try audio.start { _ in }
        XCTAssertEqual(engine.startCount, 1)

        center.post(name: .AVAudioEngineConfigurationChange, object: NSObject())
        await Task.yield()
        XCTAssertEqual(engine.startCount, 1, "A different engine must not restart microphone capture")

        // Transient configuration change under idle session state (e.g. WeChat / keyboard audio init)
        // must restart the engine in place without deactivating the session or notifying external-media yield.
        center.post(name: .AVAudioEngineConfigurationChange, object: engine.configurationChangeSource)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertTrue(audio.isRunning)
        XCTAssertEqual(engine.startCount, 2)
        XCTAssertEqual(session.deactivateNotifyingOthersCount, 0)
        XCTAssertEqual(externalInterruptions, 0)

        // Configuration change while external media is actually active yields cleanly.
        session.sessionState = VoiceAudioSessionPolicy.SessionAudioState(
            isOtherAudioPlaying: true,
            secondaryAudioShouldBeSilencedHint: false
        )
        center.post(name: .AVAudioEngineConfigurationChange, object: engine.configurationChangeSource)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertFalse(audio.isRunning)
        XCTAssertEqual(session.deactivateNotifyingOthersCount, 1)
        XCTAssertEqual(externalInterruptions, 1)
    }

    @MainActor
    func testFastVoiceAudioStopsRestartStormOnRepeatedConfigurationChanges() async throws {
        let center = NotificationCenter()
        let session = StubFastVoiceAudioSessionAdapter()
        let engine = StubFastVoiceAudioEngineAdapter()
        let audio = FastVoiceAudio(
            sessionAdapter: session,
            engineAdapter: engine,
            notificationCenter: center,
            zeroInputWatchEnabled: false,
            isInputMuted: { false }
        )

        var failures = 0
        try audio.start(onPCM: { _ in }, onFailure: { _ in failures += 1 })
        XCTAssertEqual(engine.startCount, 1)

        engine.push(Data([1, 0]))
        for _ in 0..<4 {
            center.post(name: .AVAudioEngineConfigurationChange, object: engine.configurationChangeSource)
            try await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertFalse(audio.isRunning, "A configuration-change storm must stop capture instead of looping forever")
        XCTAssertEqual(engine.startCount, 4, "At most 3 restarts are allowed inside the 2s storm window")
        XCTAssertEqual(failures, 1)
        XCTAssertEqual(session.deactivateNotifyingOthersCount, 1)
    }

    @MainActor
    func testFastVoiceAudioKeepsSilentRecoveryArmedAcrossCategoryChange() async throws {
        let center = NotificationCenter()
        let session = StubFastVoiceAudioSessionAdapter()
        let engine = StubFastVoiceAudioEngineAdapter()
        var route = "builtin:24000"
        let audio = FastVoiceAudio(
            sessionAdapter: session,
            engineAdapter: engine,
            notificationCenter: center,
            zeroInputWatchEnabled: true,
            foregroundRoute: { route },
            sleep: { _ in try await Task.sleep(for: .milliseconds(30)) },
            isInputMuted: { false }
        )

        try audio.start { _ in }
        defer { audio.stop() }
        XCTAssertEqual(engine.startCount, 1)

        // Category transitions from Standard Voice (.voiceChat 24kHz) to Fast Voice (.default 48kHz)
        // emit .categoryChange; recovery must adopt the settled route and rebuild a silent engine once.
        route = "builtin:48000"
        center.post(
            name: AVAudioSession.routeChangeNotification,
            object: nil,
            userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.categoryChange.rawValue]
        )
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(engine.startCount, 2)
    }
}
