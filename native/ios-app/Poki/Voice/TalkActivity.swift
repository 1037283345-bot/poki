import Foundation

// A talk that shows on the Live Activity and can be ended there is the interaction of pull request #250;
// the code is written here. The talk goes into the state's existing `voice` field, follows the talk's
// phase, and takes the Live Activity with it when it ends only if nothing else is on it.

/// Result of attempting to start Talk Here in the background.
enum TalkHereOutcome: Equatable, Sendable {
    case started
    case liveActivityUnavailable
    case microphoneUnavailable
    case lost(String)
    case superseded
    case ended
}

/// The Live Activity during a talk with Poki, in front and while a step of the talk has Poki in another
/// app: it says whether Poki is listening, working or speaking, and its End ends the talk.
@MainActor
final class TalkActivity {
    private let voice: VoiceModel
    private let activity: ActivityController
    private let deviceName: @MainActor () -> String
    /// Poki is on: its Live Activity stays when the talk ends.
    private let keepsActivity: @MainActor () -> Bool
    /// The talk went off.
    private let ended: @MainActor () -> Void
    /// End on the Live Activity: what stops with the talk.
    private let endFromLiveActivityAction: (@MainActor () -> Void)?
    private var shown: PokiState.Voice?
    private var wasFastVoice = false
    private var wasMidTurn = false
    private var activeIntentToken: UUID?
    /// What EndTalkIntent's notification reaches; it holds this weakly, so an ended TalkActivity hears nothing.
    private let mailbox: Mailbox

    init(voice: VoiceModel, activity: ActivityController, deviceName: @escaping @MainActor () -> String,
         keepsActivity: @escaping @MainActor () -> Bool, ended: @escaping @MainActor () -> Void = {},
         endFromLiveActivity: (@MainActor () -> Void)? = nil) {
        self.voice = voice
        self.activity = activity
        self.deviceName = deviceName
        self.keepsActivity = keepsActivity
        self.ended = ended
        endFromLiveActivityAction = endFromLiveActivity
        mailbox = Mailbox()
        mailbox.owner = self
        mailbox.listen()
        follow()
    }

    /// The talk's state as the Live Activity says it: nil while no talk is on.
    static func state(of voice: VoiceModel) -> PokiState.Voice? {
        guard voice.isOn else { return nil }
        if let fast = voice.fastVoiceStatus {
            switch fast {
            case .listening: return .listening
            case .working: return .working
            case .typing: return .typing
            }
        }
        if voice.waitsForOpeningDictation { return .finishingOpening }
        switch voice.phase {
        case .off, .lost: return nil
        case .connecting: return voice.isCapturingOpening ? .listening : .connecting
        case .listening, .hearing: return .listening
        case .thinking: return .thinking
        case .speaking: return .speaking
        }
    }

    private func follow() {
        withObservationTracking { show(Self.state(of: voice)); turn(voice.midTurn) } onChange: { [weak self] in
            Task { @MainActor in self?.follow() }
        }
    }

    private func show(_ talk: PokiState.Voice?, fromIntent: Bool = false) {
        guard talk != shown else { return }
        let started = shown == nil
        let isFastVoice = voice.isFastVoiceActive
        let endedFastVoice = talk == nil && wasFastVoice
        shown = talk
        if talk != nil {
            wasFastVoice = isFastVoice
        } else {
            wasFastVoice = false
            activity.beforeRecordingActivityEnds = nil
            // Standard Voice folds its own working run immediately when ending. Fast Voice never
            // emits normal run events onto the Live Activity, so it only clears `state.voice`
            // without reading normal-task approvals/handoffs or folding another task's run.
            if !started, !endedFastVoice {
                activity.finishVoiceTurn(clearingVoice: true)
            }
        }
        activity.showVoice(talk)
        // Started from a tap in Poki, or from Talk Here's intent: the times iOS lets a Live Activity start.
        if started, talk != nil { activity.start(deviceName: deviceName(), fromIntent: fromIntent) }
        // Only a Live Activity that shows nothing else goes with the talk: an approval, a hand-off, a
        // problem, pairing or setup stays.
        if talk == nil, !keepsActivity(), activity.state.phase == .idle { activity.end() }
        if talk == nil, !started { ended() }
    }

    /// Phone steps belong to the turn. The Live Activity stays with the ongoing conversation.
    private func turn(_ mid: Bool) {
        defer { wasMidTurn = mid }
        if wasMidTurn, !mid, voice.isOn, !voice.isFastVoiceActive { activity.finishVoiceTurn() }
    }

    private func lostActivity(session: Int) -> TalkHereOutcome {
        voice.claimRecoveryAfterActivityLoss(session: session) ? .liveActivityUnavailable : .ended
    }

