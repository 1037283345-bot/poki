import AVFAudio
import AVFoundation
import Foundation
import WebRTC

/// Standardized remote speech probe result used by `VoiceConnection` and `VoiceModel`.
enum RemoteSpeechSample: Equatable, Sendable {
    /// No remote speech is active (or the connection is closed).
    case quiet
    /// Remote speech is active. `freshMedia` is true only when underlying media counters
    /// (packets, bytes, non-concealed samples, or audio energy) advanced recently.
    case active(freshMedia: Bool)
    /// Remote `audioLevel` remained non-zero without media progress past the stale grace window.
    case stale
}

/// Snapshot of a WebRTC `inbound-rtp` audio statistics entry.
struct RemoteAudioStatsSample: Equatable, Sendable {
    let reportTimestampUS: Double
    let audioLevel: Double
    let packetsReceived: UInt64?
    let bytesReceived: UInt64?
    let totalSamplesReceived: UInt64?
    let concealedSamples: UInt64?
    let totalAudioEnergy: Double?

    var hasMediaCounters: Bool {
        packetsReceived != nil || bytesReceived != nil || totalSamplesReceived != nil || totalAudioEnergy != nil
    }

    static func from(inboundAudioValues values: [String: Any], timestampUS: Double) -> RemoteAudioStatsSample {
        func uint64(_ key: String) -> UInt64? {
            if let value = values[key] as? UInt64 { return value }
            if let value = values[key] as? Int, value >= 0 { return UInt64(value) }
            if let value = values[key] as? NSNumber {
                let raw = value.int64Value
                return raw >= 0 ? UInt64(raw) : nil
            }
            return nil
        }
        func double(_ key: String) -> Double? {
            if let value = values[key] as? Double { return value }
            if let value = values[key] as? NSNumber { return value.doubleValue }
            return nil
        }
        return RemoteAudioStatsSample(
            reportTimestampUS: timestampUS,
            audioLevel: double("audioLevel") ?? 0,
            packetsReceived: uint64("packetsReceived"),
            bytesReceived: uint64("bytesReceived"),
            totalSamplesReceived: uint64("totalSamplesReceived"),
            concealedSamples: uint64("concealedSamples"),
            totalAudioEnergy: double("totalAudioEnergy")
        )
    }

    static func from(report: RTCStatisticsReport) -> RemoteAudioStatsSample? {
        var best: RemoteAudioStatsSample?
        for stat in report.statistics.values {
            guard stat.type == "inbound-rtp" else { continue }
            let kind = (stat.values["kind"] as? String) ?? (stat.values["mediaType"] as? String)
            guard kind == "audio" else { continue }
            let candidate = from(inboundAudioValues: stat.values, timestampUS: stat.timestamp_us)
            guard let current = best else {
                best = candidate
                continue
            }
            let candidatePackets = candidate.packetsReceived ?? 0
            let currentPackets = current.packetsReceived ?? 0
            if candidatePackets > currentPackets
                || (candidatePackets == currentPackets && candidate.audioLevel > current.audioLevel)
                || (candidatePackets == currentPackets && candidate.audioLevel == current.audioLevel
                    && candidate.reportTimestampUS > current.reportTimestampUS) {
                best = candidate
            }
        }
        return best
    }
}

/// Tracks WebRTC inbound-rtp audio progress so a frozen post-tail `audioLevel` cannot hold
/// playback active forever, while late or out-of-order statistics callbacks are ignored.
struct RemoteAudioPlaybackTracker: Sendable {
    static let defaultAudioLevelThreshold = 0.005
    static let defaultStaleProgressGrace: TimeInterval = 0.8
    static let defaultEnergyEpsilon = 1e-6

    let audioLevelThreshold: Double
    let staleProgressGrace: TimeInterval

    private var lastSample: RemoteAudioStatsSample?
    private var lastProgressUptime: TimeInterval?
    private var lastAcceptedResult: RemoteSpeechSample = .quiet

    init(
        audioLevelThreshold: Double = RemoteAudioPlaybackTracker.defaultAudioLevelThreshold,
        staleProgressGrace: TimeInterval = RemoteAudioPlaybackTracker.defaultStaleProgressGrace
    ) {
        self.audioLevelThreshold = audioLevelThreshold
        self.staleProgressGrace = staleProgressGrace
    }

