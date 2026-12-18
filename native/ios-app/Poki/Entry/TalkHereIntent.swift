import AppIntents
import AVFAudio
import UIKit

extension TalkHereIntent: ForegroundContinuableIntent {
    @MainActor
    func perform() async throws -> some IntentResult {
        let keeper = AskPoki.app?.background
        keeper?.beginRecordingIntent()
        defer { keeper?.endRecordingIntent() }
        try Task.checkCancellation()
        if PokiEntry.shared.cancelTalkRecovery() {
            AppLog.shared.add("voice", "Poki Voice: repeat cancelled foreground retry")
            return .result()
        }
        guard let app = AskPoki.app, let chat = AskPoki.chat else {
            return try await openPoki(LocalizedStringResource("Poki wasn’t ready. Try again in a moment.", table: "Entry"))
        }
        if chat.running || ChatModel.delegatedBusy != nil || AskPoki.liveSessionID != nil {
            return try await openPoki(LocalizedStringResource("Poki is doing a task. Here it is.", table: "Entry"), request: .show)
        }
        if app.voice.finishOpeningDictation() { return .result() }
        if app.voice.isOn {
            AppLog.shared.add("voice", "Poki Voice ended the talk")
            app.stopTalkByOwner()
            return .result()
        }
        if let why = Self.whyPokiOpens(app) { return try await openPoki(why) }
        VoiceOpeningFeedback.vibrate()
        AppLog.shared.add("voice", "Poki Voice: starting with Live Activity")
        app.prepareForTask()
        let outcome = await app.talkHere(presentSpeechPermission: presentSpeechPermission)
        switch outcome {
        case .liveActivityUnavailable, .microphoneUnavailable:
            let reason = outcome == .microphoneUnavailable ? "microphone" : "activity"
            AppLog.shared.add("voice", "Poki Voice: requesting foreground recovery (\(reason))")
            return try await recoverInForeground(captureFailure: outcome == .microphoneUnavailable ? app.voice.fastVoiceCaptureFailure : nil)
        case .lost(let why):
            throw TalkHereError(why: why)
        case .superseded, .ended, .started:
            return .result()
        }
    }

    @MainActor
    private func recoverInForeground(captureFailure: String?) async throws -> IntentResultContainer<Never, Never, Never, Never> {
        do {
            try await PokiEntry.shared.requestTalkRecovery {
                if UIApplication.shared.applicationState == .active { return }
                if #available(iOS 26.0, *) {
                    let mode = systemContext.currentMode
                    if mode == .foreground { return }
                    guard mode.canContinueInForeground else {
                        AppLog.shared.add("voice", "Poki Voice: foreground unavailable")
                        if let captureFailure { throw TalkHereError(why: captureFailure) }
                        throw CancellationError()
                    }
                    try await continueInForeground(alwaysConfirm: false)
                } else {
                    try await requestToContinueInForeground(continuation: {})
                }
            }
            if case .recoverTalk = PokiEntry.shared.pending {
                AppLog.shared.add("voice", "Poki Voice: waiting for active scene")
            } else {
                AppLog.shared.add("voice", "Poki Voice: recovery superseded")
            }
        } catch is CancellationError {
            AppLog.shared.add("voice", "Poki Voice: foreground continuation cancelled")
        } catch {
            AppLog.shared.add("voice", "Poki Voice: foreground continuation failed code=\((error as NSError).code)")
            if let captureFailure { throw TalkHereError(why: captureFailure) }
        }
        return .result()
    }

    @MainActor
    private func presentSpeechPermission(_ request: @MainActor () async -> Bool) async -> Bool {
        if UIApplication.shared.applicationState == .active { return await request() }
        let dialog = IntentDialog(LocalizedStringResource("Open Poki to allow on-device speech recognition for when voice can’t connect.", table: "Entry"))
        do {
            if #available(iOS 26.0, *) {
                let mode = systemContext.currentMode
                if mode != .foreground {
                    guard mode.canContinueInForeground else { return false }
                    try await continueInForeground(dialog, alwaysConfirm: false)
                }
                return await request()
            }
            return try await requestToContinueInForeground(dialog, continuation: request)
        } catch {
            return false
        }
    }

    /// Why the talk has to start in Poki instead, in the words the shortcut shows; nil when it can start here.
    @MainActor
    private static func whyPokiOpens(_ app: AppModel) -> LocalizedStringResource? {
        if FirstRun.isDue() || app.pairingUnderWay { return LocalizedStringResource("Finish setting up Poki first.", table: "Entry") }
        if !app.voice.canTalkLive { return LocalizedStringResource("Set up Poki’s voice first.", table: "Entry") }
        if AVAudioApplication.shared.recordPermission != .granted { return LocalizedStringResource("Allow Poki to use the microphone first.", table: "Entry") }
        return nil
    }

    @MainActor
    private func openPoki(_ words: LocalizedStringResource, request: PokiEntry.Request = .talk) async throws -> IntentResultContainer<Never, Never, Never, Never> {
        if UIApplication.shared.applicationState != .active {
            if #available(iOS 26.0, *) {
                if systemContext.currentMode != .foreground {
                    try await continueInForeground(IntentDialog(words), alwaysConfirm: false)
                }
            } else {
                try await requestToContinueInForeground(IntentDialog(words), continuation: {})
            }
        }
        try Task.checkCancellation()
        // Fast Voice explains a denied microphone in its normal start path.
        let denied = AVAudioApplication.shared.recordPermission == .denied
        let showOnly = denied && AskPoki.app?.voice.fastVoiceEnabled != true
        PokiEntry.shared.ask(showOnly ? .show : request)
        return .result()
    }
}

/// The talk could not connect: the shortcut says why, in the talk's own words.
private struct TalkHereError: LocalizedError {
    let why: String
    var errorDescription: String? { why }
}

#if POKI_SIRI_TOOLS
// A tool for Siri AI. This is what @AppIntent(.tool) adds, written out: the macro needs iOS 27.3,
// and Poki runs from iOS 18, so only the conformance is limited to 27.3 and the intent stays
// available (with its App Shortcut and control) on earlier versions.
@available(iOS 27.3, *)
extension TalkHereIntent: ToolIntent {}
#endif
