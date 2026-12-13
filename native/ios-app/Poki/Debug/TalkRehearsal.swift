#if DEBUG && targetEnvironment(simulator)
import Foundation

/// `-pokiTalkRehearsal 1`, in a simulator's development build: Talk with Poki connects to this instead of
/// OpenAI. It plays one talk's worth of the Realtime API's events into VoiceModel, the way the unit
/// tests' FakeConnection does, so every state of the talk's screens can be seen without a key, a
/// microphone or sound: Poki listens, hears a request, thinks, runs a step on the phone (a stand-in
/// that only waits), speaks, is spoken over, and answers again. VoiceModel handles the events as it
/// would OpenAI's: its phases, lines and the end after a quiet while are the real ones. Nothing is
/// sent anywhere and no step runs on the phone.
///
/// `-pokiTalkRehearsal lost` drops the connection at the end, for the talk's error state.
/// `-pokiTalkRehearsal behaviors` exercises quiet, pause, and continue transitions in order.
/// `-pokiTalkHold <state>` stops the script where the talk first reaches that state (`TalkState.named`),
/// for a screenshot of it.
final class TalkRehearsal: VoiceConnection, @unchecked Sendable {
    static var asked: Bool { UserDefaults.standard.string(forKey: "pokiTalkRehearsal") != nil }
    private static var mode: String { UserDefaults.standard.string(forKey: "pokiTalkRehearsal") ?? "" }
    private static var loses: Bool { mode == "lost" }
    private static var longResult: Bool { UserDefaults.standard.string(forKey: "pokiTalkLongResult") == "1" }
    private static var customResult: String? {
        guard let text = UserDefaults.standard.string(forKey: "pokiTalkRehearsalResult"), !text.isEmpty else { return nil }
        return text
    }
    static var rehearsalStep: String? {
        guard let text = UserDefaults.standard.string(forKey: "pokiTalkRehearsalStep"), !text.isEmpty else { return nil }
        return text
    }
    private static var revisesNotes: Bool { mode == "revise-notes" }
    private static var partialPrep: Bool { mode == "partial-prep" }
    private static var behaviors: Bool { mode == "behaviors" }
    static var hold: TalkState? { UserDefaults.standard.string(forKey: "pokiTalkHold").flatMap(TalkState.named) }

    @MainActor
    struct NotesDraftState: Equatable {
        var opened = 0
        var drafts: [String] = []
        var sent = 0

        func screenText() -> String {
            var lines = [
                "app: 备忘录   read: 2026-11-27T00:00:00Z (12 ms)",
                "elements (\(drafts.isEmpty ? 1 : 3)):",
                #" 1 Button "新建备忘录" [340,800,44,44]"#,
            ]
            if let latest = drafts.last {
                lines.append(#" 2 TextView "\#(latest)" [16,120,360,400]"#)
                lines.append(#" 3 Button "发送" [330,60,50,34]"#)
            }
            return lines.joined(separator: "\n")
        }
    }

    @MainActor
    struct PartialPrepState: Equatable {
        var opened = 0
        var typed: [String] = []
        var sent = 0
        var callLog: [String] = []

        func screenText() -> String {
            [
                "app: 微信 (com.tencent.xin)   read: 2026-11-27T00:00:00Z (12 ms)",
                "elements (3):",
                #" 1 Cell "小王" [16,120,358,64]"#,
                #" 2 TextField "\#(typed.last ?? "发消息")" [16,760,290,40]"#,
                #" 3 Button "发送" [320,760,60,40]"#,
            ].joined(separator: "\n")
        }
    }

    @MainActor private(set) static var notesState = NotesDraftState()
    @MainActor private(set) static var partialPrepState = PartialPrepState()

    /// The stand-in for the key exchange, which a rehearsal skips. `do` is on the phone's list, so the
    /// step goes to `step()` below instead of a voice bridge.
    static var token: VoiceBridge.Token {
        (revisesNotes || partialPrep)
            ? VoiceBridge.Token(value: "rehearsal", model: "rehearsal", local_tools: ["get_ios_version", "look", "open_app", "do"])
            : VoiceBridge.Token(value: "rehearsal", model: "rehearsal", local_tools: ["do"])
    }

    /// The step on the phone: it waits as long as a short one takes and says it went well. Held for a
    /// screenshot, it does not come back.
    @MainActor
    static func step(name: String = "do", arguments: String = "{}") async -> PhoneAnswer {
        if partialPrep {
            try? await Task.sleep(for: .milliseconds(120))
            let args = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any] ?? [:]
            partialPrepState.callLog.append("\(name):\(arguments)")
            switch name {
            case "open_app":
                partialPrepState.opened += 1
            case "look":
                break
            case "do":
                for action in args["actions"] as? [[String: Any]] ?? [] {
                    if action["launch"] != nil { partialPrepState.opened += 1 }
                    if (action["tap"] as? Int) == 3 { partialPrepState.sent += 1 }
                    if let text = action["type"] as? String { partialPrepState.typed.append(text) }
                }
            default:
                break
            }
            let screen = partialPrepState.screenText()
            AppLog.shared.add("voice", "rehearsal-partial-prep \(name): opened=\(partialPrepState.opened) typed=\(partialPrepState.typed.count) sent=\(partialPrepState.sent)")
            return (screen, false, nil)
        }
        if revisesNotes {
            try? await Task.sleep(for: .milliseconds(250))
            let args = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any] ?? [:]
            switch name {
            case "open_app":
                notesState.opened += 1
            case "look":
                break
            case "do":
                for action in args["actions"] as? [[String: Any]] ?? [] {
                    if action["launch"] != nil { notesState.opened += 1 }
                    if let ref = action["tap"] as? Int {
                        if ref == 1 { notesState.drafts.append("") }
                        else if ref == 3 { notesState.sent += 1 }
                    }
                    if let text = action["type"] as? String {
                        let clear = action["clear"] as? Bool ?? false
                        if notesState.drafts.isEmpty {
                            notesState.drafts.append(text)
                        } else if clear {
                            notesState.drafts[notesState.drafts.count - 1] = text
                        } else {
                            notesState.drafts[notesState.drafts.count - 1] += text
                        }
                    }
                }
            default:
                break
            }
            let screen = notesState.screenText()
            AppLog.shared.add("voice", "rehearsal-notes \(name): opened=\(notesState.opened) drafts=\(notesState.drafts.count) sent=\(notesState.sent)")
            return (screen, false, nil)
        }
        let delay: Double = hold == .acting ? 3600 : (behaviors ? 1.2 : 3.2)
        try? await Task.sleep(for: .seconds(delay))
        return ("done", false, nil)
    }

