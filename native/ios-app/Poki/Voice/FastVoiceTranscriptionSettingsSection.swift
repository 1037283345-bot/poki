import SwiftUI

struct FastVoiceTranscriptionSettingsSection: View {
    var storage: PokiStorage = .live
    var checker: SystemOnDeviceSpeechChecker = .live

    @Environment(\.scenePhase) private var scenePhase
    @State private var provider: FastVoiceTranscriptionProviderID = .system
    @State private var choosingProvider = false
    @State private var hasKey = false
    @State private var region: BailianASRRegion = .beijing
    @State private var workspaceID = ""
    @State private var onDeviceStatus: SystemOnDeviceSpeechAvailability = .available

    var body: some View {
        VStack(spacing: 0) {
            Button { choosingProvider = true } label: {
                let missing = provider != .system && !hasKey
                VoiceSettingsRow(title: Text("Transcription"), symbol: "waveform.and.mic", warns: missing) {
                    HStack(spacing: 7) {
                        if missing { VoiceWarning(title: "Missing Key") }
                        providerName(provider)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 12, weight: .semibold)).accessibilityHidden(true)
                    }
                }
            }
            .buttonStyle(PressedDimStyle())
            .accessibilityIdentifier("voice.fast.transcriptionProvider")
            if provider == .system {
                if !onDeviceStatus.isReadyWithoutPrompt {
                    Text(verbatim: onDeviceStatusLabel)
                        .font(.allo(.footnote)).foregroundStyle(Tint.amberInk)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, 56).padding(.trailing, 16).padding(.bottom, 10)
                        .accessibilityIdentifier("voice.fast.onDeviceStatus")
                }
            } else {
                if provider == .bailian { bailianRows }
                VoiceRowDivider()
                // A draft belongs only to the provider for which the user typed it.
                TranscriptionKeyRow(provider: provider, storage: storage, hasKey: hasKey, keyChanged: refresh)
                    .id(provider)
            }
        }
        .sheet(isPresented: $choosingProvider) { providerChoices }
        .onAppear(perform: refresh)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { onDeviceStatus = checker.checkAvailability() }
        }
    }

    private func providerName(_ choice: FastVoiceTranscriptionProviderID) -> Text {
        switch choice {
        case .soniox: Text(verbatim: choice.displayName)
        case .bailian: Text("Bailian")
        case .system: Text("System Dictation")
        }
    }

    private var providerChoices: some View {
        NavigationStack {
            List(FastVoiceTranscriptionProviderID.allCases) { choice in
                Button {
                    if choice != provider {
                        FastVoiceTranscriptionStore.setSelectedProvider(choice, in: storage)
                        refresh()
                    }
                    choosingProvider = false
                } label: {
                    HStack {
                        providerName(choice).foregroundStyle(Color(.label))
                        Spacer()
                        if choice == .system {
                            Text("No Key Needed").foregroundStyle(.secondary)
                        } else if FastVoiceTranscriptionStore.hasAPIKey(for: choice, storage: storage) {
                            Text("Saved").foregroundStyle(Tint.greenInk)
                        } else {
                            VoiceWarning(title: "Missing Key")
                        }
                        if provider == choice { Image(systemName: "checkmark") }
                    }
                }
                .accessibilityAddTraits(provider == choice ? .isSelected : [])
                .accessibilityIdentifier("voice.fast.provider.\(choice.rawValue)")
            }
            .settingsPage()
            .navigationTitle(AppLocalization.text("Transcription"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { choosingProvider = false } } }
        }
        .presentationDetents([.medium, .large])
    }

    @ViewBuilder
    private var bailianRows: some View {
        VoiceRowDivider()
        VoiceSettingsRow(title: Text("Region"), symbol: "globe") {
            Picker("Region", selection: Binding(get: { region }, set: { newRegion in
                region = newRegion
                FastVoiceTranscriptionStore.setBailianRegion(newRegion, in: storage)
            })) {
                Text("Beijing").tag(BailianASRRegion.beijing)
                Text("Singapore").tag(BailianASRRegion.singapore)
            }
            .pickerStyle(.segmented).labelsHidden().frame(width: 176)
            .accessibilityIdentifier("voice.fast.bailian.region")
        }
        VoiceRowDivider()
        VoiceSettingsRow(title: Text("Workspace ID"), symbol: "globe", neutral: true) {
            TextField("Required", text: Binding(get: { workspaceID }, set: { value in
                workspaceID = value
                FastVoiceTranscriptionStore.setBailianWorkspaceID(value, in: storage)
            }))
            .textInputAutocapitalization(.never).autocorrectionDisabled().submitLabel(.done)
            .font(.allo(.footnote)).foregroundStyle(Color(.label))
            .padding(.horizontal, 12).frame(width: 150).frame(minHeight: 32)
            .background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 10))
            .accessibilityLabel(Text("Workspace ID"))
            .accessibilityIdentifier("voice.fast.bailian.workspaceField")
        }
        if (hasKey || !workspaceID.isEmpty), BailianASREndpoint.normalizedWorkspaceID(workspaceID) == nil {
            Text(verbatim: BailianASRError.invalidWorkspaceID.errorDescription ?? "")
                .font(.allo(.footnote)).foregroundStyle(Tint.amberInk)
                .padding(.leading, 56).padding(.trailing, 16).padding(.bottom, 10)
        }
    }

    private func refresh() {
        provider = FastVoiceTranscriptionStore.selectedProvider(in: storage)
        hasKey = FastVoiceTranscriptionStore.hasAPIKey(for: provider, storage: storage)
        region = FastVoiceTranscriptionStore.bailianRegion(in: storage)
        workspaceID = FastVoiceTranscriptionStore.bailianWorkspaceID(in: storage)
        onDeviceStatus = checker.checkAvailability()
    }

    private var onDeviceStatusLabel: String {
        switch onDeviceStatus {
        case .available:
            AppLocalization.text(LocalizedStringResource("Ready"))
        case .microphonePermissionNotDetermined, .microphonePermissionDenied:
            AppLocalization.text(LocalizedStringResource("Microphone Permission Required"))
        case .speechPermissionNotDetermined, .speechPermissionDenied, .speechPermissionRestricted:
            AppLocalization.text(LocalizedStringResource("Speech Permission Required"))
        case .recognizerUnavailable, .onDeviceRecognitionUnsupported:
            AppLocalization.text(LocalizedStringResource("On-Device Model Unavailable"))
        }
    }
}

