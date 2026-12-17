import SwiftUI
import UniformTypeIdentifiers

enum SetupView {
    /// The first step not done, where setup opens.
    @MainActor static func firstOpen(_ model: AppModel) -> Int {
        model.setupSteps.firstIndex { !model.isDone($0) } ?? 0
    }
}

extension SetupStep {
    /// The page's title (board 03: title case).
    var pageTitle: String {
        switch self {
        case .runner: AppLocalization.text("Install Poki Runner")
        case .developerMode: AppLocalization.text("Turn On Developer Mode")
        case .loopback: AppLocalization.text("Turn On Local Connection")
        case .pairing: AppLocalization.text("Pair This iPhone")
        case .automation: AppLocalization.text("Allow UI Automation")
        case .background: AppLocalization.text("Keep Poki Running")
        }
    }

    var pageSummary: LocalizedStringKey {
        switch self {
        case .runner: "The helper app that taps and types for your agent. Poki starts it; you never open it."
        case .developerMode: SetupStep.inProcess ? "Allows Poki to use this iPhone’s developer services." : "Allows this iPhone to run Poki Runner."
        case .loopback: "Poki needs one helper app to reach this iPhone. Pick one, do its steps, and watch it turn green."
        case .pairing: "Gives Poki its own key to this iPhone. The key stays on this device."
        case .automation: SetupStep.inProcess ? "Allows Poki to control other apps." : "Allows Poki Runner to control other apps."
        case .background: "Keeps Poki running in the background."
        }
    }
}

/// Opens Settings with the step in the Live Activity.
@MainActor func openSettings(_ model: AppModel, for step: SetupStep?) {
    if let step, step != .pairing { model.guide(step) }
    if let url = settingsURL(for: step) { UIApplication.shared.open(url) }
}

/// Reconnects Poki's built-in tunnel when opening the loopback setup step, unless an external
/// loopback is already working or the tunnel is already up, busy, or locked by a session.
@MainActor private func reconnectBuiltInIfNeeded(_ model: AppModel, for step: SetupStep) {
    guard step == .loopback, model.setup.loopback == .builtIn, model.tunnel.available,
          !model.loopback.isWorking, !model.tunnel.connected, !model.tunnel.busy, !model.connectionInUse else { return }
    Task { try? await model.tunnel.connect(); model.loopback.check() }
}

func settingsURL(for step: SetupStep?) -> URL? {
    // 系统配置步骤打开设置首页；后台权限等步骤仍打开 Poki 的 App 权限页。
    switch step {
    case .runner?, .developerMode?, .pairing?, .automation?:
        return URL(string: "App-prefs:")
    default:
        return URL(string: UIApplication.openSettingsURLString)
    }
}

// MARK: 3, loopback

/// The loopback in three parts a child can follow (the owner, Nov 21 2026: "pick just ONE proxy app and
/// follow its guidance"): pick one app, do what it says, see it turn green. Installed apps come first;
/// LocalDevVPN is the free one for people with none. The chosen app's steps and its button sit right
/// under the list, so nobody opens two apps' pages and mixes them up. Sections of the step's Form.
private struct LoopbackPage: View {
    @Environment(AppModel.self) private var model
    /// In the start flow the Poki Loopback Shortcut has a page of its own after this one.
    var hero = false
    @State private var showsAll = false
    @State private var copied = false