    mutating func reset() {
        lastSample = nil
        lastProgressUptime = nil
        lastAcceptedResult = .quiet
    }

    mutating func evaluate(_ sample: RemoteAudioStatsSample?, at nowUptime: TimeInterval) -> RemoteSpeechSample {
        guard let sample else {
            lastSample = nil
            lastProgressUptime = nil
            lastAcceptedResult = .quiet
            return .quiet
        }

        if let previous = lastSample,
           sample.reportTimestampUS > 0,
           previous.reportTimestampUS > 0,
           sample.reportTimestampUS < previous.reportTimestampUS {
            // Late / out-of-order statistics callback: keep prior non-fresh verdict instead of refreshing.
            switch lastAcceptedResult {
            case .active:
                return .active(freshMedia: false)
            case .quiet, .stale:
                return lastAcceptedResult
            }
        }

        let aboveThreshold = sample.audioLevel > audioLevelThreshold
        guard sample.hasMediaCounters else {
            lastSample = sample
            let verdict: RemoteSpeechSample = aboveThreshold ? .active(freshMedia: false) : .quiet
            lastAcceptedResult = verdict
            return verdict
        }

        let advanced: Bool
        if let previous = lastSample {
            let packetsAdvanced = (sample.packetsReceived ?? 0) > (previous.packetsReceived ?? 0)
            let bytesAdvanced = (sample.bytesReceived ?? 0) > (previous.bytesReceived ?? 0)
            let samplesDelta = (sample.totalSamplesReceived ?? 0) >= (previous.totalSamplesReceived ?? 0)
                ? (sample.totalSamplesReceived ?? 0) - (previous.totalSamplesReceived ?? 0)
                : 0
            let concealedDelta = (sample.concealedSamples ?? 0) >= (previous.concealedSamples ?? 0)
                ? (sample.concealedSamples ?? 0) - (previous.concealedSamples ?? 0)
                : 0
            let nonConcealedSamplesAdvanced = samplesDelta > concealedDelta
            let energyAdvanced: Bool
            if let nowEnergy = sample.totalAudioEnergy, let prevEnergy = previous.totalAudioEnergy {
                energyAdvanced = (nowEnergy - prevEnergy) > Self.defaultEnergyEpsilon
            } else {
                energyAdvanced = false
            }
            advanced = packetsAdvanced || bytesAdvanced || nonConcealedSamplesAdvanced || energyAdvanced
        } else {
            let hasAnyMedia = (sample.packetsReceived ?? 0) > 0
                || (sample.bytesReceived ?? 0) > 0
                || (sample.totalSamplesReceived ?? 0) > 0
                || (sample.totalAudioEnergy ?? 0) > Self.defaultEnergyEpsilon
            advanced = hasAnyMedia
        }

        lastSample = sample
        if advanced {
            lastProgressUptime = nowUptime
            let verdict: RemoteSpeechSample = aboveThreshold ? .active(freshMedia: true) : .quiet
            lastAcceptedResult = verdict
            return verdict
        }

        guard aboveThreshold else {
            lastAcceptedResult = .quiet
            return .quiet
        }

        let reference = lastProgressUptime ?? nowUptime
        if lastProgressUptime == nil {
            lastProgressUptime = nowUptime
        }
        if nowUptime - reference >= staleProgressGrace {
            lastAcceptedResult = .stale
            return .stale
        }
        let verdict: RemoteSpeechSample = .active(freshMedia: false)
        lastAcceptedResult = verdict
        return verdict
    }
}

/// Pure decision policy for background voice idle shutdown.
/// Preserves active foreground sessions, running tasks, and initial background capture windows,
/// while closing immediately once a background turn or reply finishes or when an idle session backgrounds.
enum VoiceBackgroundIdleAction: Equatable, Sendable {
    case keepOpen
    case closeImmediately(reason: String)
    case closeAfter(delay: Duration, reason: String)
}