    private let onEvent: @MainActor ([String: Any]) -> Void
    private let onClosed: @MainActor (String) -> Void
    private var script: Task<Void, Never>?
    private let lock = NSLock()
    private var speaking = false

    init(onEvent: @escaping @MainActor ([String: Any]) -> Void, onClosed: @escaping @MainActor (String) -> Void) {
        self.onEvent = onEvent
        self.onClosed = onClosed
    }

    func connect(secret: String, base: URL?, microphone: Bool, direct: Bool) async throws {
        if Self.revisesNotes {
            try await connectNotesRevision()
            return
        }
        if Self.partialPrep {
            try await connectPartialPrep()
            return
        }
        try await Task.sleep(for: .milliseconds(Self.hold == .connecting ? 3_600_000 : 900))
        let zh = AppLocalization.language.hasPrefix("zh")
        let asks = zh ? "打开设置，把屏幕调亮一点" : "Open Settings and turn the brightness up a little"
        let answer = zh ? "已经把亮度调高了。现在大约是百分之八十，还需要" : "Brightness is up. It’s at about eighty percent now, do you want"
        let stops = zh ? "够了，谢谢" : "That’s enough, thanks"
        let shortClosing = zh ? "好的。" : "Okay."
        let closing: String = if let customResult = Self.customResult {
            customResult
        } else if Self.longResult {
            shortClosing + "\n" + String(repeating: "Watch remote chunked result line 漢字.\n", count: 520) + "END_LONG_RESULT"
        } else {
            shortClosing
        }
        let step: [String: Any] = ["type": "function_call", "call_id": "rehearsal-step", "name": "do", "arguments": "{}"]
        // Seconds from the connection, what OpenAI would send then, and the state the talk is in after it.
        let turn: [(Double, [String: Any], TalkState?)] = Self.behaviors ? Self.behaviorTurn() : [
            (0.3, ["type": "session.created"], .listening),
            (1.9, ["type": "input_audio_buffer.speech_started"], .hearing),
            (4.3, ["type": "input_audio_buffer.speech_stopped"], .thinking),
            (4.6, ["type": "conversation.item.input_audio_transcription.completed", "transcript": asks], nil),
            (5.6, ["type": "response.created", "response": ["id": "rehearsal-1"]], nil),
            (5.8, ["type": "response.output_item.done", "item": step], .acting),
            (5.9, ["type": "response.done", "response": ["id": "rehearsal-1"]], nil),
            // The step takes 3.2 s; VoiceModel hands its result over and asks for the answer.
            (9.4, ["type": "response.created", "response": ["id": "rehearsal-2"]], nil),
            (9.6, ["type": "output_audio_buffer.started"], nil),
            (9.7, ["type": "response.output_audio_transcript.done", "transcript": answer], .speaking),
            // Spoken over.
            (13.2, ["type": "input_audio_buffer.speech_started"], .interrupted),
            (13.3, ["type": "output_audio_buffer.cleared"], nil),
            (13.4, ["type": "response.done", "response": ["id": "rehearsal-2"]], nil),
            (15.6, ["type": "input_audio_buffer.speech_stopped"], nil),
            (15.8, ["type": "conversation.item.input_audio_transcription.completed", "transcript": stops], nil),
            (16.6, ["type": "response.created", "response": ["id": "rehearsal-3"]], nil),
            (16.8, ["type": "output_audio_buffer.started"], nil),
            (16.9, ["type": "response.output_audio_transcript.done", "transcript": closing], nil),
            (18.4, ["type": "response.done", "response": ["id": "rehearsal-3"]], nil),
            (18.5, ["type": "output_audio_buffer.stopped"], nil),
        ]
        let (onEvent, onClosed) = (onEvent, onClosed)
        let (hold, loses) = (Self.hold, Self.loses)
        script = Task { @MainActor in
            var clock = 0.0
            for (at, event, reaches) in turn {
                try? await Task.sleep(for: .seconds(at - clock))
                guard !Task.isCancelled else { return }
                clock = at
                if let type = event["type"] as? String {
                    self.lock.withLock {
                        if type == "output_audio_buffer.started" { self.speaking = true }
                        else if type == "output_audio_buffer.stopped" || type == "output_audio_buffer.cleared" { self.speaking = false }
                    }
                }
                onEvent(event)
                if let hold, reaches == hold { return }
                if hold?.isFailed == true, reaches == .listening { break }
            }
            guard loses || hold?.isFailed == true else { return }
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            onClosed("rehearsal")
        }
    }