private struct TranscriptionKeyRow: View {
    let provider: FastVoiceTranscriptionProviderID
    let storage: PokiStorage
    let hasKey: Bool
    let keyChanged: () -> Void
    @State private var draft = ""
    @State private var editing = false
    @State private var saveFailed = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private var soniox: Bool { provider == .soniox }
    private var empty: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        if hasKey && !editing {
            VoiceSettingsRow(title: soniox ? Text("Soniox Key") : Text("Bailian Key"), symbol: "key") {
                HStack(spacing: 10) {
                    HStack(spacing: 5) {
                        Circle().fill(Tint.green).frame(width: 7, height: 7)
                        Text("Saved").font(.allo(.footnote, .semibold))
                    }
                    Button("Change") { editing = true }
                        .foregroundStyle(Tint.blueText)
                        .accessibilityIdentifier(soniox ? "voice.sonioxKey.edit" : "voice.fast.bailian.editKey")
                    Button("Delete", role: .destructive) {
                        FastVoiceTranscriptionStore.removeAPIKey(for: provider, storage: storage)
                        keyChanged()
                    }
                    .foregroundStyle(Tint.red)
                    .accessibilityIdentifier(soniox ? "voice.sonioxKey.remove" : "voice.fast.bailian.removeKey")
                }
                .font(.allo(.subheadline))
                .buttonStyle(.borderless)
            }
        } else {
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
            layout {
                SecureField(soniox ? AppLocalization.text("Enter Soniox Key") : AppLocalization.text("Enter Bailian Key"),
                            text: $draft)
                    .privacySensitive()
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .font(.allo(.subheadline))
                    .padding(.horizontal, 12).frame(minHeight: 36)
                    .background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 10))
                    .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Color(.separator).opacity(0.45)) }
                    .submitLabel(.done).onSubmit(save)
                    .accessibilityIdentifier(soniox ? "voice.sonioxKey.field" : "voice.fast.bailian.keyField")
                HStack(spacing: 8) {
                    Button("Save", action: save)
                        .buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
                        .disabled(empty)
                        .accessibilityIdentifier(soniox ? "voice.sonioxKey.save" : "voice.fast.bailian.saveKey")
                    if editing {
                        Button("Cancel", role: .cancel, action: clear)
                    }
                }
                .font(.allo(.footnote, .semibold))
            }
            .padding(.leading, 56).padding(.trailing, 16)
            .padding(.top, 10).padding(.bottom, 12)
            .background(Tint.blue.opacity(0.025))
            if saveFailed {
                Text("Could not save the API key to the Keychain.")
                    .font(.allo(.footnote)).foregroundStyle(Tint.amberInk)
                    .padding(.leading, 56).padding(.trailing, 16).padding(.bottom, 10)
            }
        }
    }

    private func save() {
        // The store treats an empty key as removal. Return must never delete a saved key.
        guard !empty else { return }
        do {
            try FastVoiceTranscriptionStore.saveAPIKey(draft, for: provider, storage: storage)
            clear()
            keyChanged()
        } catch {
            saveFailed = true
        }
    }

    private func clear() {
        draft = ""
        editing = false
        saveFailed = false
    }
}