struct VoiceBackgroundIdlePolicy: Sendable {
    static let initialUtteranceWindow: Duration = .seconds(15)

    static func evaluate(
        inBackground: Bool,
        isIdle: Bool,
        awaitingPhoneTaskReturn: Bool,
        hasCompletedTurn: Bool,
        hasUserTurn: Bool,
        startedInBackgroundForInitialUtterance: Bool,
        openingBufferedDuration: Duration
    ) -> VoiceBackgroundIdleAction {
        guard inBackground, isIdle else { return .keepOpen }
        if awaitingPhoneTaskReturn {
            return .closeAfter(delay: .seconds(60), reason: "no follow-up after phone task")
        }
        if !hasCompletedTurn && !hasUserTurn && (startedInBackgroundForInitialUtterance || openingBufferedDuration > .zero) {
            let delay = initialUtteranceWindow + openingBufferedDuration
            return .closeAfter(delay: delay, reason: "no opening speech arrived in the background")
        }
        if hasCompletedTurn {
            return .closeImmediately(reason: "background voice turn completed")
        }
        return .closeImmediately(reason: "voice session idle in the background")
    }
}

/// Pure playback completion guard independent of repeated remote audio levels.
/// Bounds how long playback can remain stuck in `.speaking` after backend/response completion
/// when a playback-end signal never arrives, without cutting off normal active speech.
struct VoicePlaybackCompletionPolicy: Sendable {
    static let backendNoSpeechDrainGrace: TimeInterval = 2.0
    static let stalePreBackendLevelGraceBackground: TimeInterval = 6.0
    static let stalePreBackendLevelGraceForeground: TimeInterval = 10.0
    static let nonFreshMediaGrace: TimeInterval = 3.0
    static let backendSpeechMissingEndBackgroundCap: TimeInterval = 30.0
    static let backendSpeechMissingEndForegroundCap: TimeInterval = 50.0
    static let backendFreshSpeechHardCapBackground: TimeInterval = 60.0
    static let backendFreshSpeechHardCapForeground: TimeInterval = 90.0
    static let realtimeMissingStopBackgroundCap: TimeInterval = 8.0
    static let realtimeMissingStopForegroundCap: TimeInterval = 15.0
    static let realtimeFreshSpeechPollInterval: TimeInterval = 2.0
    static let realtimeFreshSpeechHardCapBackground: TimeInterval = 60.0
    static let realtimeFreshSpeechHardCapForeground: TimeInterval = 90.0

    struct BackendCompletionWindow: Equatable, Sendable {
        let completedAt: Date
        let hasSpeech: Bool
        let wasAudibleAtCompletion: Bool
        var sawQuietSinceCompletion = false
        var sawFreshStartSinceCompletion = false
        var transcriptReceivedAt: Date?
        var transcriptChars = 0
    }

    static func transcriptDrainAllowance(characters: Int) -> TimeInterval {
        let estimated = Double(max(0, characters)) * 0.35 + 10.0
        return max(10.0, min(60.0, estimated))
    }

    static func forcedStopReason(
        window: BackendCompletionWindow,
        now: Date,
        inBackground: Bool,
        freshMedia: Bool,
        nonFreshSince: Date?
    ) -> String? {
        let elapsedSinceCompletion = now.timeIntervalSince(window.completedAt)
        if !window.hasSpeech {
            if elapsedSinceCompletion >= backendNoSpeechDrainGrace {
                return "backend completed with no final speech"
            }
            return nil
        }

        if !freshMedia, let nonFreshSince, now.timeIntervalSince(nonFreshSince) >= nonFreshMediaGrace {
            return "remote audio stalled without media progress after backend completion"
        }

        if window.wasAudibleAtCompletion && !window.sawQuietSinceCompletion && window.transcriptReceivedAt == nil {
            let cap = inBackground ? stalePreBackendLevelGraceBackground : stalePreBackendLevelGraceForeground
            if elapsedSinceCompletion >= cap {
                return "pre-completion playback level did not clear after backend completion"
            }
        }

        if let transcriptAt = window.transcriptReceivedAt {
            let allowance = transcriptDrainAllowance(characters: window.transcriptChars)
            if now.timeIntervalSince(transcriptAt) >= allowance {
                return "playback end signal missing after final transcript"
            }
        }

        let hardCap: TimeInterval
        if freshMedia {
            hardCap = inBackground ? backendFreshSpeechHardCapBackground : backendFreshSpeechHardCapForeground
        } else {
            hardCap = inBackground ? backendSpeechMissingEndBackgroundCap : backendSpeechMissingEndForegroundCap
        }
        if elapsedSinceCompletion >= hardCap {
            return "playback end signal missing after backend completion"
        }
        return nil
    }
}