    var body: some View {
        let monitor = model.loopback
        let localTrouble = monitor.isWorking ? nil : model.localSessionTrouble
        let localReady = !monitor.isWorking && localTrouble == nil
            && (model.hasOpenInProcessSession || model.runner.code == "local_ddi" || model.mountedImageStandsIn)
        let chosen = LoopbackChoice.chosen(model.setup.proxyApp)

        Section {
            ForEach(listed(chosen: chosen)) { choice in
                Button { pick(choice) } label: { choiceRow(choice, chosen: chosen?.id == choice.id) }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("loopback.pick.\(choice.id)")
            }
            if !showsAll && LoopbackChoice.all.count > listed(chosen: chosen).count {
                Button("Show All Apps") { withAnimation { showsAll = true } }
                    .accessibilityIdentifier("loopback.showAll")
            }
        } header: {
            Group {
                Text("1. Pick One App")
            }
            .settingsHeader()
        } footer: {
            Group {
                Text("Just one. If you already use one of these apps, pick it. No app yet? Pick LocalDevVPN, it is free.")
            }
            .settingsFooter()
        }
        .disabled(externalLocked)

        if let chosen {
            Section {
                ForEach(Array(chosen.steps.enumerated()), id: \.offset) { i, line in
                    Label { Text(LocalizedStringKey(line)) } icon: { Image(systemName: "\(i + 1).circle") }
                        .font(.allo(.subheadline))
                }
                actions(chosen)
            } header: {
                Group {
                    Text("2. Do What It Says")
                }
                .settingsHeader()
            } footer: {
                Group {
                    if !chosen.documented {
                        Text("Other people say this works in \(chosen.name). Step 3 tells you if it works for you.")
                    } else if !chosen.minimumVersion.isEmpty {
                        Text("\(chosen.name) \(chosen.minimumVersion) or later.")
                    }
                }
                .settingsFooter()
            }
            .disabled(externalLocked)
        }

        Section {
            LabeledContent {
                if monitor.state == .checking && !localReady { ProgressView() }
            } label: {
                Label {
                    Text(localReady ? "Local automation ready" : headline(monitor))
                } icon: {
                    if localReady {
                        Image(systemName: "iphone").foregroundStyle(.secondary)
                    } else {
                        Image(systemName: monitor.isWorking ? "checkmark.circle.fill" : monitor.state == .noAnswer ? "exclamationmark.triangle.fill" : "circle.dashed")
                            .foregroundStyle(monitor.isWorking ? Color.green : monitor.state == .noAnswer ? Color.orange : Color.secondary)
                    }
                }
            }
            .accessibilityIdentifier("loopback.check")
        } header: {
            Group {
                Text(chosen == nil ? LocalizedStringKey("Check") : LocalizedStringKey("3. Check"))
            }
            .settingsHeader()
        } footer: {
            Group {
                if model.servicesSilent, monitor.isWorking {
                    Text("The loopback is on, but this iPhone does not answer through it yet. Turn \(chosen?.name ?? "your app") off and on again, then pair again.")
                } else if monitor.isWorking {
                    Text("It works. You are done with this step.")
                } else if let localTrouble {
                    Text(verbatim: localTrouble.text)
                } else if localReady {
                    Text("The network loopback is unavailable.")
                } else if monitor.proxyAnswers {
                    // A proxy took 10.7.0.1 for itself: its setting is the fix, whichever app was picked.
                    Text(LoopbackMonitor.proxyHint)
                } else if let chosen {
                    Text("Not yet. Finish step 2 in \(chosen.name), then come back. This turns green by itself.")
                } else {
                    Text("Pick an app first.")
                }
            }
            .settingsFooter()
        }

        // Settings keeps the shortcut on the same page (the owner's rule, Nov 19 2026); the start flow
        // walks through it on the next page.
        if !hero { CellularShortcutSection() }

        // Poki's own connection is no longer offered (the owner, Nov 19 2026). Only an iPhone that
        // still uses it from before sees its state, and the way to the proxy app.
        if model.tunnel.available {
            Section {
                switch model.tunnel.state {
                case .connecting:
                    LabeledContent("Built-in Connection") { ProgressView() }
                    Button("Cancel Connection", role: .destructive) { model.tunnel.disconnect() }.disabled(connectionLocked)
                case .connected:
                    LabeledContent("Built-in Connection", value: AppLocalization.text(LocalizedStringResource("Connected")))
                    Button("Disconnect Local Connection") { model.tunnel.disconnect() }.disabled(connectionLocked)
                case .disconnecting:
                    LabeledContent("Built-in Connection") { ProgressView() }
                case .failed(let message) where model.setup.loopback == .builtIn && !monitor.isWorking && !localReady:
                    Label(Issue.localizedProblem(message), systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                case .failed, .off, .unavailable:
                    Button("Enable Local Connection") {
                        model.chooseConnection(.builtIn)
                        Task { try? await model.tunnel.connect(); model.loopback.check() }
                    }
                    .disabled(connectionLocked)
                }
                Button("Use the Current VPN") { model.chooseConnection(.proxy) }.disabled(connectionLocked)
            } header: {
                Group {
                    Text("Other Ways")
                }
                .settingsHeader()
            } footer: {
                Group {
                    if model.connectionInUse { Text("Stop Poki and finish pairing before changing the local connection.") }
                }
                .settingsFooter()
            }
        }
    }

    /// The apps on this iPhone, then LocalDevVPN, and the chosen one whatever it is. The rest come with
    /// Show All Apps, so a new person sees two or three rows, not ten.
    private func listed(chosen: LoopbackChoice?) -> [LoopbackChoice] {
        let all = LoopbackChoice.all
        let installed = all.filter(\.isInstalled)
        let rest = all.filter { !$0.isInstalled && $0.id != LoopbackChoice.free.id }
        if showsAll { return installed + [LoopbackChoice.free] + rest }
        var out = installed + [LoopbackChoice.free]
        if let chosen, !out.contains(where: { $0.id == chosen.id }) { out.append(chosen) }
        return out
    }

    private func choiceRow(_ choice: LoopbackChoice, chosen: Bool) -> some View {
        HStack(spacing: 12) {
            // The app's own icon, the size and corners of Settings' app rows.
            Group {
                if choice.id == "clash-ios" {
                    Image(systemName: "network")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color(.tertiarySystemFill))
                } else {
                    Image("Proxy-\(choice.id)").resizable()
                }
            }
                .frame(width: 29, height: 29)
                .clipShape(.rect(cornerRadius: 6.5, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6.5, style: .continuous).strokeBorder(Color(.separator), lineWidth: 0.5))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: choice.name).foregroundStyle(Color(.label))
                if choice.isInstalled {
                    Text("On This iPhone").font(.allo(.footnote)).foregroundStyle(Color(.secondaryLabel))
                } else if choice.id == LoopbackChoice.free.id {
                    Text("Free on the App Store").font(.allo(.footnote)).foregroundStyle(Color(.secondaryLabel))
                }
            }
            Spacer()
            if chosen { Image(systemName: "checkmark").font(.allo(.body, .semibold)).foregroundStyle(.tint) }
        }
        .contentShape(.rect)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    @ViewBuilder private func actions(_ choice: LoopbackChoice) -> some View {
        switch choice.install {
        case .url(let url):
            Button(choice.id == "surge" ? LocalizedStringKey("Install Module") : LocalizedStringKey("Install Plugin")) { start(); UIApplication.shared.open(url) }
        case .appStore(let url):
            Button("Get LocalDevVPN") { start(); UIApplication.shared.open(url) }
        case .toggle:
            Button("Open \(choice.name)") { start(); open(choice) }
        case .snippet(let line):
            Text(verbatim: line).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
            Button(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
                start(); UIPasteboard.general.string = line; copied = true
            }
            .accessibilityIdentifier("loopback.copySnippet")
            if !choice.scheme.isEmpty {
                Button("Open \(choice.name)") { open(choice) }
            }
        }
    }

    private func pick(_ choice: LoopbackChoice) {
        copied = false
        // The full list folds back once one is picked, so its steps come up right under it.
        withAnimation { showsAll = false }
        if model.setup.loopback != .proxy { model.chooseConnection(.proxy) }
        guard model.setup.loopback == .proxy else { return }
        model.setup.proxyApp = choice.id
    }

    /// The owner goes to the app: the Live Activity keeps the step while they are away.
    private func start() { model.guide(.loopback) }

    private func open(_ choice: LoopbackChoice) {
        if let url = URL(string: "\(choice.scheme)://") { UIApplication.shared.open(url) }
    }

    private var connectionLocked: Bool { model.connectionInUse || model.tunnel.busy }
    private var externalLocked: Bool { model.setup.loopback != .proxy && connectionLocked }

    private func headline(_ monitor: LoopbackMonitor) -> LocalizedStringKey {
        switch monitor.state {
        case .working: "Loopback Is On"
        case .noAnswer: "Tunnel On, No Answer"
        case .checking: "Checking…"
        case .off: "Off"
        }
    }
}

