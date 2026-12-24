// Adapted from pull request #61 (commit deab77e3, native/ios-app/Poki/Voice/GrokVoiceLink.swift,
// by xiaweiyi713), under this repository's AGPL-3.0-only license.
// Changed: extracted the provider-agnostic WebSocket and AVAudioEngine PCM transport behind
// VoiceSocketAdapter, moved microphone capture to 16 kHz Int16 mono PCM with voice processing enabled
// before graph wiring, added a 16 kHz opening PCM ring buffer with ordered 20-40 ms flush and
// dictation recovery handoff, and kept hardware echo cancellation active for barge-in while Poki speaks.
import AVFoundation
import Foundation
import UIKit

struct VoiceSocketControls {
    var playPCM16LE: @MainActor (Data) -> Void
    var clearPlayback: @MainActor () -> Void
    var emitEvent: @MainActor ([String: Any]) -> Void
    /// Emits a synthetic confirmation asynchronously after the client event's wire frames enqueue.
    var emitEventAfterSend: @MainActor ([String: Any]) -> Void
    /// Moves the talk to a new connection, for an adapter whose server ends connections before talks.
    var reconnect: @MainActor () -> Void = {}

    init(
        playPCM16LE: @escaping @MainActor (Data) -> Void,
        clearPlayback: @escaping @MainActor () -> Void,
        emitEvent: @escaping @MainActor ([String: Any]) -> Void,
        emitEventAfterSend: (@MainActor ([String: Any]) -> Void)? = nil,
        reconnect: @escaping @MainActor () -> Void = {}
    ) {
        self.playPCM16LE = playPCM16LE
        self.clearPlayback = clearPlayback
        self.emitEvent = emitEvent
        self.emitEventAfterSend = emitEventAfterSend ?? { event in
            Task { @MainActor in emitEvent(event) }
        }
        self.reconnect = reconnect
    }
}

@MainActor
protocol VoiceSocketAdapter: AnyObject {
    var inputSampleRate: Double { get }
    var outputSampleRate: Double { get }
    func makeRequest(secret: String) throws -> URLRequest
    func handshake(send: (String) async throws -> Void,
                   receive: () async throws -> [String: Any]) async throws
    func encodeMicrophonePCM(_ pcm16LE: Data) -> [String: Any]?
    func translateClientEvent(_ event: [String: Any], controls: VoiceSocketControls) -> [[String: Any]]
    func translateServerMessage(_ message: [String: Any], controls: VoiceSocketControls)
    /// `closeCode` is 0 and `closeReason` empty when the server sent no close frame.
    func mapConnectionError(_ error: Error, httpStatus: Int, closeCode: Int, closeReason: String, secret: String?) -> Error
    /// Whether a new connection can pick this talk up where the old one left it.
    var canResume: Bool { get }
    /// Called before the handshake of a connection that picks the talk up.
    func prepareToResume()
    /// Called once that connection carries the talk.
    func resumed(controls: VoiceSocketControls)
}

extension VoiceSocketAdapter {
    var canResume: Bool { false }
    func prepareToResume() {}
    func resumed(controls _: VoiceSocketControls) {}
    var inputSampleRate: Double { 16_000 }
    var outputSampleRate: Double { 24_000 }
}

struct VoiceSocketPlaybackQueue {
    enum Transition: Equatable {
        case started
        case stopped
        case cleared
    }

    private(set) var generation = 0
    private(set) var pendingBuffers = 0

    mutating func enqueue() -> (generation: Int, transition: Transition?) {
        let wasIdle = pendingBuffers == 0
        pendingBuffers += 1
        return (generation, wasIdle ? .started : nil)
    }

    mutating func complete(generation finished: Int) -> Transition? {
        guard finished == generation, pendingBuffers > 0 else { return nil }
        pendingBuffers -= 1
        return pendingBuffers == 0 ? .stopped : nil
    }

    mutating func clear() -> Transition {
        generation += 1
        pendingBuffers = 0
        return .cleared
    }

    mutating func invalidate() {
        generation += 1
        pendingBuffers = 0
    }
}

enum VoiceSocketFailure: LocalizedError {
    case microphone

    var errorDescription: String? {
        switch self {
        case .microphone:
            AppLocalization.text(LocalizedStringResource("Poki could not prepare the microphone for live voice."))
        }
    }
}

/// Bounded 16 kHz Int16 mono PCM pre-recording buffer for WebSocket live voice sessions.
/// Buffers speech immediately on tap before setup completes, flushes sequentially in 20-40 ms
/// (640-1280 byte) chunks once `allowSending` is granted, and hands off recorded PCM to local
/// dictation when the connection fails or times out.
final class SocketOpeningAudio: NSObject, OpeningAudioController, @unchecked Sendable {
    static let sampleRate = 16_000.0
    static let framesPerMillisecond = Int(sampleRate / 1_000)
    static let minChunkBytes = 640
    static let chunkBytes = 1_280
    static let defaultMaxBufferedSamples = Int(sampleRate) * 60
    /// 16 kHz equivalent of `OpeningAudioRecoveryPolicy.defaultZeroInputThresholds` (every 1.5 s up to 12 s).
    static let defaultZeroInputThresholds = [24_000, 48_000, 72_000, 96_000, 120_000, 144_000, 168_000, 192_000]

