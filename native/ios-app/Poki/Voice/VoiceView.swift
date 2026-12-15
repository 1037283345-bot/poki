import AVFoundation
import SwiftUI

/// Talk to Poki: say what to do, Poki does it on this iPhone and answers out loud.
struct VoiceView: View {
    @Environment(AppModel.self) private var app
    /// Set when Voice is a sheet over Home: the Done button closes it.
    var close: (() -> Void)?
    /// Pushed in the Poki tab: no navigation stack or Done of its own.
    var embedded = false
    @State private var micDenied = false
    @AppStorage(FieldDictation.buttonKey) private var dictationButton = FieldDictation.buttonShown

    private var voice: VoiceModel { app.voice }

    var body: some View {
        if embedded { form } else { NavigationStack { form.toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { if let close { close() } else { dismiss() } } } } } }
    }

    private var form: some View {
        @Bindable var voice = voice
        return Form {
                // Voice runs in the chat (the waveform button for a live conversation, the microphone
                // beside it for dictation). This page only says how it runs and keeps its options.
                Section {
                    LabeledContent {
                        if voice.usesChatGPTSubscription {
                            Text(CodexAccount.accessToken == nil ? AppLocalization.text("Sign In Again") : "ChatGPT")
                                .foregroundStyle(Color.secondary)
                        } else {
                            let label: String = if voice.canTalkLive {
                                switch VoiceDirect.account {
                                case .openai: AppLocalization.text(LocalizedStringResource("OpenAI key"))
                                case .gemini: AppLocalization.text(LocalizedStringResource("Gemini key"))
                                case .custom?: VoiceDirect.account?.name ?? AppLocalization.text(LocalizedStringResource("Voice bridge"))
                                case nil: AppLocalization.text(LocalizedStringResource("Voice bridge"))
                                }
                            } else {
                                AppLocalization.text(LocalizedStringResource("Not Available"))
                            }
                            Text(label)
                                .foregroundStyle(voice.canTalkLive ? Color.secondary : Color.orange)
                        }
                    } label: {
                        SettingsLabel("Live Voice", systemImage: "waveform")
                    }
                    // Dictation runs on this iPhone with every model; its microphone sits beside Send.
                    Toggle(isOn: $dictationButton) { SettingsLabel("Show Dictation Button in Message Field", systemImage: "mic") }
                        .accessibilityIdentifier("voice.dictationButton")
                    Toggle(isOn: $voice.muted) { SettingsLabel("Mute Poki’s Voice", systemImage: "speaker.slash") }
                } footer: {
                    Group {
                        if micDenied { Text("Poki can't use the microphone. Allow it in Settings, Privacy, Microphone.").foregroundStyle(.orange) }
                        else if voice.canTalkLive {
                            Text("In the chat, the waveform button starts a live conversation: Poki listens, acts and answers out loud, also while you are in another app. It ends by itself 8 seconds after an answer if nobody speaks. Tap End to stop sooner. The microphone in the message field only dictates.")
                        } else {
                            Text("A live conversation uses ChatGPT, OpenAI, or Gemini Live in Settings › Models. Dictation in the message field works with every model.")
                        }
                    }
                    .settingsFooter()
                }
                #if canImport(ScreenCaptureKit)
                if #available(iOS 27, *) {
                    AppAudioSettings(talkIsOn: voice.isOn)
                }
                #endif
                ActionButtonSection()
            }
            .navigationTitle(AppLocalization.text("Dictation & Mute"))
            .navigationBarTitleDisplayMode(.inline)
    }

    @Environment(\.dismiss) private var dismiss
}

#if canImport(ScreenCaptureKit)
@available(iOS 27, *)
private struct AppAudioSettings: View {
    private let capture = AppAudioCapture.shared
    let talkIsOn: Bool

    var body: some View {
        Section {
            if capture.buffer != nil {
                Button(role: .destructive) { capture.stop() } label: {
                    SettingsLabel("Stop Listening to App Audio", systemImage: "stop.circle")
                }
                .accessibilityIdentifier("voice.stopAppAudio")
            } else {
                Button { capture.choose() } label: {
                    SettingsLabel("Listen to App Audio", systemImage: "waveform")
                }
                .disabled(capture.isTransitioning || talkIsOn)
                .accessibilityIdentifier("voice.startAppAudio")
            }
        } footer: {
            if capture.didFail {
                Text("App audio capture is unavailable.")
                    .foregroundStyle(.orange)
                    .settingsFooter()
            } else {
                Text("Share your screen to let Poki hear app audio during your next voice conversation. Poki keeps the last minute on this iPhone and sends only the transcript to answer your question. Phone actions are off during that conversation.")
                    .settingsFooter()
            }
        }
    }
}
#endif

/// Voice's rows on Settings › Advanced: how long the last answer took, and the voice bridge on a Mac
/// (live voice without an OpenAI key on this iPhone). They were Voice's own Advanced.
struct VoiceAdvancedRows: View {
    @Environment(AppModel.self) private var app
    @State private var bridgeText = ""
    @State private var editingBridge = false
    @State private var bridgeRejected = false
    @State private var removingBridge = false

    private var voice: VoiceModel { app.voice }

    var body: some View {
        if let ms = voice.lastTurnMS {
            LabeledContent { Text(verbatim: "\(ms) ms") } label: { SettingsLabel("Last Answer", systemImage: "timer") }
        }
        if let bridge = voice.bridge, !editingBridge {
            LabeledContent { Text(bridge.display).font(.footnote.monospaced()) } label: { SettingsLabel("Mac Voice Bridge", systemImage: "macbook") }
            Button { bridgeText = bridge.base.absoluteString; bridgeRejected = false; editingBridge = true } label: {
                SettingsRow(title: "Change Address", symbol: "pencil")
            }
            // The address carries the bridge's secret and is kept through a reinstall (SettingsVault):
            // removing it here is the only way to take it off the iPhone.
            Button(role: .destructive) { removingBridge = true } label: {
                SettingsRow(title: "Remove Address", symbol: "trash")
            }
            .accessibilityIdentifier("voice.bridge.remove")
            .confirmationDialog("Remove the Mac voice bridge address?", isPresented: $removingBridge, titleVisibility: .visible) {
                Button("Remove Address", role: .destructive) {
                    voice.removeBridge()
                    bridgeText = ""
                    // Now, not a second later: Poki closed in between would get the address back at its next launch.
                    SettingsVault.save()
                }
            } message: {
                Text("Talk with Poki then needs an OpenAI API key, or the address entered again.")
            }
        } else {
            TextField("Mac voice bridge address", text: $bridgeText)
                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                .font(.body.monospaced())
                .onSubmit(saveBridge)
            Button(action: saveBridge) { SettingsRow(title: "Save Address", symbol: "checkmark") }
                .disabled(bridgeText.trimmingCharacters(in: .whitespaces).isEmpty)
            Text(bridgeRejected ? "That is not a voice bridge address. It looks like http://192.168.1.10:47830/voice/ followed by a long code." : "Optional, for live voice without an OpenAI key on this iPhone. Run bin/voice-bridge.mjs on your Mac and enter the address it gives.")
                .font(.allo(.footnote)).foregroundStyle(bridgeRejected ? Color.orange : Color.secondary)
        }
    }

    private func saveBridge() {
        bridgeRejected = !voice.setBridge(bridgeText)
        if !bridgeRejected { editingBridge = false }
    }
}