// MARK: 4, pairing

private struct PairingPage: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @State private var importing = false
    @State private var importError: String?
    @State private var scanning = false

    struct MainAction {
        var title: LocalizedStringKey
        var run: @MainActor (AppModel) -> Void
    }

    /// The pairing page's own main button.
    @MainActor static func mainAction(_ model: AppModel) -> MainAction? {
        switch model.pairing {
        case .pin?: return MainAction(title: "Open Settings") { openSettings($0, for: .pairing) }
        case .advertising?: return nil
        case .failed?: return MainAction(title: "Try Again") { pair($0) }
        default:
            guard SetupStep.onDevicePairing else { return nil }
            if model.pairingTrouble != nil { return MainAction(title: "Pair Again") { pair($0) } }
            if model.pairingPath == nil { return MainAction(title: "Start Pairing") { pair($0) } }
            return nil
        }
    }

    @MainActor static func pair(_ model: AppModel) {
        Task { if await model.startPairing() { openSettings(model, for: .pairing) } }
    }

    var body: some View {
        switch model.pairing {
        case .pin(let pin)?:
            Section {
                Text(verbatim: pin.count == 6 ? "\(pin.prefix(3)) \(pin.suffix(3))" : pin)
                    .font(.alloRounded(.largeTitle, .bold)).monospacedDigit()
                    .frame(maxWidth: .infinity).padding(.vertical, 8)
                    .accessibilityLabel(Text(verbatim: pin.map(String.init).joined(separator: " ")))
            } header: {
                Group {
                    Text("Pairing Code")
                }
                .settingsHeader()
            } footer: {
                Group {
                    Text("Enter this code in Settings.")
                }
                .settingsFooter()
            }
            Section { Button("Cancel Pairing", role: .destructive) { model.cancelPairing() } }
        case .advertising?:
            Section {
                Label("Waiting for Settings. Tap Pair with Poki there.", systemImage: "dot.radiowaves.left.and.right")
                    .symbolEffect(.pulse, options: .repeating)
                Label("Open **Settings › Privacy & Security › Developer Mode**.", systemImage: "1.circle").font(.allo(.subheadline))
                Label("Tap **Pair with Poki** and enter the code from Poki.", systemImage: "2.circle").font(.allo(.subheadline))
            }
            Section {
                Button("Open Settings", systemImage: "gear") { openSettings(model, for: .pairing) }
                Button("Cancel Pairing", role: .destructive) { model.cancelPairing() }
            }
        case .failed(let why)?:
            Section { Label(why, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
        default:
            if let trouble = model.pairingTrouble {
                Section {
                    Label(AppLocalization.text(LocalizedStringResource("The phone no longer accepts this pairing: \(trouble)")), systemImage: "exclamationmark.triangle")
                } footer: {
                    Group {
                        Text(SetupStep.onDevicePairing ? "This happens after a restore, a reset of Location & Privacy, or when the phone forgot Poki. Pair again; the old key is replaced." : "This happens after a restore, a reset of Location & Privacy, or when the phone forgot Poki. Pair again from Poki Setup on your computer and send the new file here; the old key is replaced.")
                    }
                    .settingsFooter()
                }
            } else if model.pairingPath != nil {
                Section {
                    Label("Pairing File Saved", systemImage: "link")
                    if let verifiedAt = model.pairingVerifiedAt {
                        Label(AppLocalization.text(LocalizedStringResource("Paired. The phone accepted it at \(verifiedAt.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(AppLocalization.locale))).")), systemImage: "checkmark.seal.fill")
                    } else {
                        Label("Not Verified Yet", systemImage: "clock").foregroundStyle(.secondary)
                    }
                }
            } else if SetupStep.onDevicePairing {
                Section {
                    Label("Connect to Wi‑Fi and tap **Start Pairing**. Allow local network access when prompted.", systemImage: "1.circle").font(.allo(.subheadline))
                    Label("Poki opens the main Settings page. Go to **Privacy & Security › Developer Mode** and tap **Pair with Poki**.", systemImage: "2.circle").font(.allo(.subheadline))
                    Label("Enter the code from Poki. If you don’t see it in Settings, return here to read it.", systemImage: "3.circle").font(.allo(.subheadline))
                } header: {
                    Group {
     Text("How To") 
                    }
                    .settingsHeader()
                }
            } else {
                Section {
                    Label("Pairing on the phone itself needs iOS 27; this iPhone runs iOS \(UIDevice.current.systemVersion). Pair it from a computer instead.", systemImage: "1.circle").font(.allo(.subheadline))
                    Label("Open **Poki Setup** on your Mac or PC, connect this iPhone by cable, and tap **Pair**. Tap **Trust** on the iPhone when asked.", systemImage: "2.circle")
                    Label("Send the pairing file here: tap **Scan Pairing Code** below (or scan Poki Setup's code with the Camera), AirDrop the file to this iPhone and open it with Poki, or tap **Import Pairing File** below.", systemImage: "3.circle")
                } header: {
                    Group {
                        Text("How To")
                    }
                    .settingsHeader()
                } footer: {
                    Group {
                        Text("No Poki Setup yet? Any lockdown pairing file works: pymobiledevice3, jitterbugpair or StikPair make one.")
                    }
                    .settingsFooter()
                }
            }
        }
        if let action = Self.mainAction(model) {
            Section { Button(action.title) { action.run(model) }.bold() }
        }
        if let note = model.pairingNote {
            Section { Text(note).font(.allo(.footnote)) }
        }
        Section {
            if PairingScanner.available {
                Button("Scan Pairing Code", systemImage: "qrcode.viewfinder") { scanning = true }
            }
            Button("Import Pairing File", systemImage: "doc.badge.plus") { importing = true }
            if SetupStep.onDevicePairing && model.pairing == nil && model.pairingTrouble == nil && model.pairingPath != nil {
                Button("Pair Again", systemImage: "arrow.triangle.2.circlepath") { Self.pair(model) }
            }
        } header: {
            Group {
                Text("Other Ways")
            }
            .settingsHeader()
        } footer: {
            Group {
                if let importError { Text(importError).foregroundStyle(.red) }
            }
            .settingsFooter()
        }
        .sheet(isPresented: $scanning) { PairingScannerSheet().outsideStartFlow() }
        // Poki Setup on a computer may be writing the file into Poki right now.
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            while !Task.isCancelled { model.lookForHandedPairing(); try? await Task.sleep(for: .seconds(3)) }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.propertyList, .xml, .data]) { result in
            do { try model.importPairingFile(from: result.get()); importError = nil }
            catch { importError = AppLocalization.text(LocalizedStringResource("Invalid Pairing File: \(error.localizedDescription)")) }
        }
        Section {
            diskImage
        } header: {
            Group {
                Text("Developer Disk Image")
            }
            .settingsHeader()
        }
    }

    @ViewBuilder private var diskImage: some View {
        switch model.diskImage.state {
        case .ready:
            LabeledContent("Status", value: AppLocalization.text(LocalizedStringResource("Ready")))
        case .downloaded:
            LabeledContent("Status", value: AppLocalization.text(LocalizedStringResource("Downloaded")))
        case .downloading(let step):
            LabeledContent("Downloading") { HStack { Text(verbatim: "\(step)"); ProgressView() } }
        case .missing:
            if model.diskImage.isChecking {
                LabeledContent("Status") { HStack { Text("Checking…").foregroundStyle(.secondary); ProgressView() } }
            } else {
                Button("Download Developer Disk Image") { Task { await model.diskImage.download() } }
            }
        case .failed(let why):
            Label(why, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            Button("Download Again") { Task { await model.diskImage.download() } }
        }
    }
}