    private static let channelFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: true
    )!

    private enum State {
        case buffering
        case sending
        case waitingForOwner(AsyncStream<Void>.Continuation)
        case readyForDictation
        case stopped
    }

    private let session: Int
    private let maxBufferedSamples: Int
    private let lock = NSLock()
    private let notificationCenter: NotificationCenter
    private let uptime: @Sendable () -> TimeInterval
    private let sleep: @Sendable (Duration) async throws -> Void
    private let isInputMuted: @MainActor () -> Bool
    private let isInBackground: @MainActor () -> Bool
    private var recoveryPolicy: OpeningAudioRecoveryPolicy
    private var muteObserver: NSObjectProtocol?

    private var state: State = .buffering
    private var queued: [Int16] = []
    private var readIndex = 0
    private var recovery: [Int16] = []
    private var recoveryOverflow = false
    private var openingEndFrame = 0
    private var lastNonZeroOpeningFrame = 0
    private var deliveredFrames = 0
    private var confirmedFrames = 0
    private var phoneActionStarted = false
    private var remoteReplied = false
    private var openingConfirmed = false
    private var observedLiveInput = false
    private var liveInputWaiters: [UUID: AsyncStream<LiveInputWaitResult>.Continuation] = [:]

    @MainActor var onReadyToSend: (@MainActor () -> Void)?
    @MainActor var onStopEngine: (@MainActor () -> Void)?
    @MainActor var onEnsureRunning: (@MainActor () -> Bool)?
    @MainActor var onRestartZeroInput: (@MainActor () -> Bool)?

    var bufferedDuration: Duration {
        lock.withLock { .seconds(Double(queued.count - readIndex) / Self.sampleRate) }
    }

    var bufferedFrameCount: Int {
        lock.withLock { queued.count - readIndex }
    }

    var isStopped: Bool {
        lock.withLock {
            if case .stopped = state { return true }
            return false
        }
    }

    var isSending: Bool {
        lock.withLock {
            if case .sending = state { return true }
            return false
        }
    }

    var isActiveForDictation: Bool {
        lock.withLock {
            switch state {
            case .waitingForOwner, .readyForDictation: return true
            case .buffering, .sending, .stopped: return false
            }
        }
    }

    init(
        session: Int,
        maxBufferedSamples: Int = SocketOpeningAudio.defaultMaxBufferedSamples,
        zeroInputRecoveryEnabled: Bool? = nil,
        notificationCenter: NotificationCenter = .default,
        uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        isInputMuted: @escaping @MainActor () -> Bool = { AVAudioApplication.shared.isInputMuted },
        isInBackground: @escaping @MainActor () -> Bool = { UIApplication.shared.applicationState == .background }
    ) {
        self.session = session
        self.maxBufferedSamples = max(Self.chunkBytes / 2, maxBufferedSamples)
        #if targetEnvironment(simulator)
        let recoveryEnabled = zeroInputRecoveryEnabled ?? false
        #else
        let recoveryEnabled = zeroInputRecoveryEnabled ?? true
        #endif
        self.recoveryPolicy = OpeningAudioRecoveryPolicy(
            enabled: recoveryEnabled,
            thresholds: Self.defaultZeroInputThresholds
        )
        self.notificationCenter = notificationCenter
        self.uptime = uptime
        self.sleep = sleep
        self.isInputMuted = isInputMuted
        self.isInBackground = isInBackground
        super.init()
        muteObserver = notificationCenter.addObserver(
            forName: AVAudioApplication.inputMuteStateChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleInputMuteChanged()
            }
        }
    }

    deinit {
        if let muteObserver {
            notificationCenter.removeObserver(muteObserver)
        }
        let waiters = lock.withLock { () -> [AsyncStream<LiveInputWaitResult>.Continuation] in
            let pending = Array(liveInputWaiters.values)
            liveInputWaiters.removeAll()
            return pending
        }
        for waiter in waiters {
            waiter.yield(.stopped)
            waiter.finish()
        }
    }

    @MainActor func handleInputMuteChanged() {
        let muted = isInputMuted()
        let waiters: [AsyncStream<LiveInputWaitResult>.Continuation] = lock.withLock {
            recoveryPolicy.setInputMuted(muted)
            guard muted, !liveInputWaiters.isEmpty else { return [] }
            let pending = Array(liveInputWaiters.values)
            liveInputWaiters.removeAll()
            return pending
        }
        for waiter in waiters {
            waiter.yield(.skippedMuted)
            waiter.finish()
        }
    }

    func wakeLiveInputWaiters(with result: LiveInputWaitResult) {
        let waiters: [AsyncStream<LiveInputWaitResult>.Continuation] = lock.withLock {
            let pending = Array(liveInputWaiters.values)
            liveInputWaiters.removeAll()
            return pending
        }
        for waiter in waiters {
            waiter.yield(result)
            waiter.finish()
        }
    }

    func hasActiveBackgroundGrant() -> Bool {
        lock.withLock { recoveryPolicy.backgroundGrant?.isActive(at: uptime()) == true }
    }

    @MainActor func setBackgroundRecordingGrant(_ grant: BackgroundRecordingGrant?) {
        lock.withLock { recoveryPolicy.setBackgroundGrant(grant) }
    }

    @MainActor func clearBackgroundRecordingGrant(token: UUID) {
        lock.withLock { recoveryPolicy.clearBackgroundGrant(token: token) }
    }

    @MainActor func ensureRunning() -> Bool {
        guard !isStopped else { return false }
        return onEnsureRunning?() ?? true
    }

    @MainActor func waitForLiveInput(timeout: Duration = OpeningVoiceAudio.defaultLiveInputWaitTimeout) async -> LiveInputWaitResult {
        if Task.isCancelled { return .cancelled }
        let muted = isInputMuted()
        let immediateOrStream: (result: LiveInputWaitResult?, waiterID: UUID?, stream: AsyncStream<LiveInputWaitResult>?) = lock.withLock {
            if !recoveryPolicy.enabled { return (.skippedDisabled, nil, nil) }
            if muted {
                recoveryPolicy.setInputMuted(true)
                return (.skippedMuted, nil, nil)
            }
            if observedLiveInput || recoveryPolicy.hasObservedNonZeroInput { return (.live, nil, nil) }
            if case .stopped = state { return (.stopped, nil, nil) }
            let waiterID = UUID()
            let (stream, continuation) = AsyncStream<LiveInputWaitResult>.makeStream()
            liveInputWaiters[waiterID] = continuation
            return (nil, waiterID, stream)
        }
        if let immediate = immediateOrStream.result {
            return Task.isCancelled ? .cancelled : immediate
        }
        guard let waiterID = immediateOrStream.waiterID, let stream = immediateOrStream.stream else {
            return .cancelled
        }
        let timeoutTask = Task { [weak self, sleep] in
            do { try await sleep(timeout) } catch { return }
            guard !Task.isCancelled else { return }
            self?.finishLiveInputWaiter(id: waiterID, result: .timedOut)
        }
        defer {
            timeoutTask.cancel()
            finishLiveInputWaiter(id: waiterID, result: .cancelled)
        }
        return await withTaskCancellationHandler {
            var outcome: LiveInputWaitResult = .cancelled
            for await value in stream {
                outcome = value
                break
            }
            return outcome
        } onCancel: { [weak self] in
            self?.finishLiveInputWaiter(id: waiterID, result: .cancelled)
        }
    }

    private func finishLiveInputWaiter(id: UUID, result: LiveInputWaitResult) {
        let waiter = lock.withLock { liveInputWaiters.removeValue(forKey: id) }
        waiter?.yield(result)
        waiter?.finish()
    }

    func appendPCM16(_ data: Data) {
        let count = data.count / 2
        guard count > 0 else { return }
        var samples = [Int16](repeating: 0, count: count)
        data.withUnsafeBytes { bytes in
            for i in 0..<count {
                let raw = UInt16(bytes[i * 2]) | (UInt16(bytes[i * 2 + 1]) << 8)
                samples[i] = Int16(bitPattern: raw)
            }
        }
        appendSamples(samples)
    }

    func appendSamples(_ samples: [Int16]) {
        guard !samples.isEmpty else { return }
        var maxSample: Int32 = 0
        var nonZeroEnd: Int?
        for (index, sample) in samples.enumerated() {
            let magnitude = abs(Int32(sample))
            if magnitude > maxSample { maxSample = magnitude }
            if sample != 0 { nonZeroEnd = index + 1 }
        }

        let action: (notifySend: Bool, waiters: [AsyncStream<LiveInputWaitResult>.Continuation], observation: OpeningAudioRecoveryPolicy.InputObservation) = lock.withLock {
            let isStopped: Bool
            if case .stopped = state { isStopped = true } else { isStopped = false }
            let observation = recoveryPolicy.recordInput(frameCount: samples.count, maxSample: maxSample, isStopped: isStopped)
            var waking: [AsyncStream<LiveInputWaitResult>.Continuation] = []
            if nonZeroEnd != nil {
                observedLiveInput = true
                if !liveInputWaiters.isEmpty {
                    waking = Array(liveInputWaiters.values)
                    liveInputWaiters.removeAll()
                }
            }
            switch state {
            case .buffering:
                let previousCount = queued.count - readIndex
                appendToRingLocked(samples)
                let currentCount = queued.count - readIndex
                openingEndFrame = currentCount
                if let nonZeroEnd {
                    lastNonZeroOpeningFrame = min(currentCount, max(lastNonZeroOpeningFrame, previousCount + nonZeroEnd))
                }
                return (false, waking, observation)
            case .waitingForOwner:
                appendToRingLocked(samples)
                return (false, waking, observation)
            case .sending:
                rememberForRecoveryLocked(samples, nonZeroEnd: nonZeroEnd)
                appendToRingLocked(samples)
                return (true, waking, observation)
            case .readyForDictation, .stopped:
                return (false, waking, observation)
            }
        }

        for waiter in action.waiters {
            waiter.yield(.live)
            waiter.finish()
        }
        if case .requestZeroInputRecovery(let attempt) = action.observation {
            Task { @MainActor [weak self] in
                self?.recoverFromZeroInput(attempt: attempt)
            }
        }
        if action.notifySend {
            if Thread.isMainThread {
                MainActor.assumeIsolated { onReadyToSend?() }
            } else {
                Task { @MainActor [weak self] in self?.onReadyToSend?() }
            }
        }
    }

    @MainActor private func recoverFromZeroInput(attempt: Int) {
        let muted = isInputMuted()
        let inBackground = isInBackground()
        let now = uptime()
        let decision = lock.withLock { () -> OpeningAudioRecoveryPolicy.RestartDecision in
            let stopped: Bool
            if case .stopped = state { stopped = true } else { stopped = false }
            let result = recoveryPolicy.evaluateRestart(
                trigger: .sustainedZeroInput(attempt: attempt),
                isStopped: stopped,
                isInputMuted: muted,
                inBackground: inBackground,
                now: now
            )
            if case .restart(_, let clearZeroBuffer) = result, clearZeroBuffer,
               case .buffering = state, lastNonZeroOpeningFrame == 0 {
                queued.removeAll(keepingCapacity: true)
                readIndex = 0
                openingEndFrame = 0
            }
            return result
        }
        if case .restart = decision {
            _ = onRestartZeroInput?()
        }
    }

    func allowSending(session: Int) -> Bool {
        let allowed: Bool = lock.withLock {
            guard session == self.session else { return false }
            switch state {
            case .buffering:
                let current = readIndex == 0 ? queued : Array(queued[readIndex...])
                queued = current
                readIndex = 0
                recovery = current
                openingEndFrame = current.count
                state = .sending
                return true
            case .sending:
                return true
            case .waitingForOwner, .readyForDictation, .stopped:
                return false
            }
        }
        if allowed {
            if Thread.isMainThread {
                MainActor.assumeIsolated { onReadyToSend?() }
            } else {
                Task { @MainActor [weak self] in self?.onReadyToSend?() }
            }
        }
        return allowed
    }

    /// Pops the next sequential PCM16LE chunk (up to `maxBytes`, default 1280 bytes = 40 ms at 16 kHz)
    /// once `allowSending` has opened the stream.
    func dequeueChunk(maxBytes: Int = SocketOpeningAudio.chunkBytes) -> Data? {
        let maxSamples = max(1, maxBytes / 2)
        return lock.withLock {
            guard case .sending = state else { return nil }
            let available = queued.count - readIndex
            guard available > 0 else { return nil }
            let take = min(maxSamples, available)
            let slice = queued[readIndex..<(readIndex + take)]
            readIndex += take
            if readIndex == queued.count {
                queued.removeAll(keepingCapacity: true)
                readIndex = 0
            } else if readIndex >= 16_000 {
                queued.removeFirst(readIndex)
                readIndex = 0
            }
            deliveredFrames += take
            evaluateOpeningConfirmedLocked()
            var data = Data(capacity: take * 2)
            for sample in slice {
                var little = sample.littleEndian
                withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
            }
            return data
        }
    }

    func confirmRemoteAudio(session: Int, endMilliseconds: Int) {
        guard endMilliseconds > 0 else { return }
        lock.withLock {
            guard session == self.session, case .sending = state, deliveredFrames > 0 else { return }
            let frames = min(deliveredFrames, endMilliseconds * Self.framesPerMillisecond)
            confirmedFrames = max(confirmedFrames, frames)
            evaluateOpeningConfirmedLocked()
        }
    }

    func markRemoteReplied(session: Int) {
        lock.withLock {
            guard session == self.session, case .sending = state, deliveredFrames > 0 else { return }
            remoteReplied = true
            evaluateOpeningConfirmedLocked()
        }
    }

    func markPhoneActionStarted(session: Int) {
        lock.withLock {
            guard session == self.session, case .sending = state, deliveredFrames > 0 else { return }
            phoneActionStarted = true
            evaluateOpeningConfirmedLocked()
        }
    }

    func prepareForOwnerDictation(session: Int) -> OpeningVoiceAudio.RecoveryOutcome? {
        lock.withLock {
            guard session == self.session else { return nil }
            let kind: OpeningVoiceAudio.RecoveryKind
            var hasUncertainEarlierAudio = false
            switch state {
            case .buffering:
                if readIndex > 0 {
                    queued = Array(queued[readIndex...])
                    readIndex = 0
                }
                kind = .fullOpening
            case .sending:
                evaluateOpeningConfirmedLocked()
                guard !openingConfirmed else { return .confirmed }
                guard !recoveryOverflow else { return nil }
                if confirmedFrames > 0, remoteReplied || phoneActionStarted {
                    let tailStart = min(confirmedFrames, deliveredFrames)
                    let hasUnconfirmedSpeech = tailStart < lastNonZeroOpeningFrame
                    let hasUnsentAudio = deliveredFrames < recovery.count
                    guard tailStart < recovery.count, hasUnconfirmedSpeech || hasUnsentAudio else { return .confirmed }
                    queued = Array(recovery[tailStart...])
                    kind = .unconfirmedTail
                } else if phoneActionStarted || remoteReplied {
                    guard deliveredFrames < recovery.count else { return .uncertainPrefixUsed }
                    queued = Array(recovery[deliveredFrames...])
                    kind = .unconfirmedTail
                    hasUncertainEarlierAudio = true
                } else {
                    queued = recovery
                    kind = .fullOpening
                }
                recovery.removeAll(keepingCapacity: false)
                readIndex = 0
            case .waitingForOwner, .readyForDictation, .stopped:
                return nil
            }
            let (finished, continuation) = AsyncStream<Void>.makeStream()
            state = .waitingForOwner(continuation)
            return .dictation(OpeningVoiceAudio.RecoveryPlan(
                kind: kind,
                hasUncertainEarlierAudio: hasUncertainEarlierAudio,
                finished: finished
            ))
        }
    }

    @discardableResult
    func finishForDictation(session: Int, discard: Bool = false) -> Bool {
        lock.withLock {
            guard session == self.session, case .waitingForOwner(let completion) = state else { return false }
            if discard {
                queued.removeAll()
                readIndex = 0
            }
            state = .readyForDictation
            completion.finish()
            return true
        }
    }

    @MainActor func stopCapture(session: Int, forDictation: Bool = false) -> AVAudioPCMBuffer? {
        guard session == self.session else { return nil }
        let stopped: (wasRunning: Bool, samples: [Int16]?, waiters: [AsyncStream<LiveInputWaitResult>.Continuation]) = lock.withLock {
            if case .stopped = state { return (false, nil, []) }
            let samples: [Int16]?
            if forDictation, case .readyForDictation = state {
                samples = readIndex == 0 ? queued : Array(queued[readIndex...])
            } else {
                samples = nil
            }
            let previous = state
            state = .stopped
            queued.removeAll()
            recovery.removeAll()
            readIndex = 0
            recoveryPolicy.setBackgroundGrant(nil)
            let waiters = Array(liveInputWaiters.values)
            liveInputWaiters.removeAll()
            if case .waitingForOwner(let completion) = previous { completion.finish() }
            return (true, samples, waiters)
        }
        for waiter in stopped.waiters {
            waiter.yield(.stopped)
            waiter.finish()
        }
        if let muteObserver {
            notificationCenter.removeObserver(muteObserver)
            self.muteObserver = nil
        }
        guard stopped.wasRunning else { return nil }
        onReadyToSend = nil
        onEnsureRunning = nil
        onRestartZeroInput = nil
        let stopEngine = onStopEngine
        onStopEngine = nil
        stopEngine?()
        guard let samples = stopped.samples, !samples.isEmpty,
              let audio = AVAudioPCMBuffer(pcmFormat: Self.channelFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let data = audio.int16ChannelData?[0] else { return nil }
        audio.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { data.update(from: $0.baseAddress!, count: $0.count) }
        return audio
    }

    private func appendToRingLocked(_ samples: [Int16]) {
        queued.append(contentsOf: samples)
        let excess = (queued.count - readIndex) - maxBufferedSamples
        if excess > 0 {
            readIndex += excess
            if readIndex >= maxBufferedSamples / 2 {
                queued.removeFirst(readIndex)
                readIndex = 0
            }
        }
    }

    private func rememberForRecoveryLocked(_ samples: [Int16], nonZeroEnd: Int?) {
        guard !openingConfirmed, !recoveryOverflow else { return }
        guard samples.count <= maxBufferedSamples - recovery.count else {
            recoveryOverflow = true
            return
        }
        let previousEnd = recovery.count
        recovery.append(contentsOf: samples)
        if let nonZeroEnd {
            lastNonZeroOpeningFrame = max(lastNonZeroOpeningFrame, previousEnd + nonZeroEnd)
        }
    }

    private func evaluateOpeningConfirmedLocked() {
        guard !openingConfirmed, case .sending = state, deliveredFrames > 0 else { return }
        guard deliveredFrames >= openingEndFrame, remoteReplied || phoneActionStarted else { return }
        if confirmedFrames > 0 {
            guard readIndex == queued.count, confirmedFrames >= lastNonZeroOpeningFrame else { return }
        }
        openingConfirmed = true
        recovery.removeAll(keepingCapacity: false)
    }
}