/// Pure policy governing audio interruption recovery and external media yielding.
/// Shared by `OpeningVoiceAudio`, `VoiceSocketLink`, `VoiceLink`, `Dictation`, and `VoiceModel`.
struct VoiceAudioInterruptionPolicy: Sendable {
    enum InterruptionBeganAction: Equatable, Sendable {
        case ignoreInputMuteOnly
        case releaseAudioSession
    }

    enum InterruptionEndedAction: Equatable, Sendable {
        case allowRecovery
        case stayReleased(reason: String)
    }

    static func onBegan(reason: AVAudioSession.InterruptionReason?) -> InterruptionBeganAction {
        if reason == .builtInMicMuted {
            return .ignoreInputMuteOnly
        }
        return .releaseAudioSession
    }

    static func onEnded(
        hasOptionsKey: Bool,
        shouldResume: Bool,
        interruptedByExternalAudio: Bool,
        otherAudioPlaying: Bool,
        secondaryAudioSilenced: Bool,
        inBackground: Bool,
        hasActiveBackgroundGrant: Bool
    ) -> InterruptionEndedAction {
        if otherAudioPlaying || secondaryAudioSilenced {
            return .stayReleased(reason: "external audio is active")
        }
        if hasOptionsKey && !shouldResume {
            return .stayReleased(reason: "system did not request resume")
        }
        if interruptedByExternalAudio && !shouldResume {
            return .stayReleased(reason: "external interruption ended without resume permission")
        }
        if inBackground && !hasActiveBackgroundGrant {
            return .stayReleased(reason: "background without active recording grant")
        }
        return .allowRecovery
    }
}

/// Anonymous technical snapshot of `AVAudioSession` state for diagnostic logging.
/// Never logs user-defined device names (`portName`), hardware UIDs/MACs, or private content.
struct VoiceAudioSessionSnapshot: Equatable, Sendable {
    let category: String
    let mode: String
    let options: String
    let inputs: [String]
    let outputs: [String]
    let sampleRate: Int
    let inputChannels: Int
    let rtcActive: Bool
    let otherAudioPlaying: Bool
    let secondaryAudioSilenced: Bool
    let inputMuted: Bool

    @MainActor
    static func current(_ session: AVAudioSession = .sharedInstance()) -> VoiceAudioSessionSnapshot {
        VoiceAudioSessionSnapshot(
            category: session.category.rawValue,
            mode: session.mode.rawValue,
            options: formatOptions(session.categoryOptions),
            inputs: session.currentRoute.inputs.map(\.portType.rawValue),
            outputs: session.currentRoute.outputs.map(\.portType.rawValue),
            sampleRate: Int(session.sampleRate),
            inputChannels: session.inputNumberOfChannels,
            rtcActive: RTCAudioSession.sharedInstance().isActive,
            otherAudioPlaying: session.isOtherAudioPlaying,
            secondaryAudioSilenced: session.secondaryAudioShouldBeSilencedHint,
            inputMuted: AVAudioApplication.shared.isInputMuted
        )
    }

    var summary: String {
        let inList = inputs.isEmpty ? "none" : inputs.joined(separator: ",")
        let outList = outputs.isEmpty ? "none" : outputs.joined(separator: ",")
        return "cat=\(category) mode=\(mode) opts=[\(options)] in=[\(inList)] out=[\(outList)] rate=\(sampleRate) inCh=\(inputChannels) rtcActive=\(rtcActive) otherPlaying=\(otherAudioPlaying) secondarySilenced=\(secondaryAudioSilenced) inputMuted=\(inputMuted)"
    }