// MARK: 6, background

/// Stay On in Background, one section: location set to Always, and Live Activities.
struct BackgroundPage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let background = model.background
        Section {
            Button(action: location) {
                SettingsRow(title: "Location", symbol: "location", value: locationValue,
                            warns: background.allowed && !background.always || background.denied,
                            valueIsAction: background.authorization == .notDetermined,
                            accessory: background.always ? .done : nil)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("background.location")
            Button { if !model.activitiesEnabled { openSettings(model, for: .background) } } label: {
                SettingsRow(title: "Live Activities", symbol: "platter.filled.bottom.iphone",
                            value: model.activitiesEnabled ? nil : AppLocalization.text(LocalizedStringResource("Off")),
                            warns: !model.activitiesEnabled, accessory: model.activitiesEnabled ? .done : nil)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("background.activities")
        } footer: {
            Group {
                if background.authorization != .notDetermined, !background.always {
                    Text("Set Location to Always in Settings to finish this step. Poki never records your location.")
                } else {
                    Text("Poki never records your location.")
                }
            }
            .settingsFooter()
        }
    }

    private var locationValue: String? {
        let background = model.background
        if background.always { return nil }
        if background.authorization == .notDetermined { return AppLocalization.text(LocalizedStringResource("Allow")) }
        if background.denied { return AppLocalization.text(LocalizedStringResource("Off")) }
        return AppLocalization.text(LocalizedStringResource("While Using"))
    }

    private func location() {
        let background = model.background
        if background.always { return }
        if background.authorization == .notDetermined { background.requestPermission() } else { openSettings(model, for: .background) }
    }
}