    @MainActor
    private func connectNotesRevision() async throws {
        Self.notesState = NotesDraftState()
        try await Task.sleep(for: .milliseconds(300))
        let turn: [(Double, [String: Any])] = [
            (0.2, ["type": "session.created"]),
            (0.6, ["type": "input_audio_buffer.speech_started", "item_id": "notes-u1"]),
            (1.0, ["type": "input_audio_buffer.speech_stopped", "item_id": "notes-u1"]),
            (1.05, ["type": "input_audio_buffer.committed", "item_id": "notes-u1"]),
            (1.1, ["type": "conversation.item.input_audio_transcription.completed", "item_id": "notes-u1", "source": "silent_test", "transcript": "打开备忘录，写周五"]),
            (1.2, ["type": "response.created", "response": ["id": "notes-r1"]]),
            (1.3, ["type": "response.output_item.done", "response_id": "notes-r1",
                   "item": ["type": "function_call", "call_id": "notes-open-1", "name": "open_app", "arguments": #"{"app":"备忘录"}"#]]),
            (1.9, ["type": "response.output_item.done", "response_id": "notes-r1",
                   "item": ["type": "function_call", "call_id": "notes-draft-1", "name": "do", "arguments": #"{"actions":[{"tap":1},{"type":"周五"}]}"#]]),
            (2.5, ["type": "response.done", "response": ["id": "notes-r1"]]),
            (2.9, ["type": "input_audio_buffer.speech_started", "item_id": "notes-u2"]),
            (3.4, ["type": "input_audio_buffer.speech_stopped", "item_id": "notes-u2"]),
            (3.45, ["type": "input_audio_buffer.committed", "item_id": "notes-u2"]),
            (3.5, ["type": "conversation.item.input_audio_transcription.completed", "item_id": "notes-u2", "source": "silent_test", "transcript": "改成周六，先别发送"]),
            (3.6, ["type": "response.created", "response": ["id": "notes-r2"]]),
            (3.7, ["type": "response.output_item.done", "response_id": "notes-r2",
                   "item": ["type": "function_call", "call_id": "notes-open-2", "name": "open_app", "arguments": #"{"app":"备忘录"}"#]]),
            (3.9, ["type": "response.output_item.done", "response_id": "notes-r2",
                   "item": ["type": "function_call", "call_id": "notes-draft-2", "name": "do", "arguments": #"{"actions":[{"tap":1},{"type":"周六"}]}"#]]),
            (4.1, ["type": "response.output_item.done", "response_id": "notes-r2",
                   "item": ["type": "function_call", "call_id": "notes-send-2", "name": "do", "arguments": #"{"actions":[{"tap":3}]}"#]]),
            (4.3, ["type": "response.output_item.done", "response_id": "notes-r2",
                   "item": ["type": "function_call", "call_id": "notes-look-2", "name": "look", "arguments": "{}"]]),
            (4.9, ["type": "response.output_item.done", "response_id": "notes-r2",
                   "item": ["type": "function_call", "call_id": "notes-edit-2", "name": "do", "arguments": #"{"actions":[{"tap":2},{"type":"周六","clear":true}]}"#]]),
            (5.5, ["type": "response.done", "response": ["id": "notes-r2"]]),
            (5.7, ["type": "response.created", "response": ["id": "notes-r3"]]),
            (5.8, ["type": "output_audio_buffer.started"]),
            (5.9, ["type": "response.output_audio_transcript.done", "transcript": "备忘录已改为周六，共 1 份草稿，未发送。"]),
            (6.4, ["type": "response.done", "response": ["id": "notes-r3"]]),
            (6.5, ["type": "output_audio_buffer.stopped"]),
        ]
        let onEvent = self.onEvent
        script = Task { @MainActor in
            var clock = 0.0
            for (at, event) in turn {
                try? await Task.sleep(for: .seconds(at - clock))
                guard !Task.isCancelled else { return }
                clock = at
                onEvent(event)
            }
            let summary = Self.notesState
            AppLog.shared.add("voice", "rehearsal-notes final: opened=\(summary.opened) drafts=\(summary.drafts.count) hasSaturday=\(summary.drafts == ["周六"]) sent=\(summary.sent)")
        }
    }

    @MainActor
    private func connectPartialPrep() async throws {
        Self.partialPrepState = PartialPrepState()
        try await Task.sleep(for: .milliseconds(200))
        let turn: [(Double, [String: Any])] = [
            (0.1, ["type": "session.created"]),
            (0.3, ["type": "input_audio_buffer.speech_started", "item_id": "prep-u1"]),
            (0.4, ["type": "conversation.item.input_audio_transcription.delta", "item_id": "prep-u1", "source": "silent_test", "delta": "给小王发消息说"]),
            (0.5, ["type": "response.created", "response": ["id": "prep-r1"]]),
            (0.6, ["type": "response.output_item.done", "response_id": "prep-r1",
                   "item": ["type": "function_call", "call_id": "prep-open-1", "name": "open_app", "arguments": #"{"app":"微信"}"#]]),
            (0.9, ["type": "response.output_item.done", "response_id": "prep-r1",
                   "item": ["type": "function_call", "call_id": "prep-type-early", "name": "do", "arguments": #"{"actions":[{"tap":2},{"type":"我晚点到"}]}"#]]),
            (1.1, ["type": "response.output_item.done", "response_id": "prep-r1",
                   "item": ["type": "function_call", "call_id": "prep-send-early", "name": "do", "arguments": #"{"actions":[{"tap":3}]}"#]]),
            (1.3, ["type": "response.done", "response": ["id": "prep-r1"]]),
            (1.5, ["type": "input_audio_buffer.speech_stopped", "item_id": "prep-u1"]),
            (1.55, ["type": "input_audio_buffer.committed", "item_id": "prep-u1"]),
            (1.6, ["type": "conversation.item.input_audio_transcription.completed", "item_id": "prep-u1", "source": "silent_test", "transcript": "给小王发消息说"]),
            (1.7, ["type": "response.created", "response": ["id": "prep-r2"]]),
            (1.8, ["type": "response.output_item.done", "response_id": "prep-r2",
                   "item": ["type": "function_call", "call_id": "prep-send-half", "name": "do", "arguments": #"{"actions":[{"tap":3}]}"#]]),
            (2.0, ["type": "response.done", "response": ["id": "prep-r2"]]),
            (2.2, ["type": "conversation.item.input_audio_transcription.completed", "item_id": "prep-u2", "source": "silent_test", "transcript": "我晚点到"]),
            (2.3, ["type": "response.created", "response": ["id": "prep-r3"]]),
            (2.4, ["type": "response.output_item.done", "response_id": "prep-r3",
                   "item": ["type": "function_call", "call_id": "prep-reopen", "name": "open_app", "arguments": #"{"app":"微信"}"#]]),
            (2.6, ["type": "response.output_item.done", "response_id": "prep-r3",
                   "item": ["type": "function_call", "call_id": "prep-type-full", "name": "do", "arguments": #"{"actions":[{"tap":2},{"type":"我晚点到"}]}"#]]),
            (3.0, ["type": "response.done", "response": ["id": "prep-r3"]]),
            (3.2, ["type": "response.created", "response": ["id": "prep-r4"]]),
            (3.3, ["type": "output_audio_buffer.started"]),
            (3.4, ["type": "response.output_audio_transcript.done", "transcript": "已打开微信并写好草稿，未发送。"]),
            (3.6, ["type": "response.done", "response": ["id": "prep-r4"]]),
            (3.7, ["type": "output_audio_buffer.stopped"]),
        ]
        let onEvent = self.onEvent
        script = Task { @MainActor in
            var clock = 0.0
            for (at, event) in turn {
                try? await Task.sleep(for: .seconds(at - clock))
                guard !Task.isCancelled else { return }
                clock = at
                onEvent(event)
            }
            let summary = Self.partialPrepState
            AppLog.shared.add("voice", "rehearsal-partial-prep final: opened=\(summary.opened) typed=\(summary.typed.count) sent=\(summary.sent)")
        }
    }

    private static func logOnMain(_ message: String) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { AppLog.shared.add("voice", message) }
        } else {
            Task { @MainActor in AppLog.shared.add("voice", message) }
        }
    }

    func send(_ event: [String: Any]) -> Bool {
        if Self.behaviors, let type = event["type"] as? String {
            Self.logOnMain("rehearsal sent: \(type)")
        }
        return true
    }

    func connectLive(microphone: Bool, direct: Bool, exchange: (String) async throws -> String) async throws {
        throw VoiceError.noBridge
    }

    func hasRemoteSpeech() async -> Bool { lock.withLock { speaking } }
    func remoteAudioLevel() async -> Double? { lock.withLock { speaking ? 0.65 : 0.0 } }

    func setRemoteVolume(_ value: Double) {
        if Self.behaviors {
            Self.logOnMain("rehearsal remoteVolume=\(value)")
        }
    }

    func setLocalAudioEnabled(_ enabled: Bool) {}

    @MainActor func diagnose(_ write: @escaping @MainActor (String) -> Void) {}
    func close() {
        lock.withLock { speaking = false }
        script?.cancel()
    }

    private static func behaviorTurn() -> [(Double, [String: Any], TalkState?)] {
        let step1: [String: Any] = ["type": "function_call", "call_id": "beh-step-1", "name": "do", "arguments": #"{"step":"open-settings"}"#]
        let step2: [String: Any] = ["type": "function_call", "call_id": "beh-step-2", "name": "do", "arguments": #"{"step":"scroll-while-quiet"}"#]
        let step3: [String: Any] = ["type": "function_call", "call_id": "beh-step-3", "name": "do", "arguments": #"{"step":"blocked-while-paused"}"#]
        let step4: [String: Any] = ["type": "function_call", "call_id": "beh-step-4", "name": "do", "arguments": #"{"step":"resumed-finish"}"#]
        return [
            (0.3, ["type": "session.created"], .listening),
            (1.2, ["type": "input_audio_buffer.speech_started"], .hearing),
            (2.2, ["type": "input_audio_buffer.speech_stopped"], .thinking),
            (2.4, ["type": "conversation.item.input_audio_transcription.completed", "transcript": "打开设置查电池健康"], nil),
            (2.8, ["type": "response.created", "response": ["id": "beh-r1"]], nil),
            (3.0, ["type": "output_audio_buffer.started"], .speaking),
            (3.1, ["type": "response.output_audio_transcript.done", "transcript": "好，我来打开设置帮你看电池健康。"], nil),
            (3.3, ["type": "response.output_item.done", "item": step1], .acting),
            (5.0, ["type": "output_audio_buffer.started"], .speaking),
            (5.5, ["type": "conversation.item.input_audio_transcription.completed", "transcript": "别说话"], nil),
            (6.0, ["type": "response.output_item.done", "item": step2], .acting),
            (8.2, ["type": "conversation.item.input_audio_transcription.completed", "transcript": "暂停操作"], nil),
            (8.6, ["type": "response.output_item.done", "item": step3], nil),
            (10.5, ["type": "conversation.item.input_audio_transcription.completed", "transcript": "继续"], nil),
            (11.0, ["type": "response.output_item.done", "item": step4], .acting),
            (12.8, ["type": "response.done", "response": ["id": "beh-r1"]], nil),
            (13.0, ["type": "output_audio_buffer.stopped"], nil),
        ]
    }
}

extension TalkState {
    /// A state by its name in `-pokiTalkHold`.
    static func named(_ name: String) -> TalkState? {
        switch name {
        case "connecting": .connecting
        case "listening": .listening
        case "hearing": .hearing
        case "thinking": .thinking
        case "acting": .acting
        case "speaking": .speaking
        case "interrupted": .interrupted
        case "failed": .failed(TalkState.connectionLost)
        default: nil
        }
    }
}
#endif