    static func formatOptions(_ options: AVAudioSession.CategoryOptions) -> String {
        var parts: [String] = []
        if options.contains(.mixWithOthers) { parts.append("mixWithOthers") }
        if options.contains(.duckOthers) { parts.append("duckOthers") }
        if options.contains(.defaultToSpeaker) { parts.append("defaultToSpeaker") }
        if options.contains(.allowBluetoothHFP) { parts.append("allowBluetoothHFP") }
        if options.contains(.allowBluetoothA2DP) { parts.append("allowBluetoothA2DP") }
        if options.contains(.allowAirPlay) { parts.append("allowAirPlay") }
        if options.contains(.interruptSpokenAudioAndMixWithOthers) { parts.append("interruptSpoken") }
        return parts.isEmpty ? "none" : parts.joined(separator: ",")
    }

    static func routeChangeReasonName(_ reason: AVAudioSession.RouteChangeReason) -> String {
        switch reason {
        case .unknown: "unknown"
        case .newDeviceAvailable: "newDeviceAvailable"
        case .oldDeviceUnavailable: "oldDeviceUnavailable"
        case .categoryChange: "categoryChange"
        case .override: "override"
        case .wakeFromSleep: "wakeFromSleep"
        case .noSuitableRouteForCategory: "noSuitableRouteForCategory"
        case .routeConfigurationChange: "routeConfigurationChange"
        @unknown default: "other(\(reason.rawValue))"
        }
    }

    static func interruptionReasonName(_ reason: AVAudioSession.InterruptionReason?) -> String {
        guard let reason else { return "unspecified" }
        switch reason {
        case .default: return "default"
        case .appWasSuspended: return "appWasSuspended"
        case .builtInMicMuted: return "builtInMicMuted"
        case .routeDisconnected: return "routeDisconnected"
        @unknown default: return "other(\(reason.rawValue))"
        }
    }

    static func routePorts(_ route: AVAudioSessionRouteDescription?) -> (inputs: [String], outputs: [String]) {
        guard let route else { return ([], []) }
        return (route.inputs.map(\.portType.rawValue), route.outputs.map(\.portType.rawValue))
    }
}

enum VoiceAudioSessionLog {
    @MainActor
    static func logRouteChange(
        source: String,
        notification: Notification,
        session: AVAudioSession = .sharedInstance()
    ) {
        let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
        let reason = rawReason.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:)) ?? .unknown
        let previousRoute = notification.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
        let previous = VoiceAudioSessionSnapshot.routePorts(previousRoute)
        let prevIn = previous.inputs.isEmpty ? "none" : previous.inputs.joined(separator: ",")
        let prevOut = previous.outputs.isEmpty ? "none" : previous.outputs.joined(separator: ",")
        let snapshot = VoiceAudioSessionSnapshot.current(session)
        AppLog.shared.add(
            "voice",
            "\(source) audio route changed: reason=\(VoiceAudioSessionSnapshot.routeChangeReasonName(reason)) prevIn=[\(prevIn)] prevOut=[\(prevOut)] \(snapshot.summary)"
        )
    }

    @MainActor
    static func logInterruption(
        source: String,
        type: AVAudioSession.InterruptionType,
        reason: AVAudioSession.InterruptionReason?,
        hasOptionsKey: Bool,
        shouldResume: Bool,
        action: String,
        session: AVAudioSession = .sharedInstance()
    ) {
        let snapshot = VoiceAudioSessionSnapshot.current(session)
        let phase = type == .began ? "began" : "ended"
        let reasonName = VoiceAudioSessionSnapshot.interruptionReasonName(reason)
        let resumeTag = type == .ended ? " hasOptions=\(hasOptionsKey) shouldResume=\(shouldResume)" : ""
        AppLog.shared.add(
            "voice",
            "\(source) audio interruption \(phase): reason=\(reasonName)\(resumeTag) action=\(action) \(snapshot.summary)"
        )
    }

    @MainActor
    static func logSecondaryAudioHint(
        source: String,
        began: Bool,
        action: String,
        session: AVAudioSession = .sharedInstance()
    ) {
        let snapshot = VoiceAudioSessionSnapshot.current(session)
        AppLog.shared.add(
            "voice",
            "\(source) secondary audio hint \(began ? "begin" : "end"): action=\(action) \(snapshot.summary)"
        )
    }

    @MainActor
    static func logSessionDeactivated(
        source: String,
        notifyOthers: Bool,
        error: Error? = nil,
        session: AVAudioSession = .sharedInstance()
    ) {
        let snapshot = VoiceAudioSessionSnapshot.current(session)
        if let error {
            AppLog.shared.add(
                "voice",
                "\(source) audio session deactivate failed (notifyOthers=\(notifyOthers)): \(error.localizedDescription) \(snapshot.summary)"
            )
        } else {
            AppLog.shared.add(
                "voice",
                "\(source) audio session deactivated (notifyOthers=\(notifyOthers)): \(snapshot.summary)"
            )
        }
    }
}