// MARK: Checklist

/// Setup as one checklist: everything Poki needs to run on this iPhone, each with a tick or what is
/// wrong, and a tap opens its fix. It is on the Chats page (the steps still open) and in the Poki tab.
struct SetupChecklist: View {
    @Environment(AppModel.self) private var model
    @Environment(\.pokiDetailsOpen) private var detailsOpen

    var body: some View {
        List {
            if model.computerPrepared {
                ComputerPreparationSection()
            } else {
                legacyChecklist
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(AppLocalization.text("Setup"))
    }

    @ViewBuilder private var legacyChecklist: some View {
        Group {
            Section {
                ForEach(model.setupSteps) { step in
                    NavigationLink(value: step) { SetupStepRow(step: step) }
                }
            } footer: {
                Group {
                    Text(model.setupReadyForUse ? "Everything Poki needs is in place." : "Poki needs every item ticked before an agent or the chat can use this iPhone. Items tick themselves when the phone can check them.")
                }
                .settingsFooter()
            }
            SigningSection()
            Section {
                SetupGuideMe()
            } footer: {
                Group {
                    Text("Walks through every item in order. You can close it at any time and pick up from this list.")
                }
                .settingsFooter()
            }
        }
        .onAppear { model.loopback.resume() }
        .background(EmptyView().sheet(isPresented: Binding(get: { model.signer.needsCodeSheet && !detailsOpen }, set: { model.signer.needsCodeSheet = $0 })) { VerificationCodeSheet() })
    }
}

/// One item: its symbol, its name, and Done or what is wrong.
struct SetupStepRow: View {
    @Environment(AppModel.self) private var model
    var step: SetupStep

    var body: some View {
        let done = model.stepReadyForUse(step)
        LabeledContent {
            if step == .loopback && !model.loopback.isWorking && (model.hasOpenInProcessSession || model.canStartTasks || model.mountedImageStandsIn) {
                Text("Local automation ready").foregroundStyle(.secondary)
            } else if step == .loopback && model.loopback.state == .checking && model.setup.loopback != .none {
                Text("Checking…").foregroundStyle(.secondary)
            } else if done {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel(Text("Done"))
            } else {
                Text(problem).foregroundStyle(.orange)
            }
        } label: {
            Label(step.pageTitle, systemImage: step.symbol)
        }
    }

    private var problem: String {
        switch step {
        case .loopback:
            if model.loopback.state == .noAnswer { return AppLocalization.text(LocalizedStringResource("No Answer")) }
            return model.setup.loopback == .none ? AppLocalization.text(LocalizedStringResource("Needed")) : AppLocalization.text(LocalizedStringResource("Off"))
        case .pairing:
            if model.pairingTrouble != nil { return AppLocalization.text(LocalizedStringResource("Pair Again")) }
            if model.diskImage.isChecking { return AppLocalization.text(LocalizedStringResource("Checking…")) }
            if model.pairingPath != nil, !model.diskImage.hasFiles { return AppLocalization.text(LocalizedStringResource("Downloading")) }
            return AppLocalization.text(LocalizedStringResource("Needed"))
        default: return AppLocalization.text(LocalizedStringResource("Needed"))
        }
    }
}

/// One item's page: what it is for, how to do it, and its check or switch.
struct SetupStepPage: View {
    @Environment(AppModel.self) private var model
    var step: SetupStep
    /// A page of the start flow (`StartRoute`): the step's symbol, name and one line on top in place of
    /// the status row, and the flow's buttons at the bottom doing what Open Settings did.
    var hero = false

    var body: some View {
        switch step {
        case .runner, .developerMode, .automation: formPage
        default: cardPage
        }
    }

    /// The steps the phone can't check: a native form with the steps, Open Settings and the switch.
    private var formPage: some View {
        Form {
            if hero {
                StartHero(symbol: step.symbol, title: step.rowTitle, line: step.pageSummary, done: model.stepReadyForUse(step))
            } else {
            Section {
                LabeledContent {
                    Text(model.isDone(step) ? "Done" : "Needed").foregroundStyle(model.isDone(step) ? Color.green : Color.orange)
                } label: {
                    // "Status", not the step's name: the page's title already says it (the owner,
                    // Nov 20 2026: say each thing once).
                    Label("Status", systemImage: step.symbol)
                }
            } footer: {
                Group {
                    Text(step.pageSummary)
                }
                .settingsFooter()
            }
            }
            Section {
                ForEach(Array(lines.enumerated()), id: \.offset) { i, line in
                    Label { Text(LocalizedStringKey(line)) } icon: { Image(systemName: "\(i + 1).circle") }.font(.allo(.subheadline))
                }
            } header: {
                Group {
     Text("How To") 
                }
                .settingsHeader()
            }
            Section {
                if !hero { Button("Open Settings", systemImage: "gear") { openSettings(model, for: step) } }
                Toggle(confirmTitle, isOn: confirmBinding)
            } footer: {
                Group {
                    Text("iOS doesn’t let Poki check this one, so turn the switch on once it’s done.")
                }
                .settingsFooter()
            }
        }
        // The step's name as Connection and the welcome list it (the owner, Nov 20 2026: one name each).
        .navigationTitle(hero ? Text(verbatim: "") : Text(step.rowTitle))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if !model.computerPrepared { model.loopback.resume() } }
    }

    private var lines: [String] {
        switch step {
        case .runner: [
            "Install **Poki Runner** (poki-runner-unsigned.ipa) with the same tool and Apple ID you used for Poki.",
            "Open **Settings › General › VPN & Device Management**, tap your Apple ID, then tap **Trust**.",
            "Don’t open Poki Runner yourself. Poki starts it when an agent needs this iPhone.",
        ]
        case .developerMode: [
            SetupStep.inProcess ? "Open **Settings › Privacy & Security › Developer Mode**." : "Open **Settings › Privacy & Security › Developer Mode**. It appears once Poki Runner is installed.",
            "Turn on Developer Mode, then tap **Restart**.",
            "After restarting, unlock this iPhone and tap **Turn On**.",
        ]
        default: [
            "Open **Settings › Developer**. It appears once Developer Mode is on.",
            "Turn on **Enable UI Automation**.",
        ]
        }
    }

    private var confirmTitle: LocalizedStringKey {
        switch step {
        case .runner: "Poki Runner Is Installed and Trusted"
        case .developerMode: "Developer Mode Is On"
        default: "UI Automation Is On"
        }
    }

    private var confirmBinding: Binding<Bool> {
        switch step {
        case .runner: binding(\.runnerInstalled)
        case .developerMode: binding(\.developerMode)
        default: binding(\.uiAutomation)
        }
    }

    /// Loopback, pairing and background: the same native form, with their live sections.
    private var cardPage: some View {
        Form {
            if hero {
                StartHero(symbol: step.symbol, title: step.rowTitle, line: step.pageSummary,
                          done: model.stepReadyForUse(step))
            } else {
            Section {
                LabeledContent {
                    if step == .loopback && model.loopback.state == .checking && model.setup.loopback != .none {
                        Text("Checking…").foregroundStyle(.secondary)
                    } else {
                        Text(model.stepReadyForUse(step) ? "Done" : "Needed").foregroundStyle(model.stepReadyForUse(step) ? Color.green : Color.orange)
                    }
                } label: {
                    // "Status", not the step's name: the page's title already says it (the owner,
                    // Nov 20 2026: say each thing once).
                    Label("Status", systemImage: step.symbol)
                }
            } footer: {
                Group {
                    Text(step.pageSummary)
                }
                .settingsFooter()
            }
            }
            // The loopback's page offers the cellular shortcut itself (LoopbackPage, the owner's rule).
            content
        }
        // The step's name as Connection and the welcome list it (the owner, Nov 20 2026: one name each).
        .navigationTitle(hero ? Text(verbatim: "") : Text(step.rowTitle))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            guard !model.computerPrepared else { return }
            model.loopback.resume()
            reconnectBuiltInIfNeeded(model, for: step)
        }
        .onDisappear { if step == .pairing { model.leftPairing() } }
    }

    private func binding(_ key: WritableKeyPath<SetupState, Bool>) -> Binding<Bool> {
        Binding(get: { model.setup[keyPath: key] }, set: { model.setup[keyPath: key] = $0 })
    }

    @ViewBuilder private var content: some View {
        switch step {
        case .loopback: LoopbackPage(hero: hero)
        case .pairing: PairingPage()
        case .background: BackgroundPage()
        case .runner, .developerMode, .automation: EmptyView()
        }
    }
}