final class VoiceSocketLink: NSObject, VoiceConnection, URLSessionTaskDelegate, @unchecked Sendable {
    static let defaultMaxMessageBytes = 512_000
    static let defaultConnectTimeout: Duration = .seconds(15)
    private static let maxPendingOutbound = 512
    private static let screenEnvelopeReserveBytes = 4_000

    let adapter: VoiceSocketAdapter
    private let onEvent: @MainActor ([String: Any]) -> Void
    private let onClosed: @MainActor (String) -> Void
    private let connectTimeout: Duration
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let playbackFormat: AVAudioFormat
    private lazy var network = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)

    private var socket: URLSessionWebSocketTask?
    private var reader: Task<Void, Never>?
    private var writer: Task<Void, Never>?
    private var pending: [String] = []
    private var playback = VoiceSocketPlaybackQueue()
    private var closed = false
    private(set) var audioStarted = false
    private var playerAttached = false
    private(set) var tapInstalled = false
    private var remoteVolume: Float = 1.0
    private var capturedBytes = 0
    private var capturedChunks = 0
    private var playedBytes = 0
    private var microphoneOn = false
    private var observers: [NSObjectProtocol] = []
    private var restart: Task<Void, Never>?
    private var audioGeneration: UInt64 = 0
    private var interruptedByAudioSession = false
    private(set) var yieldedToExternalMedia = false
    private var playbackWatchdog: Task<Void, Never>?
    private var playbackExpectedEndUptime: TimeInterval = 0
    private let notificationCenter: NotificationCenter
    private let isInBackground: @MainActor () -> Bool
    private let isExternalAudioActive: @MainActor () -> Bool
    private let playbackWatchdogGrace: TimeInterval
    private var secret = ""
    private var resume: Task<Void, Never>?
    /// Why the connection closed while a new one was being opened for the talk.
    private var lostReason: String?
    private var lostUserMessage: String?
    private var lastResume = Date.distantPast
    @MainActor private var socketOpeningCapture: SocketOpeningAudio?
    @MainActor private var diagnosticWriter: (@MainActor (String) -> Void)?
    @MainActor private var diagnosticsScheduled = false
    @MainActor private var diagnosticsTask: Task<Void, Never>?

    var maxDataChannelMessageBytes: Int? { Self.defaultMaxMessageBytes }
    var screenImageBase64Limit: Int { Self.defaultMaxMessageBytes - Self.screenEnvelopeReserveBytes }

    @MainActor
    init(adapter: VoiceSocketAdapter,
         connectTimeout: Duration = VoiceSocketLink.defaultConnectTimeout,
         notificationCenter: NotificationCenter = .default,
         isInBackground: @escaping @MainActor () -> Bool = { UIApplication.shared.applicationState == .background },
         isExternalAudioActive: @escaping @MainActor () -> Bool = {
             let av = AVAudioSession.sharedInstance()
             return av.isOtherAudioPlaying || av.secondaryAudioShouldBeSilencedHint
         },
         playbackWatchdogGrace: TimeInterval = 1.5,
         onEvent: @escaping @MainActor ([String: Any]) -> Void,
         onClosed: @escaping @MainActor (String) -> Void) {
        self.adapter = adapter
        self.connectTimeout = connectTimeout
        self.notificationCenter = notificationCenter
        self.isInBackground = isInBackground
        self.isExternalAudioActive = isExternalAudioActive
        self.playbackWatchdogGrace = playbackWatchdogGrace
        self.onEvent = onEvent
        self.onClosed = onClosed
        self.playbackFormat = AVAudioFormat(standardFormatWithSampleRate: adapter.outputSampleRate, channels: 1)!
        super.init()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        // Credentials ride on the handshake request; never follow a redirect to another host.
        completionHandler(nil)
    }

    @MainActor
    func startSocketOpeningCapture(session: Int) throws -> SocketOpeningAudio? {
        yieldedToExternalMedia = false
        interruptedByAudioSession = false
        let capture = SocketOpeningAudio(session: session, notificationCenter: notificationCenter)
        useSocketOpeningCapture(capture)
        try startAudio(microphone: true)
        return capture
    }

    @MainActor
    func useSocketOpeningCapture(_ capture: SocketOpeningAudio?) {
        socketOpeningCapture = capture
        capture?.onReadyToSend = { [weak self] in self?.drain() }
        capture?.onEnsureRunning = { [weak self] in
            guard let self,
                  !self.closed,
                  self.audioStarted,
                  !self.interruptedByAudioSession,
                  !self.yieldedToExternalMedia,
                  !self.isExternalAudioActive() else { return false }
            if self.engine.isRunning { return true }
            return (try? self.runEngine()) != nil
        }
        capture?.onRestartZeroInput = { [weak self] in
            guard let self,
                  !self.closed,
                  self.audioStarted,
                  !self.interruptedByAudioSession,
                  !self.yieldedToExternalMedia,
                  !self.isExternalAudioActive() else { return false }
            self.restartAudio(reactivate: true)
            return true
        }
        capture?.onStopEngine = { [weak self] in
            self?.stopAudioEngine()
        }
    }

    @MainActor
    func ensureSocketOpeningCaptureRunning(_ capture: SocketOpeningAudio) -> Bool {
        guard !closed, !interruptedByAudioSession, !yieldedToExternalMedia, !isExternalAudioActive() else {
            return false
        }
        return capture.ensureRunning()
    }

    @MainActor
    func connect(secret: String, base _: URL? = nil, microphone: Bool, direct _: Bool) async throws {
        guard !closed, !yieldedToExternalMedia, !interruptedByAudioSession else { throw CancellationError() }
        self.secret = secret
        let request = try adapter.makeRequest(secret: secret)
        let socket = network.webSocketTask(with: request)
        self.socket = socket
        socket.resume()
        var timedOut = false
        let timeout = Task { @MainActor [connectTimeout] in
            try await Task.sleep(for: connectTimeout)
            timedOut = true
            socket.cancel(with: .goingAway, reason: nil)
        }
        defer { timeout.cancel() }
        do {
            try await adapter.handshake(
                send: { frame in try await socket.send(.string(frame)) },
                receive: { try await self.receive(socket) }
            )
        } catch {
            if closed || yieldedToExternalMedia || interruptedByAudioSession || Task.isCancelled {
                socket.cancel(with: .goingAway, reason: nil)
                if self.socket === socket { self.socket = nil }
                throw CancellationError()
            }
            let failure: Error = timedOut ? VoiceError.timeout("Gemini Live") : mapFailure(error, socket)
            socket.cancel(with: .goingAway, reason: nil)
            self.socket = nil
            throw failure
        }
        guard !closed, !yieldedToExternalMedia, !interruptedByAudioSession, self.socket === socket else {
            socket.cancel(with: .goingAway, reason: nil)
            if self.socket === socket { self.socket = nil }
            throw CancellationError()
        }
        if !audioStarted {
            try startAudio(microphone: microphone)
        } else {
            player.volume = remoteVolume
            if !player.isPlaying, engine.isRunning { player.play() }
        }
        onEvent(["type": "session.created"])
        read(socket)
        drain()
        scheduleDiagnosticsIfReady()
    }

    func hasRemoteSpeech() async -> Bool {
        await MainActor.run { playback.pendingBuffers > 0 }
    }

    func remoteSpeechSample() async -> RemoteSpeechSample {
        await MainActor.run { playback.pendingBuffers > 0 ? .active(freshMedia: true) : .quiet }
    }

    @MainActor
    func releaseAudioCapture() {
        yieldedToExternalMedia = true
        interruptedByAudioSession = true
        dropPlayback()
        stopAudioEngine()
    }

    @MainActor
    private func read(_ socket: URLSessionWebSocketTask) {
        reader = Task { @MainActor [weak self] in
            do {
                while !Task.isCancelled {
                    guard let self else { return }
                    let message = try await self.receive(socket)
                    guard self.socket === socket else { return }
                    self.handleServerMessage(message)
                }
            } catch {
                guard let self, !self.closed, self.socket === socket else { return }
                let mapped = self.mapFailure(error, socket)
                let reason = GeminiVoiceFailure.redact(
                    "voice WebSocket closed: \(mapped.localizedDescription)",
                    secret: self.secret
                )
                let userMessage = Self.actionableUserMessage(for: mapped)
                // A new connection is already being opened: it carries the talk on, or reports this.
                if self.resume != nil {
                    self.lostReason = reason
                    self.lostUserMessage = userMessage
                    return
                }
                // The server ended the connection, not the talk: pick the talk up on a new one, unless
                // the last one picked up only a moment ago and this would go round in circles.
                if self.adapter.canResume, Date().timeIntervalSince(self.lastResume) > 5 {
                    self.lostReason = reason
                    self.lostUserMessage = userMessage
                    self.reconnect()
                } else {
                    self.reportFailure(socket, reason: reason, userMessage: userMessage)
                }
            }
        }
    }

    /// Opens a new connection that picks the talk up, then moves to it. The old one keeps receiving
    /// until then, when it still can; what Poki sends meanwhile waits for the new one.
    @MainActor
    private func reconnect() {
        guard !closed, !yieldedToExternalMedia, !interruptedByAudioSession, resume == nil, adapter.canResume, let old = socket else { return }
        resume = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.resume = nil }
            do {
                self.adapter.prepareToResume()
                let next = self.network.webSocketTask(with: try self.adapter.makeRequest(secret: self.secret))
                next.resume()
                let timeout = Task { [connectTimeout = self.connectTimeout] in
                    try await Task.sleep(for: connectTimeout)
                    next.cancel(with: .goingAway, reason: nil)
                }
                defer { timeout.cancel() }
                do {
                    try await self.adapter.handshake(
                        send: { frame in try await next.send(.string(frame)) },
                        receive: { try await self.receive(next) }
                    )
                } catch {
                    next.cancel(with: .goingAway, reason: nil)
                    throw error
                }
                guard !self.closed, !self.yieldedToExternalMedia, !self.interruptedByAudioSession, self.socket === old else {
                    next.cancel(with: .goingAway, reason: nil)
                    return
                }
                self.reader?.cancel()
                self.socket = next
                self.lostReason = nil
                self.lostUserMessage = nil
                self.lastResume = Date()
                old.cancel(with: .normalClosure, reason: nil)
                self.adapter.resumed(controls: self.controls)
                self.read(next)
                self.resume = nil
                self.drain()
            } catch {
                guard !self.closed, self.socket === old else { return }
                self.resume = nil
                // The old connection may still be carrying the talk; then it reports its own end.
                if let lost = self.lostReason {
                    let message = self.lostUserMessage
                    self.lostReason = nil
                    self.lostUserMessage = nil
                    self.reportFailure(old, reason: lost, userMessage: message)
                } else {
                    self.drain()
                }
            }
        }
    }

    /// The server's reason (a rejected key, a used-up quota) rides on the close frame or the HTTP status.
    @MainActor
    private func mapFailure(_ error: Error, _ socket: URLSessionWebSocketTask) -> Error {
        let status = (socket.response as? HTTPURLResponse)?.statusCode ?? 0
        let reason = socket.closeReason.map { String(decoding: $0, as: UTF8.self) } ?? ""
        return adapter.mapConnectionError(
            error,
            httpStatus: status,
            closeCode: socket.closeCode.rawValue,
            closeReason: reason,
            secret: secret
        )
    }

    private static func actionableUserMessage(for error: Error) -> String? {
        if let failure = error as? GeminiVoiceFailure {
            switch failure {
            case .unauthorized, .rateLimited, .policyRejected, .serviceError, .rejected:
                return failure.localizedDescription
            case .invalidEndpoint, .connection:
                return nil
            }
        }
        if let failure = error as? BailianVoiceFailure {
            switch failure {
            case .unauthorized, .rateLimited, .invalidWorkspaceID, .missingAPIKey, .serviceError, .rejected:
                return failure.localizedDescription
            case .invalidEndpoint, .connection:
                return nil
            }
        }
        return nil
    }

    @MainActor
    private func receive(_ socket: URLSessionWebSocketTask) async throws -> [String: Any] {
        let message = try await socket.receive()
        let data: Data
        switch message {
        case .string(let text): data = Data(text.utf8)
        case .data(let bytes): data = bytes
        @unknown default: return [:]
        }
        return (try JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    @discardableResult
    func send(_ event: [String: Any]) -> Bool {
        if Thread.isMainThread {
            return MainActor.assumeIsolated { sendOnMain(event) }
        }
        Task { @MainActor [weak self] in _ = self?.sendOnMain(event) }
        return true
    }

    @MainActor
    private func sendOnMain(_ event: [String: Any]) -> Bool {
        guard socket != nil, !closed else { return false }
        var deferredEvents: [[String: Any]] = []
        var sendControls = controls
        sendControls.emitEventAfterSend = { deferredEvents.append($0) }
        let frames = adapter.translateClientEvent(event, controls: sendControls)
        for frame in frames {
            if !enqueueWireObject(frame) { return false }
        }
        if !deferredEvents.isEmpty {
            let events = deferredEvents
            Task { @MainActor [weak self] in
                guard let self, !self.closed else { return }
                for synthetic in events {
                    self.onEvent(synthetic)
                }
            }
        }
        return true
    }

    @MainActor
    private func enqueueWireObject(_ object: [String: Any]) -> Bool {
        guard let socket, !closed,
              let data = try? JSONSerialization.data(withJSONObject: object) else { return false }
        // While the talk moves to a new connection, what Poki sends waits for it; the oldest
        // microphone audio makes room when the wait is long.
        if resume != nil {
            if pending.count >= Self.maxPendingOutbound { pending.removeFirst() }
            pending.append(String(decoding: data, as: UTF8.self))
            return true
        }
        guard pending.count < Self.maxPendingOutbound else {
            reportFailure(socket, reason: "voice network is too slow")
            return false
        }
        pending.append(String(decoding: data, as: UTF8.self))
        drain()
        return true
    }

    /// Sends what is waiting, in order, on the connection that carries the talk now.
    @MainActor
    private func drain() {
        scheduleDiagnosticsIfReady()
        guard writer == nil, resume == nil, !closed, let socket else { return }
        guard !pending.isEmpty || socketOpeningCapture?.bufferedFrameCount ?? 0 > 0 else { return }
        writer = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.writer = nil }
            do {
                while self.socket === socket, self.resume == nil, !Task.isCancelled {
                    let frameText: String
                    if !self.pending.isEmpty {
                        frameText = self.pending.removeFirst()
                    } else if let opening = self.socketOpeningCapture,
                              let chunk = opening.dequeueChunk(maxBytes: SocketOpeningAudio.chunkBytes),
                              let encoded = self.adapter.encodeMicrophonePCM(chunk),
                              let data = try? JSONSerialization.data(withJSONObject: encoded) {
                        self.capturedBytes += chunk.count
                        self.capturedChunks += 1
                        frameText = String(decoding: data, as: UTF8.self)
                    } else {
                        break
                    }
                    try await socket.send(.string(frameText))
                }
            } catch {
                // A send that fails while the reader is already moving the talk is the reader's to report.
                if self.resume == nil {
                    self.reportFailure(socket, reason: "could not send to voice WebSocket")
                }
            }
        }
    }

    @MainActor
    private var controls: VoiceSocketControls {
        VoiceSocketControls(
            playPCM16LE: { [weak self] data in self?.play(data) },
            clearPlayback: { [weak self] in self?.clearPlayback() },
            emitEvent: { [weak self] event in self?.onEvent(event) },
            reconnect: { [weak self] in self?.reconnect() }
        )
    }

    @MainActor
    private func handleServerMessage(_ message: [String: Any]) {
        guard !closed else { return }
        adapter.translateServerMessage(message, controls: controls)
    }

    @MainActor
    private func reportFailure(_ socket: URLSessionWebSocketTask, reason: String, userMessage: String? = nil) {
        guard !closed, self.socket === socket else { return }
        closed = true
        closeTransportOnMain()
        let safeReason = GeminiVoiceFailure.redact(reason, secret: secret)
        if let userMessage, !userMessage.isEmpty {
            let safeMessage = GeminiVoiceFailure.redact(userMessage, secret: secret)
            onEvent(["type": "session.lost", "reason": safeReason, "message": safeMessage])
        } else {
            onClosed(safeReason)
        }
        if socketOpeningCapture?.isActiveForDictation != true {
            stopAudioEngine()
        }
    }

    @MainActor
    static func configureMicrophoneAudioSession(
        _ audio: AVAudioSession = .sharedInstance(),
        deactivateFirst: Bool
    ) throws {
        if deactivateFirst {
            try? audio.setActive(false, options: .notifyOthersOnDeactivation)
        }
        try audio.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try audio.setActive(true)
        try? audio.setPreferredInputNumberOfChannels(1)
    }

    @MainActor
    private func startAudio(microphone: Bool) throws {
        guard !closed, !yieldedToExternalMedia, !interruptedByAudioSession else { throw CancellationError() }
        audioGeneration &+= 1
        let activeGeneration = audioGeneration
        observers.forEach { notificationCenter.removeObserver($0) }
        observers.removeAll()
        let audio = AVAudioSession.sharedInstance()
        if microphone {
            try Self.configureMicrophoneAudioSession(audio, deactivateFirst: true)
            let input = engine.inputNode
            // Enable hardware acoustic echo cancellation before wiring nodes, because voice processing
            // reconfigures the audio engine's I/O unit graph.
            #if targetEnvironment(simulator)
            try? input.setVoiceProcessingEnabled(true)
            #else
            try input.setVoiceProcessingEnabled(true)
            #endif
        } else {
            try audio.setCategory(.playback, mode: .default)
            try audio.setActive(true)
        }
        audioStarted = true
        microphoneOn = microphone

        if !playerAttached {
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: playbackFormat)
            playerAttached = true
        }
        player.volume = remoteVolume
        try runEngine()
        watchAudio(generation: activeGeneration)
        scheduleDiagnosticsIfReady()
    }

    /// Taps the microphone in the format the hardware has now and starts the engine. Called again after
    /// a route change, since headphones or a car change the microphone's sample rate.
    @MainActor
    private func runEngine() throws {
        if microphoneOn {
            let input = engine.inputNode
            if tapInstalled {
                input.removeTap(onBus: 0)
                tapInstalled = false
            }
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0,
                  let pcm = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: adapter.inputSampleRate, channels: 1, interleaved: false),
                  let converter = AVAudioConverter(from: format, to: pcm) else {
                #if targetEnvironment(simulator)
                engine.prepare()
                try engine.start()
                player.play()
                return
                #else
                throw VoiceSocketFailure.microphone
                #endif
            }
            Self.installTap(input, format: format, pcm: pcm, converter: converter) { [weak self] data in
                guard let self else { return }
                if let opening = self.socketOpeningCapture, !opening.isStopped {
                    opening.appendPCM16(data)
                    return
                }
                guard !self.closed else { return }
                self.sendLiveMicrophonePCM(data)
            }
            tapInstalled = true
        }

        engine.prepare()
        try engine.start()
        player.play()
    }

    @MainActor
    private func sendLiveMicrophonePCM(_ data: Data) {
        let step = SocketOpeningAudio.chunkBytes
        var offset = 0
        while offset < data.count {
            let end = min(offset + step, data.count)
            let slice = data.subdata(in: offset..<end)
            capturedBytes += slice.count
            capturedChunks += 1
            if let frame = adapter.encodeMicrophonePCM(slice) {
                _ = enqueueWireObject(frame)
            }
            offset = end
        }
    }

    /// Observes route changes, interruptions, and external media hints without reclaiming
    /// the audio session when external media takes over or the system omits `.shouldResume`.
    @MainActor
    private func watchAudio(generation: UInt64) {
        guard observers.isEmpty else { return }
        let center = notificationCenter
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.audioGeneration == generation,
                      !self.interruptedByAudioSession, !self.yieldedToExternalMedia, !self.isExternalAudioActive() else { return }
                self.restartAudio(reactivate: false, expectedGeneration: generation)
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, self.audioGeneration == generation, self.audioStarted || self.interruptedByAudioSession else { return }
                VoiceAudioSessionLog.logRouteChange(source: "voice-socket", notification: note)
                guard self.audioStarted, !self.interruptedByAudioSession, !self.yieldedToExternalMedia,
                      !self.closed, !self.isExternalAudioActive(), !self.engine.isRunning else { return }
                self.restartAudio(reactivate: false, expectedGeneration: generation)
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, self.audioGeneration == generation else { return }
                self.handleAudioInterruption(note, generation: generation)
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.silenceSecondaryAudioHintNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, self.audioGeneration == generation else { return }
                self.handleSecondaryAudioHint(note)
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.audioGeneration == generation,
                      self.audioStarted, !self.interruptedByAudioSession, !self.yieldedToExternalMedia,
                      !self.isExternalAudioActive() else { return }
                self.restartAudio(reactivate: true, expectedGeneration: generation)
            }
        })
    }

    /// Whatever Poki was saying when the audio stopped is gone; say so, or the talk waits for it to end.
    @MainActor
    private func dropPlayback() {
        playbackWatchdog?.cancel()
        playbackWatchdog = nil
        playbackExpectedEndUptime = 0
        let speaking = playback.pendingBuffers > 0
        playback.invalidate()
        player.stop()
        if speaking { onEvent(["type": "output_audio_buffer.stopped"]) }
    }

    @MainActor
    private func handleAudioInterruption(_ note: Notification, generation: UInt64) {
        guard (!closed || socketOpeningCapture?.isActiveForDictation == true),
              audioStarted || interruptedByAudioSession || yieldedToExternalMedia else { return }
        guard let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
        let rawReason = note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt
        let reason = rawReason.flatMap(AVAudioSession.InterruptionReason.init(rawValue:))
        let rawOptions = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
        let shouldResume = rawOptions.map { AVAudioSession.InterruptionOptions(rawValue: $0).contains(.shouldResume) } ?? false
        switch type {
        case .began:
            let decision = VoiceAudioInterruptionPolicy.onBegan(reason: reason)
            VoiceAudioSessionLog.logInterruption(
                source: "voice-socket",
                type: .began,
                reason: reason,
                hasOptionsKey: false,
                shouldResume: false,
                action: decision == .releaseAudioSession ? "release_audio" : "ignore_input_mute"
            )
            guard decision == .releaseAudioSession else { return }
            releaseAudioForInterruption(yieldToExternalMedia: true)
        case .ended:
            let external = isExternalAudioActive()
            let hasGrant = socketOpeningCapture?.hasActiveBackgroundGrant() == true
            let decision = VoiceAudioInterruptionPolicy.onEnded(
                hasOptionsKey: rawOptions != nil,
                shouldResume: shouldResume,
                interruptedByExternalAudio: interruptedByAudioSession || yieldedToExternalMedia,
                otherAudioPlaying: external,
                secondaryAudioSilenced: external,
                inBackground: isInBackground(),
                hasActiveBackgroundGrant: hasGrant
            )
            switch decision {
            case .stayReleased(let why):
                VoiceAudioSessionLog.logInterruption(
                    source: "voice-socket",
                    type: .ended,
                    reason: reason,
                    hasOptionsKey: rawOptions != nil,
                    shouldResume: shouldResume,
                    action: "stay_released(\(why))"
                )
            case .allowRecovery:
                VoiceAudioSessionLog.logInterruption(
                    source: "voice-socket",
                    type: .ended,
                    reason: reason,
                    hasOptionsKey: rawOptions != nil,
                    shouldResume: shouldResume,
                    action: "restart"
                )
                interruptedByAudioSession = false
                yieldedToExternalMedia = false
                audioStarted = true
                restartAudio(reactivate: true, expectedGeneration: generation)
            }
        @unknown default:
            break
        }
    }

    @MainActor
    private func handleSecondaryAudioHint(_ note: Notification) {
        guard (!closed || socketOpeningCapture?.isActiveForDictation == true),
              audioStarted || interruptedByAudioSession || yieldedToExternalMedia else { return }
        guard let raw = note.userInfo?[AVAudioSessionSilenceSecondaryAudioHintTypeKey] as? UInt,
              let type = AVAudioSession.SilenceSecondaryAudioHintType(rawValue: raw) else { return }
        switch type {
        case .begin:
            VoiceAudioSessionLog.logSecondaryAudioHint(source: "voice-socket", began: true, action: "release_audio")
            releaseAudioForInterruption(yieldToExternalMedia: true)
        case .end:
            VoiceAudioSessionLog.logSecondaryAudioHint(source: "voice-socket", began: false, action: "stay_released")
        @unknown default:
            break
        }
    }

    @MainActor
    private func releaseAudioForInterruption(yieldToExternalMedia: Bool) {
        interruptedByAudioSession = true
        if yieldToExternalMedia {
            self.yieldedToExternalMedia = true
        }
        restart?.cancel()
        restart = nil
        dropPlayback()
        socketOpeningCapture?.wakeLiveInputWaiters(with: .stopped)
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if audioStarted {
            player.stop()
            engine.stop()
            audioStarted = false
            do {
                try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                VoiceAudioSessionLog.logSessionDeactivated(source: "voice-socket", notifyOthers: true)
            } catch {
                VoiceAudioSessionLog.logSessionDeactivated(source: "voice-socket", notifyOthers: true, error: error)
            }
        }
    }

    /// Several notifications arrive for one change, so the restart waits a moment and runs once.
    @MainActor
    private func restartAudio(reactivate: Bool, expectedGeneration: UInt64? = nil) {
        let generation = expectedGeneration ?? audioGeneration
        guard audioGeneration == generation, !interruptedByAudioSession, !yieldedToExternalMedia, !isExternalAudioActive() else { return }
        guard (!closed || socketOpeningCapture?.isActiveForDictation == true), audioStarted else { return }
        restart?.cancel()
        restart = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled, self.audioGeneration == generation, self.audioStarted,
                  !self.interruptedByAudioSession, !self.yieldedToExternalMedia, !self.isExternalAudioActive() else { return }
            guard !self.closed || self.socketOpeningCapture?.isActiveForDictation == true else { return }
            if !reactivate, self.engine.isRunning { return }
            self.dropPlayback()
            self.engine.stop()
            do {
                if reactivate {
                    let audio = AVAudioSession.sharedInstance()
                    if self.microphoneOn {
                        try Self.configureMicrophoneAudioSession(audio, deactivateFirst: false)
                    } else {
                        try audio.setCategory(.playback, mode: .default)
                        try audio.setActive(true)
                    }
                }
                if self.microphoneOn, !self.engine.inputNode.isVoiceProcessingEnabled {
                    #if targetEnvironment(simulator)
                    try? self.engine.inputNode.setVoiceProcessingEnabled(true)
                    #else
                    try self.engine.inputNode.setVoiceProcessingEnabled(true)
                    #endif
                }
                try self.runEngine()
            } catch {
                guard let socket = self.socket else { return }
                self.reportFailure(socket, reason: "voice audio did not start again: \(error.localizedDescription)")
            }
        }
    }

    private static func installTap(_ input: AVAudioInputNode, format: AVAudioFormat,
                                   pcm: AVAudioFormat, converter: AVAudioConverter,
                                   deliver: @escaping @MainActor (Data) -> Void) {
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { buffer, _ in
            let count = AVAudioFrameCount(ceil(Double(buffer.frameLength) * pcm.sampleRate / format.sampleRate)) + 32
            guard let converted = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: count) else { return }
            var supplied = false
            var error: NSError?
            let status = converter.convert(to: converted, error: &error) { _, state in
                if supplied {
                    state.pointee = .noDataNow
                    return nil
                }
                supplied = true
                state.pointee = .haveData
                return buffer
            }
            guard status != .error, let samples = converted.int16ChannelData?[0], converted.frameLength > 0 else { return }
            let data = Data(bytes: samples, count: Int(converted.frameLength) * 2)
            Task { @MainActor in deliver(data) }
        }
    }

    @MainActor
    private func play(_ data: Data) {
        guard !closed, !yieldedToExternalMedia, !interruptedByAudioSession else { return }
        let count = data.count / 2
        guard count > 0, data.count.isMultiple(of: 2),
              let buffer = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: AVAudioFrameCount(count)),
              let samples = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(count)
        data.withUnsafeBytes { bytes in
            for i in 0..<count {
                let value = UInt16(bytes[i * 2]) | (UInt16(bytes[i * 2 + 1]) << 8)
                samples[i] = Float(Int16(bitPattern: value)) / 32_768
            }
        }
        playedBytes += data.count
        let enqueued = playback.enqueue()
        let generation = enqueued.generation
        if audioStarted, engine.isRunning {
            player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                Task { @MainActor in self?.audioPlayed(generation: generation) }
            }
            schedulePlaybackWatchdog(generation: generation, bufferDuration: Double(count) / adapter.outputSampleRate)
        } else {
            Task { @MainActor [weak self] in self?.audioPlayed(generation: generation) }
        }
        if enqueued.transition == .started {
            onEvent(["type": "output_audio_buffer.started"])
        }
    }

    @MainActor
    private func schedulePlaybackWatchdog(generation: Int, bufferDuration: TimeInterval) {
        let now = ProcessInfo.processInfo.systemUptime
        playbackExpectedEndUptime = max(now, playbackExpectedEndUptime) + max(0.02, bufferDuration)
        let waitSeconds = max(0.05, playbackExpectedEndUptime - now) + playbackWatchdogGrace
        playbackWatchdog?.cancel()
        playbackWatchdog = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(waitSeconds)) } catch { return }
            guard let self, !Task.isCancelled, !self.closed else { return }
            guard self.playback.generation == generation, self.playback.pendingBuffers > 0 else { return }
            AppLog.shared.add("voice", "voice socket playback forced stop: missing dataPlayedBack callback (\(self.playback.pendingBuffers) pending buffer(s))")
            self.dropPlayback()
        }
    }

    @MainActor
    private func audioPlayed(generation: Int) {
        if playback.complete(generation: generation) == .stopped {
            playbackWatchdog?.cancel()
            playbackWatchdog = nil
            playbackExpectedEndUptime = 0
            onEvent(["type": "output_audio_buffer.stopped"])
        }
    }

    @MainActor
    private func clearPlayback() {
        playbackWatchdog?.cancel()
        playbackWatchdog = nil
        playbackExpectedEndUptime = 0
        _ = playback.clear()
        if audioStarted {
            player.stop()
            if engine.isRunning { player.play() }
        }
        onEvent(["type": "output_audio_buffer.cleared"])
    }

    func setRemoteVolume(_ value: Double) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                remoteVolume = Float(value)
                player.volume = Float(value)
            }
        } else {
            Task { @MainActor [weak self] in
                self?.remoteVolume = Float(value)
                self?.player.volume = Float(value)
            }
        }
    }

    @MainActor
    func diagnose(_ write: @escaping @MainActor (String) -> Void) {
        diagnosticWriter = write
        scheduleDiagnosticsIfReady()
    }

    @MainActor
    private func scheduleDiagnosticsIfReady() {
        guard !closed, !diagnosticsScheduled, audioStarted, let write = diagnosticWriter else { return }
        if let opening = socketOpeningCapture, !opening.isSending, !opening.isStopped { return }
        diagnosticsScheduled = true
        let now = VoiceLink.audioSession()
        write(now)
        diagnosticsTask?.cancel()
        diagnosticsTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, !Task.isCancelled, !self.closed else { return }
            write("microphone after 3 s: sent \(self.capturedBytes) bytes in \(self.capturedChunks) chunks; received \(self.playedBytes) audio bytes")
        }
    }

    func close() {
        if Thread.isMainThread {
            MainActor.assumeIsolated { closeOnMain() }
        } else {
            Task { @MainActor [weak self] in self?.closeOnMain() }
        }
    }

    @MainActor
    private func closeTransportOnMain() {
        diagnosticsTask?.cancel()
        diagnosticsTask = nil
        let closing = socket
        socket = nil
        reader?.cancel()
        writer?.cancel()
        reader = nil
        writer = nil
        pending.removeAll()
        closing?.cancel(with: .normalClosure, reason: nil)
        network.finishTasksAndInvalidate()
        playback.invalidate()
        resume?.cancel()
        resume = nil
    }

    @MainActor
    private func closeOnMain() {
        if !closed {
            closed = true
            closeTransportOnMain()
        }
        // Keep the opening capture audio engine running while VoiceModel waits for owner dictation.
        guard socketOpeningCapture?.isActiveForDictation != true else { return }
        stopAudioEngine()
    }

    @MainActor
    private func stopAudioEngine() {
        audioGeneration &+= 1
        diagnosticsTask?.cancel()
        diagnosticsTask = nil
        diagnosticsScheduled = false
        playbackWatchdog?.cancel()
        playbackWatchdog = nil
        playbackExpectedEndUptime = 0
        restart?.cancel()
        restart = nil
        interruptedByAudioSession = false
        observers.forEach { notificationCenter.removeObserver($0) }
        observers.removeAll()
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if audioStarted {
            player.stop()
            engine.stop()
            do {
                try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                VoiceAudioSessionLog.logSessionDeactivated(source: "voice-socket", notifyOthers: true)
            } catch {
                VoiceAudioSessionLog.logSessionDeactivated(source: "voice-socket", notifyOthers: true, error: error)
            }
            audioStarted = false
        }
    }
}