/// Centralizes anonymous route-change, interruption, and external media hint observation
/// for `VoiceModel` without forcing user output routes.
@MainActor
final class VoiceAudioSessionMonitor {
    enum ExternalAudioEvent: Equatable, Sendable {
        case interruptionBegan(reason: AVAudioSession.InterruptionReason?)
        case secondaryAudioSilencedBegan
    }

    private let center: NotificationCenter
    private let source: String
    private let isActive: @MainActor () -> Bool
    private let onExternalAudio: @MainActor (ExternalAudioEvent) -> Void
    private var observers: [NSObjectProtocol] = []

    init(
        source: String = "voice",
        notificationCenter: NotificationCenter = .default,
        isActive: @escaping @MainActor () -> Bool,
        onExternalAudio: @escaping @MainActor (ExternalAudioEvent) -> Void
    ) {
        self.source = source
        self.center = notificationCenter
        self.isActive = isActive
        self.onExternalAudio = onExternalAudio
        start()
    }

    isolated deinit {
        stop()
    }

    func stop() {
        for observer in observers {
            center.removeObserver(observer)
        }
        observers.removeAll()
    }

    private func start() {
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, self.isActive() else { return }
                VoiceAudioSessionLog.logRouteChange(source: self.source, notification: note)
            }
        })

        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, self.isActive() else { return }
                guard let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
                let rawReason = note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt
                let reason = rawReason.flatMap(AVAudioSession.InterruptionReason.init(rawValue:))
                let rawOptions = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
                let shouldResume = rawOptions.map { AVAudioSession.InterruptionOptions(rawValue: $0).contains(.shouldResume) } ?? false
                switch type {
                case .began:
                    let decision = VoiceAudioInterruptionPolicy.onBegan(reason: reason)
                    let action = decision == .releaseAudioSession ? "release" : "ignore_input_mute"
                    VoiceAudioSessionLog.logInterruption(
                        source: self.source,
                        type: .began,
                        reason: reason,
                        hasOptionsKey: false,
                        shouldResume: false,
                        action: action
                    )
                    if decision == .releaseAudioSession {
                        self.onExternalAudio(.interruptionBegan(reason: reason))
                    }
                case .ended:
                    VoiceAudioSessionLog.logInterruption(
                        source: self.source,
                        type: .ended,
                        reason: reason,
                        hasOptionsKey: rawOptions != nil,
                        shouldResume: shouldResume,
                        action: "no_auto_reclaim"
                    )
                @unknown default:
                    break
                }
            }
        })

        observers.append(center.addObserver(forName: AVAudioSession.silenceSecondaryAudioHintNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, self.isActive() else { return }
                guard let raw = note.userInfo?[AVAudioSessionSilenceSecondaryAudioHintTypeKey] as? UInt,
                      let type = AVAudioSession.SilenceSecondaryAudioHintType(rawValue: raw) else { return }
                switch type {
                case .begin:
                    VoiceAudioSessionLog.logSecondaryAudioHint(source: self.source, began: true, action: "release")
                    self.onExternalAudio(.secondaryAudioSilencedBegan)
                case .end:
                    VoiceAudioSessionLog.logSecondaryAudioHint(source: self.source, began: false, action: "stay_released")
                @unknown default:
                    break
                }
            }
        })
    }
}