    /// Talk Here (TalkHereIntent), with Poki in the background: the Live Activity starts first in
    /// Connecting while the intent runs, and switches to Listening once background capture starts,
    /// because iOS ends an app that records in the background without an active Live Activity.
    func startHere(
        presentSpeechPermission: SpeechPermissionPresenter = { request in await request() }
    ) async -> TalkHereOutcome {
        guard !Task.isCancelled else { return .ended }
        let intentToken = UUID()
        let grant = voice.makeBackgroundRecordingGrant(token: intentToken)
        var claimedSession: Int?
        var activityLoss: TalkHereOutcome?
        var captureFailed = false
        defer {
            voice.endBackgroundRecordingGrant(token: intentToken)
            if activeIntentToken == intentToken {
                activeIntentToken = nil
                if claimedSession != nil {
                    show(Self.state(of: voice))
                }
            }
        }
        let startResult = await voice.start(
            captureOpening: true,
            backgroundRecordingGrant: grant,
            canStartBackgroundCapture: {
                guard self.activeIntentToken == intentToken, let claimedSession else { return false }
                guard self.activity.hasActiveRecordingActivity else {
                    activityLoss = self.lostActivity(session: claimedSession)
                    return false
                }
                return true
            },
            onBackgroundCaptureFailure: { captureFailed = true },
            presentSpeechPermission: presentSpeechPermission,
            onSessionClaimed: { sessionNumber in
                self.activeIntentToken = intentToken
                claimedSession = sessionNumber
                self.show(.connecting, fromIntent: true)
                guard self.activity.hasActiveRecordingActivity else {
                    activityLoss = .liveActivityUnavailable
                    if self.activeIntentToken == intentToken {
                        self.activeIntentToken = nil
                        self.show(nil)
                    }
                    claimedSession = nil
                    return false
                }
                self.activity.beforeRecordingActivityEnds = { [weak self] in
                    guard let self, self.voice.ownsSession(sessionNumber), self.voice.needsRecordingActivity else { return }
                    activityLoss = self.lostActivity(session: sessionNumber)
                    self.voice.stop(immediately: true)
                }
                AppLog.shared.add("voice", "Poki Voice: Live Activity ready before capture")
                return true
            }
        )
        func stopAndSync(_ session: Int, log message: String? = nil, outcome: TalkHereOutcome) -> TalkHereOutcome {
            if let message { AppLog.shared.add("voice", message) }
            voice.stop(ifOwningSession: session)
            show(Self.state(of: voice))
            return outcome
        }
        func checkActiveSession(_ startedSession: Int) -> TalkHereOutcome? {
            guard activeIntentToken == intentToken else { return .superseded }
            if let why = voice.lostReason(forSession: startedSession) {
                show(Self.state(of: voice))
                return .lost(why)
            }
            guard voice.ownsSession(startedSession) else {
                show(Self.state(of: voice))
                return .ended
            }
            show(Self.state(of: voice))
            return voice.isOn ? nil : .ended
        }
        if let activityLoss {
            if Task.isCancelled { return .ended }
            if claimedSession != nil, activeIntentToken != intentToken { return .superseded }
            return activityLoss
        }
        guard let startedSession = startResult else {
            if let claimedSession, activeIntentToken == intentToken {
                if Task.isCancelled, voice.ownsSession(claimedSession) { voice.stop(ifOwningSession: claimedSession) }
                show(Self.state(of: voice))
                if captureFailed, !Task.isCancelled { return .microphoneUnavailable }
                return voice.lostReason(forSession: claimedSession).map(TalkHereOutcome.lost) ?? .ended
            }
            return Task.isCancelled ? .ended : .superseded
        }
        guard activeIntentToken == intentToken else { return .superseded }
        if Task.isCancelled {
            return voice.ownsSession(startedSession) ? stopAndSync(startedSession, outcome: .ended) : .ended
        }
        if let earlyOutcome = checkActiveSession(startedSession) { return earlyOutcome }
        // Capture was verified before connecting. A later interruption may have stopped the unit.
        guard !voice.needsRecordingActivity || activity.hasActiveRecordingActivity else {
            return stopAndSync(startedSession, outcome: lostActivity(session: startedSession))
        }
        guard voice.ensureBackgroundAudioActive(session: startedSession) else {
            return stopAndSync(startedSession, log: "Poki Voice: background audio inactive after connecting", outcome: .microphoneUnavailable)
        }
        return .started
    }

    fileprivate func endFromLiveActivity() {
        PokiEntry.shared.cancelTalkRecovery()
        guard voice.isOn else { return }
        AppLog.shared.add("voice", "the talk was ended from the Live Activity")
        if let endFromLiveActivityAction { endFromLiveActivityAction() } else { voice.stop() }
    }

    private final class Mailbox {
        weak var owner: TalkActivity?

        func listen() {
            let observer = Unmanaged.passUnretained(self).toOpaque()
            CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), observer, { _, observer, _, _, _ in
                guard let observer else { return }
                let mailbox = Unmanaged<Mailbox>.fromOpaque(observer).takeUnretainedValue()
                Task { @MainActor in mailbox.owner?.endFromLiveActivity() }
            }, TalkSignal.end as CFString, nil, .deliverImmediately)
        }

        deinit {
            CFNotificationCenterRemoveObserver(CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque(),
                                               CFNotificationName(TalkSignal.end as CFString), nil)
        }
    }
}
