import CryptoKit
import PokiCore
import SwiftUI
import UIKit
import UserNotifications
import notify

/// The app's state and the glue between PokiCore, PokiLauncher, the loopback, the Live Activity and
/// approvals. One instance, owned by PokiApp.
@MainActor
@Observable
final class AppModel {
    let storage: PokiStorage
    var setup: SetupState { didSet { setup.save(storage: storage) } }
    let identity: RelayIdentity
    /// The person's own relay (Connect). Poki has no default relay and sends nothing until one is set.
    private(set) var relayAddress: RelayAddress?
    /// The relay on or off (Agents > MCP Relay). On by default, and turned on when an address is set;
    /// off, Poki makes no relay connection and only its own chat agent can use the phone.
    private(set) var relayEnabled: Bool
    /// The relay Poki connects to: the address, while the relay is on.
    var activeRelay: RelayAddress? { relayEnabled ? relayAddress : nil }

    func setRelayEnabled(_ on: Bool) {
        guard on != relayEnabled, relayAddress != nil || !on else { return }
        relayEnabled = on
        storage.defaults.set(on, forKey: "relayEnabled")
        log.add("relay", on ? "turned on" : "turned off")
        if !on { relayStatus = .off }
        guard sessionOn else { return }
        if on, let relayAddress {
            resumeRestingSession()
            core.start(relay: relayAddress)
        } else { core.stop() }
    }
    let loopback: LoopbackMonitor
    @ObservationIgnored lazy var loopbackRecovery = LoopbackRecovery(
        active: { UIApplication.shared.applicationState == .active },
        canRun: { [weak self] in self?.canAutoRecoverLoopback == true },
        canInterrupt: { [weak self] in self?.canInterruptForLoopback($0) == true },
        stillNeeded: { [weak self] in self?.needsLoopbackRecovery($0) == true },
        status: { [weak self] in (self?.loopback.isWorking == true, self?.loopback.probeStartedAt) },
        check: { [weak self] in self?.loopback.check() },
        launch: { [weak self] in
            guard let self else { return {} }
            var background = UIBackgroundTaskIdentifier.invalid
            let end: @MainActor () -> Void = {
                guard background != .invalid else { return }
                UIApplication.shared.endBackgroundTask(background)
                background = .invalid
            }
            background = UIApplication.shared.beginBackgroundTask(withName: "Poki Loopback Shortcut") {
                Task { @MainActor in end() }
            }
            LoopbackShortcut.shared.listen(true, model: self)
            UIApplication.shared.open(LoopbackShortcut.recoveryRun)
            return end
        },
        onFailure: { [weak self] in self?.presentLoopbackFailure() }
    )
    let tunnel = LoopbackTunnel()
    let background = BackgroundKeeper()
    let diskImage = DiskImageStore()
    /// Poki keeps its own signing: the Apple Account, the next build ready ahead of time, Install.
    let signer = SelfSigner()
    let voice: VoiceModel
    private(set) var runner = RunnerStatus.idle
    private(set) var relayStatus = RelayStatus.off
    private(set) var sessionOn = false { didSet { historyTaskChanged() } }
    private(set) var activityText = "Idle"
    private(set) var lastAction: String?
    private(set) var approvals: [PendingApproval] = [] { didSet { historyTaskChanged() } }
    private(set) var pairing: PairingEvent?
    private var pairingAttempt: UUID?
    private(set) var problem: String?
    /// The text the local connection last put in `problem` (another VPN is on), so only that is cleared.
    private var tunnelAttention: String?
    /// The agent's recent actions, newest last, for the home screen.
    private(set) var recentSteps: [RecentStep] = []
    /// The app the agent is in, from its last step.
    private(set) var currentApp: String?
    /// What the core last saw of the screen: the small picture it already makes of every look (the Live
    /// Activity's), for the task card of the task under way. Kept in memory only, and dropped when a
    /// task or an agent's session begins or ends, so one task never shows another's screen.
    private(set) var lastShot: UIImage?
    /// The runner is stopped until the next agent request (idle, or the owner tapped Stop runner).
    private(set) var runnerPaused = false { didSet { historyTaskChanged() } }
    /// The owner paused Poki (Pause, the Hands switch, Stop on the Live Activity), as opposed to the
    /// runner standing by on its own after the idle time. The bear sleeps and Hands reads off only for
    /// this one: standing by after a quiet minute is still ready. Cleared when the runner starts again.
    private(set) var ownerPaused = false
    /// What the in-process session does when Poki stands by between tasks (idle, the end of a task, Poki
    /// coming to the front, a hand-off). Closing it ends the iOS session, and the next one asks for the
    /// passcode again.
    enum IdleSessionPolicy: Equatable {
        case close, pauseAutomation
        /// iOS 18 to 26 run Poki on an XCTest session, and iOS asks for the passcode again for each new
        /// one, so there the session stays and only Automation Mode goes off. iOS 27 keeps closing it.
        static func forSystem(_ version: OperatingSystemVersion) -> IdleSessionPolicy {
            version.majorVersion >= 27 ? .close : .pauseAutomation
        }
    }
    let idleSessionPolicy: IdleSessionPolicy
    /// Agents › Approvals: how the owner is asked, or never. The saved choice (`ApprovalClassifier.mode`)
    /// is the one copy: the pages here show it, and PokiCore's rules and each approval's route read it
    /// at every step, so a change counts from the next step.
    var approvalMode: ApprovalClassifier.Mode {
        get {
            access(keyPath: \.approvalMode)
            return ApprovalClassifier.mode(in: storage)
        }
        set {
            withMutation(keyPath: \.approvalMode) {
                // The first choice here saves the sensitivity Rules shows with it: beside a saved way of asking a
                // sensitivity counts as chosen, and one left from 0.3.1 or 0.3.0 would move it behind the slider.
                if ApprovalClassifier.Mode(rawValue: storage.defaults.string(forKey: ApprovalClassifier.modeKey) ?? "") == nil {
                    storage.defaults.set(classifierLevel.rawValue, forKey: ApprovalClassifier.levelKey)
                }
                storage.defaults.set(newValue.rawValue, forKey: ApprovalClassifier.modeKey)
            }
            log.add("approval", "ask before sensitive steps: \(newValue.rawValue)")
            for observer in approvalModeObservers { observer() }
        }
    }
    /// Whether a sensitive step waits for the owner now.
    var asksBeforeSensitiveSteps: Bool { approvalMode != .off }
    private var approvalModeObservers: [() -> Void] = []
    func addApprovalModeObserver(_ observer: @escaping () -> Void) { approvalModeObservers.append(observer) }
    private var stopAskingObservers: [() -> Void] = []
    /// Called when Don’t Ask Again turned approvals off, for the chat to say so.
    func addStopAskingObserver(_ observer: @escaping () -> Void) { stopAskingObservers.append(observer) }
    var classifierLevel: ApprovalClassifier.Level {
        didSet {
            storage.defaults.set(classifierLevel.rawValue, forKey: ApprovalClassifier.levelKey); log.add("approval", "sensitivity: \(classifierLevel.rawValue)")
            // Likewise the way of asking Rules shows, so the sensitivity counts as chosen here.
            if ApprovalClassifier.Mode(rawValue: storage.defaults.string(forKey: ApprovalClassifier.modeKey) ?? "") == nil {
                storage.defaults.set(approvalMode.rawValue, forKey: ApprovalClassifier.modeKey)
            }
        }
    }
    /// Lists ask_poki for outside agents. Testing only, off.
    var askPokiTool: Bool {
        didSet { storage.defaults.set(askPokiTool, forKey: AskPoki.onKey); log.add("chat", "ask_poki tool: \(askPokiTool ? "on" : "off")"); AskPoki.refresh() }
    }
    private static let idleStopDefaultsName = "idleStopSeconds.v4"
    var idleStopSeconds: Int {
        didSet { storage.defaults.set(idleStopSeconds, forKey: Self.idleStopDefaultsName); log.add("runner", "idle stop set to \(idleStopSeconds) s") }
    }
    /// Poki was on when it last ran; it turns itself on again at launch. Poki Setup's install turns it
    /// on the first time (see `init`).
    private(set) var wantsOn: Bool {
        get { storage.defaults.bool(forKey: computerPrepared ? "computerPrepared.wantsOn" : "wantsOn") }
        set { storage.defaults.set(newValue, forKey: computerPrepared ? "computerPrepared.wantsOn" : "wantsOn") }
    }
    /// The setup step the Live Activity is guiding, if any.
    private(set) var guiding: SetupStep?
    /// The pairing file, if it is really there. The path is never stored: the app's container moves
    /// when Poki is installed again, and a stored path then points at nothing.
    var pairingPath: String? {
        guard !computerPrepared else { return nil }
        _ = pairingFileSeen
        if FileManager.default.fileExists(atPath: storage.phonePairingFileURL.path) { return storage.phonePairingFileURL.path }
        return FileManager.default.fileExists(atPath: storage.pairingFileURL.path) ? storage.pairingFileURL.path : nil
    }
    /// Whether the pairing file was there at the last look. Poki Setup on a computer writes it into
    /// Poki's container after an install, while Poki may be running: setting this redraws what depends
    /// on `pairingPath` (the file itself is not observed).
    private var pairingFileSeen: Bool
    /// Looks for a pairing file Poki Setup put in the container (at launch, on coming to the front,
    /// and every few seconds on the pairing step).
    func lookForHandedPairing() {
        guard !computerPrepared else { return }
        let there = FileManager.default.fileExists(atPath: storage.pairingFileURL.path)
        guard there != pairingFileSeen else { return }
        pairingFileSeen = there
        // A pairing made here writes the same file just before it reports `paired`, which handles it.
        guard there, !pairingUnderWay else { return }
        try? (storage.pairingFileURL as NSURL).setResourceValue(URLFileProtection.completeUntilFirstUserAuthentication, forKey: .fileProtectionKey)
        SetupVault.mirrorPairingFromContainer(storage: storage)
        pairingFileSaved(at: storage.pairingFileURL)
        log.add("pairing", "pairing file from Poki Setup found")
    }
    /// Why the phone refused the pairing the last time the runner started, until it is accepted again.
    private(set) var pairingTrouble: String?
    /// When the phone last accepted the pairing (the runner got past the pairing step).
    private(set) var pairingVerifiedAt: Date?
    /// The loopback took the connection, but the phone's remote pairing service did not answer through
    /// it (GitHub issue 69). The loopback probe only connects, so it still reads Working; the
    /// Loopback page says so. false once the phone answers again.
    private(set) var servicesSilent = false
    private var loopbackDropped = false
    /// The runner has been launching for a while: iOS may be asking for the passcode.
    private(set) var passcodeHint = false
    /// Turning on now will probably bring up iOS's passcode screen (no automation has started since
    /// this iPhone last restarted, or ever): the owner is told first (`passcodeHeadsUp`).
    var passcodeExpected: Bool { storage.defaults.double(forKey: Self.automationBootKey) != BootClock.current }
    var passcodeHeadsUp = false
    private(set) var passcodeConfirmationPending = false
    static let passcodeConfirmationMessage: LocalizedStringResource = "To turn on automation, open Settings › Setup and tap Continue."
    /// The note's text (PokiApp's alert). Its translations are looked up by this exact English key.
    static let passcodeHeadsUpMessage: LocalizedStringResource = "This is the first time Poki starts automation since your iPhone restarted, so iOS will ask for your passcode. It may ask only when Poki first operates the phone. That screen belongs to iOS. Poki can’t see or read what you enter, and it asks only once until the next restart."
    private var passcodeHeadsUpReconnect = true
    private var passcodeHeadsUpSeen = 0.0
    private static let automationBootKey = "automationStartedBoot"
    /// Automation started in this boot: iOS will not ask again until the next restart.
    private func automationStarted() {
        InProcessWDA.gate.withLock { $0.startedThisBoot = true }
        AutomationAllowance(boot: BootClock.current, at: Date()).save(in: storage)
        guard storage.defaults.double(forKey: Self.automationBootKey) != BootClock.current else { return }
        storage.defaults.set(BootClock.current, forKey: Self.automationBootKey)
    }
    /// Continue on the note: Poki turns on, and iOS's passcode screen comes next.
    func continueAfterPasscodeHeadsUp() {
        guard passcodeConfirmationPending else { return }
        passcodeConfirmationPending = false
        passcodeHeadsUp = false
        passcodeHeadsUpSeen = BootClock.current
        if let why = passcodeHeldOpen {
            passcodeHeldOpen = nil
            warmInProcess(why)
            return
        }
        startSession(reconnectLocal: passcodeHeadsUpReconnect)
    }
    func cancelPasscodeHeadsUp() {
        let wasHoldingAnOpen = passcodeHeldOpen != nil
        passcodeConfirmationPending = false
        passcodeHeadsUp = false
        passcodeHeldOpen = nil
        if wasHoldingAnOpen {
            InProcessWDA.gate.withLock { $0.declined = true }
            inProcessSession = .failed(code: "passcode_declined", detail: "the owner cancelled automation authorization")
            host.update(runner: coreState(of: runner))
        }
    }
    /// The in-process open waiting for Continue on the passcode note: its reason.
    private var passcodeHeldOpen: String?
    /// The hand-off the agent asked the owner for, while it waits (shown on the home screen too).
    private(set) var handoffText: String? { didSet { historyTaskChanged() } }
    private var launchingSince: Date?
    private var endCheck = 0
    /// Not set at launch: a fresh launch has run nothing, so Install is available at once.
    private var lastAgentActivity = Date.distantPast
    private var chatTaskActive = false { didSet { historyTaskChanged() } }
    /// The last agent step (a tool call, a hand-off), for Install's wait. Turning on or waking the
    /// runner is not a step: lastAgentActivity counts those for the idle stop, this does not.
    private var lastStepAt = Date.distantPast
    /// The agent's step now running (its label and start), for the foreground check above.
    private var stepUnderWay: (summary: String, started: Date)? { didSet { historyTaskChanged() } }
    /// When the last approval ended, so a Stop landing on the Live Activity right after is not taken.
    private var lastApprovalAnswered: Date?
    private var idleTimer: Timer?
    private var resting = false
    private var launcherConfig: LauncherConfig?
    private var launcherStartedMountedOnly = false
    private var pendingFastVoiceWake = false
    private var talkStoppedByOwner = false

    let host = AppCoreHost()
    let autoUnlock = AutoUnlock()
    /// Automatic Unlock is available on iPhone; unlocking stays off until the owner opts in and saves a passcode.
    nonisolated static let automaticUnlockAvailable = true
    var supportsAutoUnlock: Bool { Self.automaticUnlockAvailable && UIDevice.current.userInterfaceIdiom == .phone }
    /// Poki Runner or Poki's own process, fixed for this launch (Debug tab).
    let automationPath: AutomationPath
    let computerPrepared: Bool
    var localListening: Bool { localListener?.isListening == true }
    private let core: LiveCore
    /// Poki Setup's poki-mcp over the USB cable or the same Wi-Fi, beside the relay (issue #609).
    private var localListener: LocalListener?
    private let launcher: RunnerLauncher
    private let pairer: DevicePairing
    private let pairingKeepAlive = KeepAlive()
    private let activity: ActivityController
    private var activitySplitViewSession: String?

    /// Presentation-only refresh: no session, runner, approval or conversation is restarted.
    func languageChanged() {
        ApprovalNotice.registerActions()
        activity.languageChanged()
    }

    /// The Live Activity during a talk with Poki: what the talk is doing, and End.
    private var talkActivity: TalkActivity?

    /// Talk Here (TalkHereIntent): starts the talk with Poki in the background.
    func talkHere(presentSpeechPermission: SpeechPermissionPresenter) async -> TalkHereOutcome {
        await talkActivity?.startHere(presentSpeechPermission: presentSpeechPermission) ?? .liveActivityUnavailable
    }
    let log = AppLog.shared
    private var eventsTask: Task<Void, Never>?
    private var handoffTimer: Timer?
    @ObservationIgnored private var terminationObserver: NSObjectProtocol?
    private var sessionStartTask: Task<Void, Never>?
    private(set) var sessionStarting = false
    private var pendingPrepareForTask = false
    private let requiresDiskImageCheck: Bool

    /// No task is running, so an install (which ends Poki) disturbs nothing: no agent step under way,
    /// no approval waiting, and a minute since the agent last did something.
    var signingIdle: Bool { signingBusyReason == nil }

    /// Why Install waits, or nil when nothing is under way. A step whose end never arrived (the
    /// session was turned off mid-step, or the call hung) stops counting after two minutes, so a
    /// lost event cannot keep Install off for good.
    var signingBusyReason: String? {
        if !approvals.isEmpty { return AppLocalization.text(LocalizedStringResource("An approval is waiting for you.")) }
        if sessionStarting { return AppLocalization.text(LocalizedStringResource("Poki is turning on.")) }
        if let step = stepUnderWay, sessionOn, Date().timeIntervalSince(step.started) < 120 {
            return AppLocalization.text(LocalizedStringResource("The agent is doing a step, \(step.summary)."))
        }
        let since = Date().timeIntervalSince(lastStepAt)
        if since < 60 { return AppLocalization.text(LocalizedStringResource("The agent acted \(Int(since)) s ago. Install opens a minute after its last step.")) }
        return nil
    }

    /// Hands the signer the phone's own services and starts it (at launch).
    func startSigner() {
        guard !computerPrepared else { return }
        signer.phone = { [weak self] in
            guard let self, let path = self.pairingPath, self.loopback.isWorking else { return nil }
            return ["device_address": "10.7.0.1", "pairing_file": path, "host_name": "Poki"]
        }
        signer.ensurePhoneConnection = { [weak self] automatic in
            guard let self, self.pairingPath != nil else { return false }
            if Self.onSimulator { return self.loopback.isWorking }
            return await self.loopbackRecovery.restore(for: automatic ? .automaticSigning : .signing)
        }
        signer.loopbackRecoveryAttempted = { [weak self] in self?.loopbackRecovery.attemptedDuringOutage == true }
        InstalledApps.shared.phone = signer.phone
        signer.isIdle = { [weak self] in self?.signingIdle ?? false }
        signer.whyUnreachable = { [weak self] in self?.signerUnreachable ?? .loopback }
        signer.busyReason = { [weak self] in self?.signingBusyReason }
        signer.beforeExit = { [weak self] in await self?.windDownForUpdate() }
        signer.start()
    }

    var connectionInUse: Bool {
        if sessionOn || sessionStarting { return true }
        return pairingUnderWay
    }

    var connectionMethod: SetupState.Loopback {
        if setup.loopback != .none { return setup.loopback }
        // The external app is the way (ESP-168); the built-in connection is only ever chosen.
        return .proxy
    }

    var canAutoRecoverLoopback: Bool {
        !computerPrepared && !Self.onSimulator && setup.loopback == .proxy && LoopbackShortcut.shared.canRun && LoopbackShortcut.shared.isSetUp
    }

    private func canInterruptForLoopback(_ demand: LoopbackRecovery.Demand) -> Bool {
        guard inFront, signer.installFinish == .idle, !pairingUnderWay,
              !passcodeConfirmationPending, !inProcessPasscode, approvals.isEmpty, handoffText == nil else { return false }
        if demand == .automation || demand == .signing || demand == .pairing { return true }
        return !chatTaskActive && stepUnderWay == nil && outsideAgentsAtWork.isEmpty && endingTasks == 0 && !voice.isOn
    }

    private func needsLoopbackRecovery(_ demand: LoopbackRecovery.Demand) -> Bool {
        switch demand {
        case .screenHistory: return HistoryCapture.shared.needsLoopbackRecovery
        case .automation: return automationNeedsLoopbackRecovery
        case .pairing: return pairingRecovery != nil
        case .automaticSigning, .signing: return pairingPath != nil && signer.installFinish == .idle
        }
    }

    private func presentLoopbackFailure() {
        guard loopbackRecovery.failurePending, UIApplication.shared.applicationState == .active else { return }
        let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive && $0.keyWindow != nil }?.keyWindow
        guard var presenter = window?.rootViewController else { return }
        while let next = presenter.presentedViewController { presenter = next }
        guard !(presenter is UIAlertController), !presenter.isBeingDismissed else { return }
        let alert = UIAlertController(
            title: AppLocalization.text(LocalizedStringResource("Local Connection Not Restored")),
            message: LoopbackRecovery.retryHelp,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: AppLocalization.text(LocalizedStringResource("OK")), style: .default))
        presenter.present(alert, animated: true)
        loopbackRecovery.dismissFailure()
    }

    /// look, do or status run here as a relay call would be (the Debug probe's end-to-end check).
    /// The probe opened the in-process session itself (on the simulator there is no launcher), so
    /// PokiCore may act now.
    func inProcessReadyForProbe() {
        inProcessSession = .open
        clearLoopbackProblemIfNeeded()
        host.update(runner: .running)
        probeDriven = true
    }

    func phoneTool(_ name: String, arguments: String) async -> (text: String, isError: Bool) {
        if let message = signer.installMessage { return (message, true) }
        let result = await core.tool(name, arguments: arguments)
        return (result.text, result.isError)
    }

    /// The same call with its picture, for the gym scorecard (the Debug probe's `gym` mode).
    func phoneToolWithPicture(_ name: String, arguments: String) async -> PokiCore.ToolAnswer {
        await core.callTool(name, arguments: arguments)
    }

    /// The chats watch the steps and approvals of the task they run (the in-app chat and an outside
    /// agent's hand-off each have one).
    private var shellObservers: [(ShellEvent) -> Void] = []
    /// Told when an approval the model would not allow goes on to the owner's card, by id.
    private var approvalObservers: [(String) -> Void] = []
    func addApprovalObserver(_ observer: @escaping (String) -> Void) { approvalObservers.append(observer) }
    /// Approvals the chat model is checking, or that needed nobody; `approvals` are the owner's.
    private var checking: [PendingApproval] = []
    func addShellObserver(_ observer: @escaping (ShellEvent) -> Void) { shellObservers.append(observer) }
    /// A Debug probe drives PokiCore on the simulator without a runner session (the chat's end-to-end check).
    private(set) var probeDriven = false
    /// The app's MCP tools, including the optional delegation tool set by AskPoki.
    func setHostTools(_ tools: [HostTool]) {
        let capture = Harness.hideLiveActivity
        core.setHostTools(tools + [HostTool(name: capture.name, description: capture.description,
                                           schemaJSON: #"{"type":"object","properties":{},"additionalProperties":false}"#,
                                           requiresCurrentTask: true) { [weak self] _, session, _ in
            guard let self, let session else {
                return .init(text: "The phone task is no longer available.", jpeg: nil, isError: true)
            }
            return await self.hideLiveActivityForCapture(task: .external(session))
        }])
    }
    /// The gym probe answers approvals itself: with no session on, `handle` keeps them off the screen.
    var onProbeApproval: ((PendingApproval) -> Void)?

    var canPlanSplitView: Bool {
        (sessionOn || probeDriven) && automationPath == .inProcess && (probeDriven || PKInProcess.canUseDuoSplitView())
    }

    /// The outside agent driving the phone now: its MCP session's client, or the agent that handed
    /// a task to Poki. nil while Poki's own chat drives it.
    /// Each outside session's latest stated intent, until its step is logged.
    private var agentIntents: [String: String] = [:]

    var currentCaller: String? {
        let store = SessionStore.shared
        if let id = store.activeSessionID, let client = store.session(id)?.client { return client }
        return ChatModel.delegatedBusy
    }

    private let localVPNAvailableOverride: Bool?
    private var isLocalVPNAvailable: Bool { localVPNAvailableOverride ?? tunnel.available }
    private var builtInShouldYieldToExternal: Bool {
        setup.loopback == .builtIn && (!isLocalVPNAvailable || (loopback.isWorking && !tunnel.connected && !tunnel.busy))
    }

    convenience init() {
        self.init(computerPrepared: ComputerPreparation.enabled)
    }

    init(launcher: RunnerLauncher = RustLauncher(), pairer: DevicePairing = RustPairing(),
         automation: InProcessAutomation = PKInProcess.shared(), transport: HTTPTransport? = nil,
         systemVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion,
         requiresDiskImageCheck: Bool? = nil, imageMounted: @escaping () -> Bool = { AppModel.localDDIMounted },
         localVPNAvailable: Bool? = nil, codex: (any SubscriptionVoice)? = nil, storage: PokiStorage? = nil,
         loopback monitor: LoopbackMonitor? = nil, prepareDiskImageOnLaunch: Bool = true,
         computerPrepared: Bool = false) {
        let resolvedStorage = storage ?? .live
        self.storage = resolvedStorage
        self.computerPrepared = computerPrepared
        self.automationPath = computerPrepared ? .inProcess : AutomationPath.current
        let connection = monitor ?? LoopbackMonitor(observeNetwork: !computerPrepared)
        if computerPrepared { connection.suspend() }
        self.loopback = connection
        self.setup = SetupState.load(storage: resolvedStorage)
        self.identity = RelayIdentity(storage: resolvedStorage, deferLoad: storage == nil)
        self.relayAddress = RelayAddress.saved(in: resolvedStorage)
        self.relayEnabled = resolvedStorage.defaults.object(forKey: "relayEnabled") as? Bool ?? true
        self.classifierLevel = ApprovalClassifier.Level.saved(in: resolvedStorage)
        self.askPokiTool = resolvedStorage.defaults.bool(forKey: AskPoki.onKey)
        self.idleStopSeconds = resolvedStorage.defaults.object(forKey: Self.idleStopDefaultsName) as? Int ?? 60
        self.pairingFileSeen = !computerPrepared && FileManager.default.fileExists(atPath: resolvedStorage.pairingFileURL.path)
        self.localVPNAvailableOverride = localVPNAvailable
        self.imageMounted = imageMounted
        let activity = ActivityController()
        self.activity = activity
        ActivityController.endAll(excluding: { [weak activity] in
            await MainActor.run { activity?.currentActivityID }
        })
        self.automation = automation
        self.idleSessionPolicy = .forSystem(systemVersion)
        // iOS 27 lets a relaunched Poki open automation without the passcode while the boot's allowance
        // lasts, so a phone step from the background (Poki Anytime, an agent) does not wait for Poki in front.
        if IdleSessionPolicy.forSystem(systemVersion) == .close, AutomationAllowance.saved(in: resolvedStorage)?.covers(boot: BootClock.current, at: Date()) == true {
            InProcessWDA.gate.withLock { $0.startedThisBoot = true }
        }
        self.requiresDiskImageCheck = !computerPrepared && (requiresDiskImageCheck ?? !Self.onSimulator)
        // Isolated test storages restore/mirror synchronously here; live launches defer Keychain XPC
        // off the main thread once all stored properties are initialized below.
        if !computerPrepared, storage != nil {
            if SetupVault.restorePairingIfMissing(storage: resolvedStorage) { AppLog.shared.add("pairing", "pairing file restored from the Keychain after a reinstall") }
            else { SetupVault.mirrorPairingFromContainer(storage: resolvedStorage) }
        }
        let core = LiveCore(host: host, transport: transport ?? (automationPath == .inProcess ? InProcessWDA(openingSessions: inProcessOpens) : URLSessionTransport()), storage: resolvedStorage)
        self.core = core
        // Voice taps get the same rules and approval card as an agent's `do`.
        // Production instances (`storage == nil`) bind the live singleton CodexVoice bridge; isolated storage
        // instances must inject an explicit SubscriptionVoice bridge instead of falling back to `.shared`.
        let subscriptionBridge: (any SubscriptionVoice)? = codex ?? (storage == nil ? CodexVoice.shared : nil)
        let runVoicePhoneTool: @MainActor (String, String, PhoneOperationCancellation?) async -> VoicePhoneResult = { name, arguments, cancellation in
            #if DEBUG && targetEnvironment(simulator)
            if TalkRehearsal.asked { return VoicePhoneResult(await TalkRehearsal.step(name: name, arguments: arguments)) }
            #endif
            return await PhoneOperationCancellation.$current.withValue(cancellation) {
                let tool = { (name: String, arguments: String) async -> VoicePhoneResult in
                    if computerPrepared, !imageMounted(), !PhoneCapabilities.isBasicTool(name) {
                        return VoicePhoneResult(text: "not_sent: \(Self.preparationNeeded)", failed: true, screen: nil)
                    }
                    return VoicePhoneResult(await core.tool(name, arguments: arguments))
                }
                guard name == "open_app" else { return await tool(name, arguments) }
                return await VoiceApps.openResult(arguments, tool: tool, openLink: { url in
                    guard cancellation?.isCancelled != true, UIApplication.shared.applicationState == .active else { return false }
                    return await UIApplication.shared.open(url)
                })
            }
        }
        let runFastVoicePhoneTool: @MainActor (String, String, PhoneOperationCancellation?) async -> VoicePhoneResult = { name, arguments, cancellation in
            #if DEBUG && targetEnvironment(simulator)
            if TalkRehearsal.asked { return VoicePhoneResult(fastVoice: await TalkRehearsal.step(name: name, arguments: arguments)) }
            #endif
            return await PhoneOperationCancellation.$current.withValue(cancellation) {
                VoicePhoneResult(fastVoice: await core.fastVoiceTool(name, arguments: arguments))
            }
        }
        voice = VoiceModel(clearTap: { text, bundle, name in await core.clearTap(on: text, inApp: bundle, named: name, waiting: VoiceModel.approvalWait) },
                           phoneTool: { name, arguments, cancellation in
                               let result = await runVoicePhoneTool(name, arguments, cancellation)
                               return (result.text, result.failed, result.screen)
                           },
                           phoneToolResult: runVoicePhoneTool,
                           fastVoicePhoneToolResult: runFastVoicePhoneTool,
                           holdMicrophone: { [background] on in on ? background.pauseAudio() : background.resumeAudio() },
                           codex: subscriptionBridge,
                           storage: resolvedStorage)
        self.launcher = launcher
        self.pairer = pairer
        if !computerPrepared, storage == nil {
            if self.pairingFileSeen {
                SetupVault.mirrorPairingFromContainerInBackground(storage: resolvedStorage)
            } else {
                SetupVault.restorePairingIfMissingInBackground(storage: resolvedStorage) { [weak self] in
                    guard let self else { return }
                    self.pairingFileSeen = true
                    AppLog.shared.add("pairing", "pairing file restored from the Keychain after a reinstall")
                    self.turnOnIfWanted()
                }
            }
        }
        // inFront starts true before the first scene callback, including a background launch.
        self.activity.canStart = { [weak self] in self?.inFront == true && UIApplication.shared.applicationState == .active }
        host.update(key: identity.signingKey, hashes: identity.accessHashes)
        identity.onLoaded = { [weak self] in
            guard let self else { return }
            self.host.update(key: self.identity.signingKey, hashes: self.identity.accessHashes)
            if self.sessionOn { self.core.accessChanged() }
        }
        host.onConsent { [weak self] client, callback, connector in
            await self?.askToConnect(client: client, callback: callback, connector: connector) ?? false
        }
        if transport == nil, UIDevice.current.userInterfaceIdiom == .phone {
            host.onAutoUnlock { [weak self] timeout in
                await self?.unlockForLocalTask(timeout: timeout) ?? .skipped
            }
            host.onFastVoiceAutoUnlock { [weak self] timeout in
                await self?.unlockForLocalTask(timeout: timeout, forFastVoice: true) ?? .skipped
            }
            log.add("auto-unlock", "handler registered for \(automationPath.rawValue)")
        } else {
            log.add("auto-unlock", transport != nil ? "handler not registered for custom transport" : "handler not registered on this device")
        }
        let computers = LocalComputers(host: host) { [weak self] computer in
            // The owner's OK, as for a connector sign-in from a client the relay does not know.
            await self?.askToConnect(client: computer.describe, callback: computer.agent.isEmpty ? computer.app : "\(computer.app), \(computer.agent)", connector: computer.connector) ?? false
        }
        let log = self.log
        localListener = LocalListener(serve: { [weak core] connection, transport in
            await core?.serveLocal(connection, transport: transport, computers: computers)
        }, log: { line in Task { @MainActor in log.add("local", line) } })
        // PokiCore asks for a restart after two silent requests in a row. A slow gesture can be one of
        // them while the runner is fine, so the runner is asked first; only a runner that does not
        // answer is started again (each restart costs seconds and flashes the automation banner).
        host.onRestart { [weak self, automationPath] in
            let stopped = PhoneOperationCancellation.stopCheck()
            // Keep an active in-process session through the task; an initial failed open can retry.
            guard automationPath == .runner else {
                Task { @MainActor in
                    guard let self, !stopped() else { return }
                    self.log.add("runner", "PokiCore asked for a restart: keeping the in-process session through this task")
                    self.warmInProcess("PokiCore's restart")
                }
                return
            }
            Task.detached {
                guard !stopped() else { return }
                let answers = await RunnerProbe.answers()
                guard !stopped() else { return }
                await MainActor.run { AppLog.shared.add("runner", answers ? "PokiCore asked for a restart; the runner answers, so it was kept" : "PokiCore asked for a restart; the runner does not answer: restarting it") }
                if !answers { launcher.restart() }
            }
        }
        host.onWake { [weak self] in Task { @MainActor in self?.wakeRunner() } }
        host.onWarmUp { [weak self] in
            Task { @MainActor in
                guard let self, !PhoneOperationCancellation.stopped else { return }
                if self.automationPath == .runner { _ = self.host.runnerState() }
                else { self.prepareForTask() }
            }
        }
        if automationPath == .inProcess {
            host.onRetry { [weak self] in
                Task { @MainActor in
                    guard let self, !PhoneOperationCancellation.stopped else { return }
                    self.wakeRunner()
                    if self.sessionOn { self.host.update(runner: self.coreState(of: self.runner)) }
                }
            }
        }
        // Allow and Deny on the Live Activity run in this process and come straight here.
        ApprovalIntentBridge.install { [weak self] decision in
            guard let self else { return false }
            await self.decide(decision)
            return true
        }
        // The same answers from the approval notification's own buttons.
        Task { @MainActor in ApprovalNotice.registerActions() }
        listenForApprovals()
        talkActivity = TalkActivity(voice: voice, activity: self.activity, deviceName: { UIDevice.current.name },
                                    keepsActivity: { [weak self] in self?.sessionOn == true },
                                    ended: { [weak self] in self?.talkEnded() },
                                    endFromLiveActivity: { [weak self] in self?.stopFromOutside(AppModel.liveActivityEnd) })
        voice.onFastVoicePrepare = { [weak self] in self?.warmUpForFastVoice() }
        // One pump for the app's whole life. Cancelling a task that reads an AsyncStream ends the
        // stream for good, so a pump per session would go silent after the first Turn off (no steps,
        // no approvals, no relay state in the log, which is what happened on the phone).
        eventsTask = Task { [weak self, core] in
            for await event in core.events { self?.handle(event) }
        }
        host.onExternalTaskReturning { [weak self] session in
            await self?.externalCaptureTaskReturning(session)
        }
        host.onExternalTaskFinished { [weak self] session in
            await self?.externalCaptureTaskEnded(session)
        }
        setHostTools([])
        loopback.onChange = { [weak self] old, new in self?.loopbackChanged(from: old, to: new) }
        loopback.onPairingPort = { [weak self] port in self?.pairingPortFound(port) }
        loopback.onPairingPortSearchEnded = { [weak self] in self?.pairingPortSearchEnded() }
        // A built-in tunnel that fails or drops while Poki is on dials again by itself; the loopback
        // check that follows lets `loopbackChanged` start the runner, as for any other recovery.
        tunnel.wanted = { [weak self] in !computerPrepared && self?.sessionOn == true && self?.setup.loopback == .builtIn }
        tunnel.onReconnected = { [weak self] in self?.loopback.check() }
        // When Poki detects the owner's own VPN it stops: the tunnel says so here, and the problem clears when it is back.
        tunnel.onAttention = { [weak self] text in
            guard let self else { return }
            if let text {
                guard !self.loopback.isWorking, !self.hasOpenInProcessSession, !self.canStartTasks else { return }
                self.problem = text
                self.tunnelAttention = text
            } else if self.problem == self.tunnelAttention {
                self.problem = nil
                self.tunnelAttention = nil
            }
        }
        if !computerPrepared, prepareDiskImageOnLaunch {
            Task { [weak self] in
                guard let self else { return }
                await self.diskImage.ensureChecked()
                if !self.diskImage.hasFiles { await self.diskImage.download() }
            }
        }
        // Just installed by Poki Setup on a computer (its signing key still waits in the container, and
        // the owner never turned Poki on or off): Poki turns on by itself, so it does not stand at Off.
        if !computerPrepared, resolvedStorage.defaults.object(forKey: "wantsOn") == nil, FileManager.default.fileExists(atPath: SelfSigner.handedIdentity.path) {
            wantsOn = true
            log.add("session", "installed by Poki Setup: Poki turns on by itself")
        }
        // The installer on the Mac reads the hello and may leave a sealed model key while Poki is in front.
        handoffTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.inFront else { return }
                let now = Date()
                // Once setup is complete and a model key is already present, poll less aggressively.
                let interval: TimeInterval = (self.pairingPath != nil && ModelKeys.hasUsableKey(in: self.storage)) ? 10 : 2
                guard now.timeIntervalSince(self.lastHandoffTickAt) >= interval else { return }
                self.scheduleHandoffTick()
            }
        }
        // An agent whose session began before this launch is named from its connector.
        SessionStore.shared.connectorAgent = { [identity] hash in
            identity.secrets.first { $0.hash == hash }.map { $0.named ? $0.name : ($0.agent ?? $0.name) }
        }
        if resolvedStorage.defaults.string(forKey: "pokiSample") != nil { loadSample() }
        terminationObserver = NotificationCenter.default.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.appWillTerminate() }
        }
        // Installed over the local-VPN build (both use one bundle ID): this build has only external
        // connections, so a saved built-in choice becomes the external one. Otherwise Setup showed the
        // step done while Turn on said this build has no local VPN.
        if !computerPrepared, setup.loopback == .builtIn, !isLocalVPNAvailable {
            setup.loopback = .proxy
            setup.save(storage: resolvedStorage)
            log.add("loopback", "this build has no built-in connection: the saved choice is now an external one")
        }
    }

    isolated deinit {
        eventsTask?.cancel()
        idleTimer?.invalidate()
        handoffTimer?.invalidate()
        if let terminationObserver { NotificationCenter.default.removeObserver(terminationObserver) }
    }

    private func unlockForLocalTask(timeout: Double, forFastVoice: Bool = false) async -> AutoUnlockOutcome {
        guard supportsAutoUnlock else { return .skipped }
        // Stop revokes the old task's scope. A new task can unlock before it wakes automation.
        guard !PhoneOperationCancellation.stopped else {
            log.add("auto-unlock", "lock detected: task stopped before unlocking")
            return .failed
        }
        let normalTaskChecksClear = forFastVoice || (ChatModel.delegatedBusy == nil && approvals.isEmpty)
        guard sessionOn, normalTaskChecksClear,
              !passcodeConfirmationPending, !InProcessWDA.automationDeclined else {
            log.add("auto-unlock", "lock detected: the current task cannot unlock the iPhone")
            return .skipped
        }
        if automationPath == .runner {
            log.add("auto-unlock", "lock detected: allowed to try with a temporary session")
            return await autoUnlock.unlock(using: automation, session: .temporary, timeout: timeout)
        }
        if inProcessSession == .open {
            log.add("auto-unlock", "lock detected: allowed to try with the current session")
            return await autoUnlock.unlock(using: automation, session: .current, timeout: timeout)
        }
        guard !inProcessWarming, inProcessSession == .idle || inProcessSession == .opening else {
            log.add("auto-unlock", "lock detected: an automation session is changing")
            return .skipped
        }
        guard AutomationAllowance.saved(in: storage)?.covers(boot: BootClock.current, at: Date()) == true else {
            log.add("auto-unlock", "lock detected: iOS automation authorization must be obtained first")
            return .skipped
        }
        log.add("auto-unlock", "lock detected: allowed to try before preparing the task session")
        let epoch = inProcessEpoch
        inProcessOpensInFlight += 1
        inProcessOpens.enter()
        defer {
            if epoch == inProcessEpoch { inProcessOpensInFlight -= 1 }
            inProcessOpens.leave()
        }
        return await autoUnlock.unlock(using: automation, session: .beforeTask, timeout: timeout)
    }

    /// The in-process session as prepare last answered it in this process (ESP-152).
    private var inProcessSession = InProcessSession.idle { didSet { historyTaskChanged() } }
    var developerToolsFailure: LocalizedStringResource? {
        if case .failed("developer_framework_unavailable", _) = inProcessSession {
            return DiskImageStore.loadFailureMessage
        }
        return nil
    }
    /// Automation works through Poki's own session, whether or not the loopback answers (ESP-448).
    var hasOpenInProcessSession: Bool {
        automationPath == .inProcess && sessionOn && inProcessSession == .open
    }
    var preparingPhone: Bool {
        guard automationPath == .inProcess, sessionOn else { return false }
        switch inProcessSession {
        case .opening, .closing(reopen: true), .failed("open_under_way", _), .failed("open_poki_first", _): return true
        default: return false
        }
    }
    /// Poki's own automation session (ESP-152); a fake in tests.
    private let automation: InProcessAutomation
    private var preparingCellularImage = false
    private var inProcessWarming = false
    private var inProcessOpensInFlight = 0
    private let inProcessOpens = DispatchGroup()
    /// A failed local open went back to the loopback once since it last answered.
    private var retriedLocalDDIOnLoopback = false
    /// iOS is asking the owner for the passcode to allow automation (in-process): the open under way
    /// has been inside iOS's own "allow automation" call for `passcodeEvidence` seconds. A session
    /// that is merely slow to open or to read is not that (issue 347 showed the passcode prompt for
    /// one). The Live Activity and Poki's home ask the owner, and the agent reads that the owner has
    /// to enter it.
    private var inProcessPasscode = false
    /// When the open under way began: one that has not answered in `staleOpen` seconds no longer
    /// holds the next one back (seen on the phone: the banner up, the session open, and every look
    /// answered "still starting" because an open that never answered blocked all the others).
    private var inProcessWarmStarted = Date.distantPast
    private static let staleOpen: TimeInterval = 15
    private static let passcodeEvidence: TimeInterval = 3
    /// Counts closes, so an open that began before one is not taken as the state after it.
    private var inProcessEpoch = 0
    private var inProcessWarmToken = 0
    private var automationRevision: UInt64 = 0
    /// Standing by kept the session with Automation Mode off: the
    /// next open resumes it instead of making a new one, and a resume that fails is closed and opened again.
    private var sessionKept = false
    private var afterInProcessClose: [@MainActor () -> Void] = []
    private var pendingInProcessClose: String?
    /// A close of the in-process session once iOS has answered it: what it was for, and whether a
    /// session was open. The lifecycle check waits for this, not for the state to say closing.
    struct InProcessClose { let number: Int; let why: String; let closed: Bool; let seconds: Double }
    private(set) var lastInProcessClose: InProcessClose?

    /// How the last close left the session: kept with Automation Mode off (iOS 18 to 26), or closed.
    private var lastCloseKeptSession = false

    /// An open that a close overtook answered ready: the session it opened is closed again, unless
    /// a newer open or phone step wants it now (that one reuses the same session).
    private func closeLateOpen(_ why: String, afterCloseEpoch: Int? = nil) {
        guard afterCloseEpoch == nil || inProcessEpoch == afterCloseEpoch else { return }
        switch inProcessSession {
        case .idle:
            log.add("runner", "closing the session that the late open for \(why) left on")
            closeInProcess("a late open for \(why)", keepingSession: lastCloseKeptSession)
        case .closing(let reopen):
            guard !reopen else { return }
            // The close under way may have run before the open finished: close again after it.
            afterInProcessClose.append { [weak self] in
                guard let self, self.inProcessSession == .idle else { return }
                self.closeLateOpen(why, afterCloseEpoch: afterCloseEpoch)
            }
        default:
            break
        }
    }

    func closeInProcess(_ why: String, keepingSession: Bool = false, then: (@MainActor () -> Void)? = nil) {
        guard automationPath == .inProcess else { return }
        autoUnlock.cancelAttempt()
        if let then { afterInProcessClose.append(then) }
        if case .closing = inProcessSession {
            if !keepingSession { pendingInProcessClose = why; lastCloseKeptSession = false }
            return
        }
        lastCloseKeptSession = keepingSession
        inProcessSession = .closing(reopen: false)
        inProcessEpoch += 1
        let closeEpoch = inProcessEpoch
        let hadOpening = inProcessOpens.wait(timeout: .now()) == .timedOut
        inProcessWarming = false
        inProcessOpensInFlight = 0
        retriedLocalDDIOnLoopback = false
        endPasscodeWait(opened: false)
        let queue = DispatchQueue.global(qos: .userInitiated)
        let complete: @Sendable ([String: Any], Bool) -> Void = { [weak self] result, kept in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let reopen: Bool
                if case .closing(let requested) = self.inProcessSession { reopen = requested } else { reopen = false }
                self.inProcessSession = .idle
                self.sessionKept = kept
                let pendingClose = self.pendingInProcessClose
                self.pendingInProcessClose = nil
                if kept, let pendingClose {
                    self.closeInProcess(pendingClose)
                    if reopen { self.inProcessSession = .closing(reopen: true) }
                    return
                }
                if keepingSession, !kept { self.log.add("runner", "Automation Mode could not pause for \(why): closing the session instead") }
                self.log.add("runner", kept
                    ? "Automation Mode pause for \(why): \(result["paused"] as? Bool == true ? "paused" : "unavailable")"
                    : "in-process session close for \(why): \(result["closed"] as? Bool == true ? "closed" : "already closed")")
                self.lastInProcessClose = InProcessClose(number: (self.lastInProcessClose?.number ?? 0) + 1, why: why,
                                                         closed: !kept && result["closed"] as? Bool == true,
                                                         seconds: result["seconds"] as? Double ?? 0)
                let callbacks = self.afterInProcessClose
                self.afterInProcessClose.removeAll()
                for callback in callbacks { callback() }
                if reopen, self.sessionOn { self.wakeRunner(asked: "a phone step arrived while closing") }
            }
        }
        queue.async { [weak self, automation, inProcessOpens] in
            var result = keepingSession ? automation.pauseAutomation() : automation.close()
            let kept = keepingSession && result["paused"] as? Bool == true && result["how"] as? String != "no session"
            if keepingSession, !kept { result = automation.close() }
            complete(result, kept)
            if hadOpening {
                // An open can outlive the first close (iOS can hold its passcode prompt for about a
                // minute). Finish reporting this close immediately and close any session left behind
                // once all overtaken opens return.
                inProcessOpens.notify(queue: queue) {
                    Task { @MainActor [weak self] in self?.closeLateOpen(why, afterCloseEpoch: closeEpoch) }
                }
            }
        }
    }

    /// Mounting developer services does not enable Automation Mode. A probe-driven model already
    /// has the session the probe opened, so it starts no other.
    func prepareForTask() {
        if computerPrepared {
            if !PhoneOperationCancellation.stopped, !sessionOn, !probeDriven, imageMounted() { startSession() }
            return
        }
        guard !PhoneOperationCancellation.stopped, automationPath == .inProcess, setup.loopback != .none, !probeDriven else { return }
        if !sessionOn {
            pendingPrepareForTask = true
            startSession()
        }
        guard sessionOn, runnerPaused else { return }
        resumeRestingSession()
        pendingPrepareForTask = false
        runnerPaused = false
        host.setPaused(false)
        launchRunner()
    }

    /// Warm up or reuse the automation service immediately when Fast Voice opens the microphone,
    /// overlapping startup with speech instead of waiting until final transcription arrives.
    func warmUpForFastVoice() {
        guard !PhoneOperationCancellation.stopped, setup.loopback != .none, !probeDriven,
              !InProcessWDA.automationDeclined, !passcodeConfirmationPending else { return }
        talkStoppedByOwner = false
        if !sessionOn {
            pendingPrepareForTask = true
            pendingFastVoiceWake = true
            startSession()
            return
        }
        resumeRestingSession()
        pendingFastVoiceWake = false
        guard automationPath == .inProcess else {
            if runnerPaused { wakeRunner(asked: "Fast Voice opened the microphone", updateActivity: false) }
            return
        }
        if hasOpenInProcessSession, !runnerPaused {
            lastAgentActivity = Date()
            host.update(runner: .automationReady(revision: automationRevision))
            return
        }
        let canOpenWithoutPasscodeBlock = InProcessWDA.gate.withLock { $0.startedThisBoot || $0.inFront }
            && !(passcodeExpected && passcodeHeadsUpSeen != BootClock.current && inFront && !Self.onSimulator)
        guard canOpenWithoutPasscodeBlock else {
            prepareForTask()
            return
        }
        let shouldRestartLauncher = !runnerPaused && !runner.isRunning
            && ["idle", "failed", "waiting_network"].contains(runner.state)
        wakeRunner(asked: "Fast Voice opened the microphone", updateActivity: false)
        if shouldRestartLauncher {
            launchRunner()
        }
    }

    enum CellularPreparation: Equatable {
        case mounted, automationOff, needsLocalConnection, busy, ready, preparing, retry

        var canPrepare: Bool { self == .ready || self == .retry }
    }

    var cellularPreparation: CellularPreparation { cellularPreparation(imageMounted: Self.localDDIMounted) }

    func cellularPreparation(imageMounted: Bool) -> CellularPreparation {
        if imageMounted { return .mounted }
        guard sessionOn, !ownerPaused else { return .automationOff }
        guard setup.loopback != .none, loopback.isWorking || canAutoRecoverLoopback else { return .needsLocalConnection }
        guard automationPath == .inProcess, !probeDriven, inProcessSession == .idle,
              !chatTaskActive, stepUnderWay == nil, approvals.isEmpty, handoffText == nil,
              outsideAgentsAtWork.isEmpty, endingTasks == 0 else { return .busy }
        if preparingCellularImage { return .preparing }
        if runnerPaused { return .ready }
        if runner.isRunning || runner.state == "failed" || runner.state == "waiting_network" { return .retry }
        return .preparing
    }

    /// Use the launcher to mount the image. Automation Mode still opens on the next phone step.
    func prepareForCellular() {
        guard cellularPreparation.canPrepare else { return }
        preparingCellularImage = true
        log.add("runner", "preparing the developer disk image for cellular from Diagnostics")
        if runnerPaused { prepareForTask() }
        else { launchRunner() }
    }

    func warmInProcess(_ why: String) {
        guard !PhoneOperationCancellation.stopped, automationPath == .inProcess, sessionOn, runner.isRunning,
              inProcessSession != .idle, inProcessSession != .open, !autoUnlock.isAttempting else { return }
        if case .closing = inProcessSession { return }
        if InProcessWDA.automationDeclined || passcodeConfirmationPending { return }
        // The first open since the iPhone restarted is what brings up iOS's passcode screen: with
        // Poki in front, the owner is told just before it (Continue opens; elsewhere the Live
        // Activity asks for it once iOS has held its "allow automation" call for `passcodeEvidence` seconds).
        if passcodeExpected, passcodeHeadsUpSeen != BootClock.current, inFront, !Self.onSimulator, !inProcessWarming {
            passcodeHeldOpen = why
            passcodeConfirmationPending = true
            passcodeHeadsUp = true
            host.update(runner: coreState(of: runner))
            log.add("runner", "first automation since this iPhone restarted: requested notice that iOS will ask for the passcode")
            return
        }
        if inProcessWarming {
            guard Date().timeIntervalSince(inProcessWarmStarted) > Self.staleOpen else { return }
            log.add("runner", "the in-process open under way has not answered in \(Int(Self.staleOpen)) s: asking again for \(why)")
        }
        log.add("session-timing", String(format: "session_requested uptime=%.6f", ProcessInfo.processInfo.systemUptime))
        inProcessWarming = true
        inProcessOpensInFlight += 1
        inProcessWarmStarted = Date()
        inProcessWarmToken += 1
        let epoch = inProcessEpoch, token = inProcessWarmToken
        let resuming = sessionKept
        if inProcessSession != .open, inProcessSession != .opening, inProcessSession != .waitingForPasscode {
            inProcessSession = .opening
        }
        host.update(runner: coreState(of: runner))
        let stopped = PhoneOperationCancellation.stopCheck()
        inProcessOpens.enter()
        DispatchQueue.global(qos: .userInitiated).async { [automation, inProcessOpens] in
            defer { inProcessOpens.leave() }
            var result = InProcessWDA.openThroughGate {
                stopped() ? ["ok": false, "code": "task_stopped"] : automation.prepare()
            }
            var resumeFailure: String?
            if resuming, !stopped(), Self.shouldOpenNewSessionAfterFailedResume(result) {
                resumeFailure = "\(result["code"] ?? "unknown")"
                _ = automation.close()
                result = InProcessWDA.openThroughGate {
                    stopped() ? ["ok": false, "code": "task_stopped"] : automation.prepare()
                }
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard epoch == self.inProcessEpoch else {
                    self.log.add("runner", "an in-process open for \(why) answered after the session was closed: not taken")
                    return
                }
                let ok = (result["ok"] as? Bool) == true
                // The latest open's answer is always taken. An older one that answers late is taken
                // only when it is ready and nothing has been concluded since (the newer open is still
                // waiting, or was only told that this one was under way): it never replaces a
                // failure or a cancelled passcode that a newer open found, and its own failure never
                // undoes what a newer one is doing.
                let undecided: Bool
                switch self.inProcessSession {
                case .opening, .waitingForPasscode, .failed("open_under_way", _): undecided = true
                default: undecided = false
                }
                let accepted = token == self.inProcessWarmToken || (ok && undecided)
                if !accepted {
                    self.log.add("runner", "an older in-process open for \(why) answered late (\(ok ? "ready" : "not ready")): not taken")
                }
                self.inProcessOpensInFlight -= 1
                defer {
                    let retrying = self.retryLocalDDIOverLoopbackIfNeeded()
                    if self.sessionOn, accepted || retrying { self.host.update(runner: self.coreState(of: self.runner)) }
                }
                guard accepted else { return }
                if token == self.inProcessWarmToken { self.inProcessWarming = false }
                self.sessionKept = false
                if let resumeFailure {
                    self.log.add("runner", "the kept session could not resume (\(resumeFailure)): it was closed and a new one opened for \(why)")
                }
                let waitedForPasscode = self.inProcessPasscode
                self.endPasscodeWait(opened: ok)
                let seconds = String(format: "%.2f", result["seconds"] as? Double ?? 0)
                let warm = (result["warm_seconds"] as? Double).map { $0 > 0 ? String(format: ", first snapshot and screenshot %.2f s", $0) : "" } ?? ""
                self.log.add("runner", ok ? "in-process session ready for \(why) (generation \(result["generation"] ?? 0), \((result["reused"] as? Bool) == true ? "already open" : "opened"), \(seconds) s\(warm))"
                                          : "in-process session not ready for \(why): \(result["code"] ?? "unknown") after \(seconds) s")
                if ok {
                    self.clearLoopbackProblemIfNeeded()
                    self.automationRevision += 1
                    self.log.add("session-timing", String(format: "session_ready uptime=%.6f", ProcessInfo.processInfo.systemUptime))
                    self.automationStarted()
                    // An open session proves both, also when the launcher only found the image mounted.
                    if !self.setup.developerMode || !self.setup.uiAutomation {
                        var confirmed = self.setup
                        confirmed.developerMode = true
                        confirmed.uiAutomation = true
                        self.setup = confirmed
                    }
                }
                let detail = result["detail"] as? String ?? ""
                // iOS gives up on the passcode after a minute and says only that enabling timed out.
                // A session that was allowed and then could not read is not a missed passcode.
                let unreadable = "\(result["code"] ?? "")" == "session_unreadable"
                let passcodeMissed = !unreadable && (waitedForPasscode || detail.localizedCaseInsensitiveContains("enabling automation mode"))
                // Cancelled (or left) iOS's passcode screen: Poki does not open it again by itself.
                if !ok, passcodeMissed {
                    InProcessWDA.gate.withLock { $0.declined = true }
                    self.log.add("runner", "the passcode for automation was not entered: Poki will not ask again until it is turned on again")
                }
                self.inProcessSession = ok ? .open : passcodeMissed ? .passcodeMissed : .failed(code: "\(result["code"] ?? "unknown")", detail: detail)
                if case .failed("open_poki_first", _) = self.inProcessSession, !self.inFront, self.voice.isOn {
                    self.activity.showOpenPokiFirst()
                }
                if !ok { self.recoverAutomationLoopback() }
            }
        }
    }

    /// A kept session that does not come back is replaced. Not when the open was refused before it began, nor
    /// when the owner let iOS's passcode screen time out: that is the owner's answer, and a new session
    /// would put the same screen up again.
    private static func shouldOpenNewSessionAfterFailedResume(_ result: [String: Any]) -> Bool {
        guard result["ok"] as? Bool != true else { return false }
        if ["passcode_declined", "open_poki_first", "open_under_way"].contains("\(result["code"] ?? "")") { return false }
        return !("\(result["detail"] ?? "")".localizedCaseInsensitiveContains("enabling automation mode"))
    }

    /// A local open failed after the launcher found only the mounted image: once the loopback answers,
    /// the launcher goes the normal way, once until the loopback drops and comes back.
    private func retryLocalDDIOverLoopbackIfNeeded() -> Bool {
        guard !computerPrepared, automationPath == .inProcess, sessionOn, !runnerPaused, runner.isRunning, runner.code == "local_ddi",
              loopback.isWorking, inProcessOpensInFlight == 0, !retriedLocalDDIOnLoopback,
              !InProcessWDA.automationDeclined, case .failed(let code, _) = inProcessSession,
              code != "open_poki_first", code != "open_under_way" else { return false }
        retriedLocalDDIOnLoopback = true
        // No agent wakes the old local state before the launcher reports again.
        runner = RunnerStatus(state: "connecting")
        inProcessSession = .opening
        log.add("runner", "the local automation session did not open; trying again over the loopback")
        if launcherStartedMountedOnly {
            launchRunner(forceLoopback: true)
        } else {
            launcher.restart()
        }
        return true
    }

    /// iOS has held its "allow automation" call for a few seconds: it is asking for the passcode before
    /// it allows automation (after Poki restarts, and 8 hours after the last time). Asked as the
    /// runner path's launcher asks.
    private func beginPasscodeWait(waited: Double) {
        inProcessPasscode = true
        passcodeHint = true
        log.add("runner", String(format: "iOS has been asked to allow automation for %.1f s: asking the owner for the passcode on the Live Activity", waited))
        inProcessSession = .waitingForPasscode
        host.update(runner: coreState(of: runner))
        activity.update { $0.phase = .handoff; $0.handoff = .init(id: Self.runnerPasscodeHandoff, kind: .automationPasscode, text: nil, app: nil, since: Date()) }
    }

    private func endPasscodeWait(opened: Bool) {
        guard inProcessPasscode else { return }
        inProcessPasscode = false
        passcodeHint = false
        log.add("runner", opened ? "iOS allowed automation after asking the owner: the in-process session is open" : "the in-process session did not open while iOS asked for the passcode")
        if activity.state.handoff?.id == Self.runnerPasscodeHandoff {
            activity.update { $0.handoff = nil; $0.phase = .idle; if opened { $0.headline = "Ready for the agent" } }
        }
    }

    /// Poki came to the front: turn on again if it was on, check the loopback live, and finish a
    /// setup step the person just did in Settings.
    func becameActive() {
        if computerPrepared { InstalledApps.shared.refreshSoon() }
        let reopened = !inFront
        inFront = true
        ActivityController.refreshTopSafeAreaGeometry()
        if reopened { handoffTimer?.fireDate = Date().addingTimeInterval(2) }
        resumeRestingSession()
        // Remember a return during cleanup, even if the capture owner finishes after the return.
        if reopened {
            reopenedDuringTaskCleanup = endingTasks > 0 || returningCaptureSession != nil
        }
        if reopened || reopenedDuringTaskCleanup { restoreCaptureActivityIfReady() }
        guard signer.installFinish == .idle else { return }
        InProcessWDA.gate.withLock { $0.inFront = true }
        if activity.state.needsPokiInFront {
            activity.update { $0.phase = .idle; $0.headline = "Waiting for agent" }
        }
        cameToFront = Date()
        // A pairing file and disk image Poki Setup put in the container while Poki was running (or
        // since it last came to the front) count at once: mirrored to the Keychain off the main thread,
        // the disk image checked again, and the pairing checked as soon as the loopback answers.
        if !computerPrepared {
            SetupVault.mirrorPairingFromContainerInBackground(storage: storage)
            lookForHandedPairing()
            diskImage.notice()
        }
        scheduleHandoffTick()
        warmInProcess("Poki came to the front")
        openWhileInFront("Poki came to the front")
        closeBecausePokiOpened()
        if let requestedAt = pendingLiveActivityReturnAt {
            pendingLiveActivityReturnAt = nil
            if Date().timeIntervalSince(requestedAt) < 5 {
                returnToTargetAppFromLiveActivity()
            }
        }
        loopback.resume()
        recoverAutomationLoopback()
        presentLoopbackFailure()
        // Swiped away, ended by iOS, or Poki turned on from the background (where iOS starts none):
        // the Live Activity comes back while Poki is on, so the next thing that needs the owner pops up.
        if sessionOn, !activity.isRunning {
            activity.start(deviceName: deviceName)
            if activity.isRunning { log.add("activity", "Live Activity started again (Poki came to the front)") }
        }
        // Poki in front while an agent's step is under way: nobody opened it on purpose. A tap near the
        // top of the screen hit the expanded Dynamic Island (iOS opens the activity's app), or the agent
        // tapped the activity's own label in the tree. Logged so the phone log shows it; PokiCore sends
        // the agent back to the app it was in.
        if sessionOn, let step = stepUnderWay, Date().timeIntervalSince(step.started) < 20 {
            log.add("app", "Poki came to the front during a step (\(step.summary)): a tap hit the Live Activity")
        }
        turnOnIfWanted()
        if let step = guiding, isDone(step) { stopGuide() }
    }

    /// Turns on when Poki was on (or Poki Setup just installed it) and the pairing and disk image are there.
    private func turnOnIfWanted() {
        if computerPrepared {
            if wantsOn, !sessionOn { startSession(reconnectLocal: false) }
            return
        }
        Task {
            await identity.waitUntilLoaded()
            await tunnel.refresh()
            await diskImage.ensureChecked()
            if wantsOn, !sessionOn, pairingPath != nil, diskImage.hasFiles { startSession(reconnectLocal: false) }
        }
    }

    // MARK: Hand-off with the installer on the Mac (PokiHandoff)

    @ObservationIgnored private var lastHandoffTickAt = Date.distantPast
    @ObservationIgnored private var handoffBusy = false
    @ObservationIgnored private var cachedPhonePairing: (path: String?, value: Bool) = (nil, false)
    private static let handoffQueue = DispatchQueue(label: "nz.zheha.poki.handoff", qos: .utility)

    /// Takes a model key the installer sealed to this phone, then tells the installer how Poki is.
    /// A key that just came may be what Poki needed to turn on.
    func handoffTick() {
        lastHandoffTickAt = Date()
        if let what = PokiHandoff.takeSealedKey() {
            log.add("setup", what)
            turnOnIfWanted()
        }
        PokiHandoff.writeHello(loopbackWorking: loopback.isWorking, loopbackSay: loopback.isWorking ? nil : loopbackSentence)
    }

    private func scheduleHandoffTick() {
        guard !handoffBusy else { return }
        handoffBusy = true
        lastHandoffTickAt = Date()
        let loopbackWorking = loopback.isWorking
        let loopbackSay = loopbackWorking ? nil : loopbackSentence
        Self.handoffQueue.async { [weak self] in
            let what = PokiHandoff.takeSealedKey()
            PokiHandoff.writeHello(loopbackWorking: loopbackWorking, loopbackSay: loopbackSay)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.handoffBusy = false
                if let what {
                    self.log.add("setup", what)
                    self.turnOnIfWanted()
                }
            }
        }
    }

    /// The one thing to do for the local connection, for the person, as the installer says it.
    var loopbackSentence: String {
        if computerPrepared { return Self.preparationNeeded }
        if tunnel.available { return "In Poki, open Setup > Connect to this iPhone and turn on Poki's own connection." }
        guard let app = ProxyApps.all.first(where: \.isInstalled) else {
            return "Install the free LocalDevVPN from the App Store and tap Connect in it. Another VPN app that can reach 10.7.0.1 also works, such as Karing, Surge, Loon or Shadowrocket: in Poki, open Setup > Connect to this iPhone and follow the line for it."
        }
        switch app.install {
        case .url: return "In Poki, open Setup > Connect to this iPhone > \(app.name), tap Install, then confirm in \(app.name)."
        case .toggle(let setting): return "In \(app.name), set \(setting), and keep \(app.name) connected."
        case .snippet: return "In Poki, open Setup > Connect to this iPhone > \(app.name) and add the lines it shows to \(app.name)."
        case .appStore: return "In \(app.name), tap Connect, and keep \(app.name) connected."
        }
    }

    /// The agent runner and Screen History need to hear when the local connection changes.
    func wentToBackground() {
        inFront = false
        handoffTimer?.fireDate = .distantFuture
        reopenedDuringTaskCleanup = false
        cancelLiveActivityReturn()
        InProcessWDA.gate.withLock { $0.inFront = false }
        // The idle time counts from here: Poki in front was not idle (it stands by only away from it).
        if sessionOn { lastAgentActivity = max(lastAgentActivity, Date()) }
        !computerPrepared && ((sessionOn && !resting) || HistoryCapture.isEnabled) ? loopback.resume(every: 6) : loopback.pause()
        if pairingUnderWay { log.add("pairing", "Poki in the background while pairing; keep-alive \(pairingKeepAlive.isOn ? "playing" : "off")") }
    }
    private var inFront = true
    private var cameToFront = Date()

    /// Poki is being closed: end the runner now (the launcher kills its process) instead of leaving
    /// iOS's automation banner up for half a minute. iOS gives a few seconds for this.
    private func appWillTerminate() {
        // The Live Activity goes with the app; the pause below gives its end time to reach iOS.
        ActivityController.endAll(priority: .userInitiated)
        guard sessionOn else { Thread.sleep(forTimeInterval: 0.5); return }
        log.add("app", "Poki is closing: ending the runner")
        if automationPath == .inProcess { _ = automation.close() }
        launcher.stop()
        Thread.sleep(forTimeInterval: 2.5)
    }

    var deviceName: String { UIDevice.current.name }

    /// `-pokiSample B` (YES is B), `C` or `PIN`: the home screen states of ESP-139 board 01 with sample
    /// steps and an approval, only for the build's screenshots. Nothing is started: B and D look like a
    /// session at work, C like one standing by (the loopback check stays live, so a simulator shows it
    /// off). A sample relay address (not saved) and, on a simulator, two agents are added when there are none.
    private func loadSample() {
        let scene = storage.defaults.string(forKey: "pokiSample")?.uppercased() ?? "B"
        // PIN: setup's pairing page with a sample code, as if Settings had asked for one.
        if scene == "PIN" { pairing = .pin("482913"); return }
        let now = Date()
        let messages = AppLocalization.text(LocalizedStringResource("Messages"))
        // The sample relay is not saved. Sample agents go into the keychain, so only a simulator gets them.
        if relayAddress == nil { relayAddress = RelayAddress("https://your-relay.example") }
        #if targetEnvironment(simulator)
        if identity.secrets.isEmpty {
            _ = addConnector(name: "")
            _ = addConnector(name: "")
        }
        #endif
        Thumbnail.previewImage = ActivityPreview.sampleScreen()
        AppIconFile.preview = { AppIconStore.shared.icon($0) }
        sessionOn = true
        relayStatus = .ready
        currentApp = messages
        if scene == "C" {
            runnerPaused = true
            runner = RunnerStatus(state: "standby", detail: "It starts when an agent asks.")
            recentSteps = (0..<12).map { i in
                RecentStep(text: AppLocalization.text(LocalizedStringResource("Tap “Send”")), app: messages, at: now.addingTimeInterval(Double(i - 11) * 84 / 11 - 300))
            }
            return
        }
        runner = RunnerStatus(state: "running")
        recentSteps = [
            RecentStep(text: AppLocalization.text(LocalizedStringResource("Open Messages")), app: AppLocalization.text(LocalizedStringResource("Home Screen")), at: now.addingTimeInterval(-70)),
            RecentStep(text: AppLocalization.text(LocalizedStringResource("Tap the chat with Mom")), app: messages, at: now.addingTimeInterval(-52)),
            RecentStep(text: AppLocalization.text(LocalizedStringResource("Type “On my way”")), app: messages, at: now.addingTimeInterval(-41)),
            RecentStep(text: "Tap at 212, 640", app: messages, failure: "failed: nothing changed", at: now.addingTimeInterval(-30)),
        ]
        activityText = AppLocalization.text(LocalizedStringResource("Tap “Send”"))
        approvals = [PendingApproval(id: "sample", app: messages, summary: AppLocalization.text(LocalizedStringResource("Send “On my way” to Mom")),
                                     reason: "sending a message (\"send\")", expires: now.addingTimeInterval(25))]
    }

    // MARK: Session

    func chooseConnection(_ method: SetupState.Loopback) {
        guard !computerPrepared else { return }
        guard !connectionInUse, !tunnel.busy else { return }
        if method == .proxy { tunnel.disconnect() }
        setup.loopback = method
        setup.proxyApp = nil
        clearLoopbackProblemIfNeeded()
        loopback.check()
    }

    /// A sign-in from a client outside the relay's known list, waiting for the owner (an alert in the
    /// app and a notification). The relay gives up after 90 s, and so does this.
    struct ConnectionAsk: Identifiable {
        let id = UUID()
        let client: String
        let callback: String
        let connector: String
    }
    private(set) var connectionAsk: ConnectionAsk?
    private var connectionAnswer: CheckedContinuation<Bool, Never>?

    func askToConnect(client: String, callback: String, connector: String) async -> Bool {
        answerConnection(false) // one at a time: an older ask is declined
        let name = identity.secrets.first { $0.hash == connector }?.name ?? AppLocalization.text(LocalizedStringResource("a connector"))
        let ask = ConnectionAsk(client: client, callback: callback, connector: name)
        log.add("relay", "\(client) at \(callback) asks to sign in through \(name): waiting for the owner")
        ConnectionNotice.post(ask)
        let ok = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            connectionAsk = ask
            connectionAnswer = c
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(88))
                if self?.connectionAsk?.id == ask.id { self?.answerConnection(false) }
            }
        }
        log.add("relay", ok ? "the owner allowed \(client) at \(callback)" : "\(client) at \(callback) was not allowed")
        return ok
    }

    func answerConnection(_ ok: Bool) {
        guard let answer = connectionAnswer else { return }
        connectionAnswer = nil
        if let ask = connectionAsk { ConnectionNotice.clear(ask) }
        connectionAsk = nil
        answer.resume(returning: ok)
    }

    private var pairingCheck: Task<Bool, Never>?

    /// Asks the phone's own services, over the loopback, whether they still take this pairing file:
    /// the same handshake the runner makes, a second or two, so a refused pairing shows on Setup and
    /// the home page before an agent or a chat needs the phone. true when it was accepted (or could
    /// not be checked now: the loopback is down, or the simulator).
    /// A lockdown pairing record (from a computer: HostID, certificates), not an RPPairing file.
    static func isLockdownRecord(_ path: String) -> Bool {
        pairingRecord(at: path)?["HostID"] != nil
    }

    private static func pairingRecord(at path: String) -> [String: Any]? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }

    /// The way to the phone's developer services when a check or the runner fails, for the log:
    /// whether Wi-Fi is up and which loopback carries it.
    private var networkNote: String {
        "loopback \(setup.loopback.rawValue), local VPN \(tunnel.state), Wi-Fi \(loopback.onWiFi ? "on" : "off")\(loopback.cellularOnly ? ", cellular only" : ""), path \(loopback.pathSummary)"
    }

    @discardableResult
    func verifyPairing(force: Bool = false) async -> Bool {
        guard !computerPrepared else { return false }
        if Self.onSimulator {
            if loopback.isWorking { servicesSilent = false }
            return true
        }
        guard let path = pairingPath, loopback.isWorking else { return true }
        if !force, pairingTrouble == nil, !servicesSilent, let at = pairingVerifiedAt, Date().timeIntervalSince(at) < 600 { return true }
        if let pairingCheck { return await pairingCheck.value }
        let task = Task { @MainActor [weak self] () -> Bool in
            guard let self else { return true }
            defer { if !Task.isCancelled { self.pairingCheck = nil } }
            do {
                _ = try await SignerBridge.call(["op": "udid", "device_address": "10.7.0.1", "pairing_file": path, "host_name": "Poki"])
                guard !Task.isCancelled else { return true }
                if self.pairingTrouble != nil { self.log.add("pairing", "check: accepted again") }
                self.pairingTrouble = nil
                self.servicesSilent = false
                self.pairingVerifiedAt = Date()
                // The phone answers over the loopback: the installed apps' names and icons can be read.
                InstalledApps.shared.refreshSoon()
                return true
            } catch {
                guard !Task.isCancelled else { return true }
                let text = error.localizedDescription
                let code = (error as? SignerError)?.code
                if code == "pairing" {
                    if self.pairingTrouble == nil { self.log.add("pairing", "check: refused: \(text)") }
                    self.pairingTrouble = text.replacingOccurrences(of: " Pair again in Poki's setup.", with: "")
                    return false
                }
                // iOS 27 and later take only a pairing made on the phone over the loopback: a lockdown
                // record from a computer (Poki Setup) fails its TLS session here every time.
                if SetupStep.onDevicePairing, text.contains("device socket io failed"), Self.isLockdownRecord(path) {
                    if self.pairingTrouble == nil { self.log.add("pairing", "check: the computer's pairing file does not open the loopback on this iOS; pair on this iPhone") }
                    self.pairingTrouble = AppLocalization.text(LocalizedStringResource("the pairing file from a computer does not work over the loopback on this iOS version. Pair this iPhone here once; the pairing stays."))
                    return false
                }
                self.log.add("pairing", "check could not finish: \(text) [\(self.networkNote)]")
                if code == "handshake" { self.servicesSilent = true }
                return true
            }
        }
        pairingCheck = task
        return await task.value
    }

    #if DEBUG
    private(set) var teaching = false

    func claimTeachingSession() -> Bool {
        #if POKI_LEARNING_LAB
        guard localHistory == nil else { return false }
        #endif
        guard computerPrepared, !teaching, !sessionOn, !sessionStarting, automationPath == .inProcess,
              !inProcessWarming, inProcessSession == .idle, !passcodeConfirmationPending,
              Self.onSimulator || imageMounted() else { return false }
        teaching = true
        return true
    }

    func releaseTeachingSession() { teaching = false }
    #endif

    #if DEBUG && POKI_LEARNING_LAB
    @ObservationIgnored private weak var localHistory: LocalHistory?
    private var closeAfterHistory = false
    private var phoneBusy: Bool {
        chatTaskActive || stepUnderWay != nil || !outsideAgentsAtWork.isEmpty || endingTasks > 0 ||
            !approvals.isEmpty || handoffText != nil || (sessionOn && !runnerPaused) || inProcessSession != .idle
    }

    func registerHistory(_ history: LocalHistory) -> Bool {
        guard computerPrepared, !teaching, localHistory == nil, !sessionStarting, !phoneBusy,
              automationPath == .inProcess, !inProcessWarming, inProcessSession == .idle,
              !passcodeConfirmationPending, Self.onSimulator || imageMounted() else { return false }
        localHistory = history
        return true
    }

    func unregisterHistory(_ history: LocalHistory) {
        guard localHistory === history else { return }
        localHistory = nil
        closeAfterHistory = inProcessSession == .idle
        historyTaskChanged()
    }
    #endif

    private func historyTaskChanged() {
        #if DEBUG && POKI_LEARNING_LAB
        localHistory?.taskChanged(busy: phoneBusy)
        if inProcessSession != .idle { closeAfterHistory = false }
        if closeAfterHistory, !phoneBusy {
            closeAfterHistory = false
            closeInProcess("Screen History stopped")
        }
        #endif
    }

    func startSession(reconnectLocal: Bool = true) {
        #if DEBUG
        guard !teaching else {
            problem = AppLocalization.text("Finish the current lesson before starting a phone task.")
            return
        }
        #endif
        guard !sessionOn, !sessionStarting else { return }
        guard !passcodeConfirmationPending else {
            problem = AppLocalization.text("Confirm automation on this iPhone to continue.")
            return
        }
        if computerPrepared {
            InProcessWDA.gate.withLock { $0.declined = false }
            beginSession()
            return
        }
        diskImage.refreshAvailability()
        // Turning on is the owner asking for automation again, after a cancelled passcode screen too.
        InProcessWDA.gate.withLock { $0.declined = false }
        // The first automation after a restart (or ever) brings up iOS's own passcode screen. With
        // Poki in front, the owner is told first that it is expected and that Poki cannot see it.
        // Start asks for everything at once: the note now, and on Continue the session's first open
        // (warmInProcess, as soon as the launcher is ready), which brings up iOS's passcode screen.
        if automationPath == .runner, passcodeExpected, passcodeHeadsUpSeen != BootClock.current, inFront, !Self.onSimulator {
            passcodeHeadsUpReconnect = reconnectLocal
            passcodeConfirmationPending = true
            passcodeHeadsUp = true
            log.add("runner", "no automation since this iPhone restarted: requested notice that iOS will ask for the passcode")
            return
        }
        if setup.loopback == .none {
            if loopback.isWorking {
                setup.loopback = .proxy
            } else {
                problem = "Choose and enable a local connection first (Setup)."
                return
            }
        }
        if builtInShouldYieldToExternal {
            setup.loopback = .proxy
        }
        if setup.loopback == .builtIn, !tunnel.connected, !loopback.isWorking {
            guard reconnectLocal else {
                problem = "The local connection is off. Turn Poki on to reconnect, or choose an external connection in Setup."
                return
            }
            sessionStarting = true
            sessionStartTask = Task {
                defer { sessionStarting = false; sessionStartTask = nil }
                do {
                    try await tunnel.connect()
                    try Task.checkCancellation()
                    loopback.check()
                    if !(await verifyPairing()) {
                        problem = "The phone refused the pairing (\(pairingTrouble ?? "")). Pair again in Setup."
                        return
                    }
                    guard await ensureDiskImageForSession(), !Task.isCancelled else { return }
                    beginSession()
                } catch is CancellationError { }
                catch { problem = error.localizedDescription }
            }
        } else if loopback.isWorking, !Self.onSimulator, pairingPath != nil {
            // Check the pairing first, so a refused one stops here with its fix instead of failing
            // under the first agent's call.
            sessionStarting = true
            sessionStartTask = Task {
                defer { sessionStarting = false; sessionStartTask = nil }
                guard await verifyPairing(), !Task.isCancelled else {
                    if !Task.isCancelled {
                        problem = pairingTrouble.map { "The phone refused the pairing (\($0)). Pair again in Setup." }
                            ?? AppLocalization.text("Check pairing in Setup and try again.")
                    }
                    return
                }
                guard await ensureDiskImageForSession(), !Task.isCancelled else { return }
                beginSession()
            }
        } else if requiresDiskImageCheck {
            guard checkSessionStartPreconditions() != nil else { return }
            sessionStarting = true
            sessionStartTask = Task {
                defer { sessionStarting = false; sessionStartTask = nil }
                guard await ensureDiskImageForSession(), !Task.isCancelled else { return }
                beginSession()
            }
        } else { beginSession() }
    }

    private func checkSessionStartPreconditions() -> (pairing: String?, relay: RelayAddress?)? {
        guard !sessionOn else { return nil }
        problem = nil
        if computerPrepared { return (nil, activeRelay) }
        #if targetEnvironment(simulator)
        // A simulator has no pairing, disk image or launcher: the runner is WebDriverAgent started on
        // the Mac (see `launchRunner`).
        let pairing = pairingPath ?? ""
        #else
        guard let pairing = pairingPath else { problem = "Pair this iPhone first (Setup)."; return nil }
        #endif
        // The chat's own model loop needs no relay; agents on a computer do.
        let relay = activeRelay
        guard relay != nil || ModelKeys.hasUsableKey(in: storage) else { problem = Self.noRelay; return nil }
        return (pairing, relay)
    }

    private func ensureDiskImageForSession() async -> Bool {
        if !requiresDiskImageCheck { return true }
        let verified: Bool
        if diskImage.isChecking || !diskImage.hasFiles {
            await diskImage.ensureChecked()
            verified = diskImage.hasFiles
        } else {
            verified = await diskImage.recheckInBackground()
        }
        guard !Task.isCancelled else { return false }
        if !verified {
            problem = "The developer disk image is not downloaded yet (Setup > Pair). It is needed once."
            Task { await diskImage.download() }
            return false
        }
        return true
    }

    private func beginSession() {
        guard let (pairing, relay) = checkSessionStartPreconditions() else { return }
        log.add("session", "turned on")
        startSessionServices()
        ApprovalNotice.requestPermission()
        stopGuide()
        activity.start(deviceName: deviceName)
        log.add("activity", activity.isRunning ? "Live Activity started" : "Live Activity not running: \(activity.lastError ?? "unknown reason")")
        sessionOn = true
        wantsOn = true
        launcherConfig = computerPrepared ? .mountedOnly(marker: Self.ddiMarker) :
            LauncherConfig(pairing_file: pairing, ddi_dir: AppFiles.ddiDirectory.path, in_process: automationPath == .inProcess, ddi_marker: Self.ddiMarker)
        lastAgentActivity = Date()
        // Away from Poki the runner (and with it iOS's automation banner) starts only when an agent asks.
        standBy(reason: nil)
        if pendingFastVoiceWake, !probeDriven {
            pendingFastVoiceWake = false
            pendingPrepareForTask = false
            warmUpForFastVoice()
        } else if pendingPrepareForTask, automationPath == .inProcess, runnerPaused, !probeDriven {
            pendingPrepareForTask = false
            runnerPaused = false
            host.setPaused(false)
            launchRunner()
        }
        if let relay {
            if identity.isLoaded {
                core.start(relay: relay)
            } else {
                Task { [weak self] in
                    guard let self else { return }
                    await self.identity.waitUntilLoaded()
                    guard self.sessionOn, let currentRelay = self.activeRelay else { return }
                    self.core.start(relay: currentRelay)
                }
            }
        }
        openWhileInFront("turned on with Poki in front")
    }

    private func startSessionServices() {
        resting = false
        if !inFront { loopback.resume(every: 6) }
        background.start()
        localListener?.start(name: deviceName)
        idleTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in Task { @MainActor in self?.checkIdle() } }
        idleTimer?.tolerance = 1
    }

    private func resumeRestingSession() {
        guard sessionOn, resting else { return }
        lastAgentActivity = Date()
        startSessionServices()
    }

    private func restIfUnused(now: Date) {
        guard sessionOn, !inFront, !resting, runnerPaused, now.timeIntervalSince(lastAgentActivity) >= 10,
              activeRelay == nil, LocalComputers.trusted.isEmpty, connectionAsk == nil, !pairingUnderWay,
              !background.historyHold, computerPrepared || !HistoryCapture.isEnabled, inProcessOpensInFlight == 0, !inProcessWarming,
              !chatTaskActive, !(AskPoki.app === self && AskPoki.chat?.running == true), !voice.isOn,
              stepUnderWay == nil, outsideAgentsAtWork.isEmpty, endingTasks == 0, !preparingCellularImage,
              approvals.isEmpty, checking.isEmpty, !core.hasPendingDecision, handoffText == nil,
              activity.state.question == nil, !inProcessPasscode, !passcodeConfirmationPending else { return }
        resting = true
        idleTimer?.invalidate()
        idleTimer = nil
        localListener?.stop()
        background.stop()
        loopback.pause()
        BackgroundRefresh.cancel()
    }

    /// The separate Runner path keeps its existing foreground startup behavior.
    private func openWhileInFront(_ why: String) {
        guard automationPath == .runner, sessionOn, runnerPaused, !ownerPaused, inFront, UIApplication.shared.applicationState == .active, !Self.onSimulator,
              !InProcessWDA.automationDeclined else { return }
        wakeRunner(asked: why)
    }

    /// Turned on again after a session of this launch was closed: Poki starts over as a new process
    /// (the only way to a session that reads the screen) and comes back on by itself. A notice reopens
    /// it; `wantsOn` turns it on when it does.
    /// Off by hand, in-process: Poki leaves for the Home Screen and exits, so the next turn-on is a
    /// fresh launch whose session can read the screen; the notice brings the owner back.
    private func exitAfterStop() {
        guard !Self.onSimulator, !sessionOn, !exitingAfterStop else { return }
        exitingAfterStop = true
        log.add("session", "turned off: Poki exits, and opening it again starts the next task")
        let content = UNMutableNotificationContent()
        content.title = AppLocalization.text(LocalizedStringResource("Open Poki Again to Start Another Task"))
        content.body = AppLocalization.text(LocalizedStringResource("Poki closed after you stopped it. Open it to turn it on again."))
        content.interruptionLevel = .timeSensitive
        content.userInfo = ["poki_link": "poki://chat"]
        content.sound = .default
        // Shown at once (the delegate shows banners while Poki is open too); Poki leaves only after
        // iOS has taken the notification, so an exit cannot drop it.
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "nz.zheha.poki.stopped", content: content, trigger: nil)) { error in
            Task { @MainActor [weak self] in
                self?.log.add("session", error.map { "the reopen notice was not posted: \($0.localizedDescription)" } ?? "reopen notice posted")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    UIApplication.shared.perform(NSSelectorFromString("suspend"))
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { exit(0) }
                }
            }
        }
    }
    private var exitingAfterStop = false

    /// The note before Poki exits to turn on again (Continue exits).
    var relaunchNotice = false
    func continueRelaunch() {
        relaunchNotice = false
        relaunchForFreshSession()
    }

    private func relaunchForFreshSession() {
        log.add("session", "turning on after the automation session was closed: Poki restarts so agents can see the screen")
        wantsOn = true
        let content = UNMutableNotificationContent()
        content.title = AppLocalization.text(LocalizedStringResource("Tap to Open Poki"))
        content.body = AppLocalization.text(LocalizedStringResource("Poki restarted so agents can see the screen again. It turns on when it opens."))
        content.interruptionLevel = .timeSensitive
        content.userInfo = ["poki_link": "poki://chat"]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "nz.zheha.poki.relaunch", content: content,
                                                                      trigger: UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            UIApplication.shared.perform(NSSelectorFromString("suspend"))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { exit(0) }
        }
    }

    /// The update is accepted by iOS. Keep the loopback and wantsOn for the replacement app.
    func windDownForUpdate() async {
        sessionStartTask?.cancel()
        pendingPrepareForTask = false
        pendingFastVoiceWake = false
        launcherStartedMountedOnly = false
        idleTimer?.invalidate(); idleTimer = nil
        sessionOn = false
        background.stop()
        voice.stop()
        pairer.cancel()
        pairingKeepAlive.stop()
        background.releasePairing()
        if automationPath == .inProcess {
            await withCheckedContinuation { continuation in
                closeInProcess("the update") { continuation.resume() }
            }
        } else if !Self.onSimulator {
            await RunnerProbe.shutdown()
        }
        core.stop()
        launcher.stop()
        await activity.end(dismissalPolicy: .immediate)?.value
        AttentionNotice.clear()
        log.add("signing", "update runtime stopped")
    }

    private func invalidateAutomation() {
        host.invalidateAutomation()
        autoUnlock.cancelAttempt()
        if case .closing(reopen: true) = inProcessSession {
            inProcessSession = .closing(reopen: false)
        }
    }

    func stopSession() {
        #if DEBUG && POKI_LEARNING_LAB
        localHistory?.stop()
        #endif
        invalidateAutomation()
        let awaitingAuthorization = passcodeConfirmationPending || inProcessPasscode || runner.code == "passcode"
        cancelPasscodeHeadsUp()
        reopenedDuringTaskCleanup = false
        returningCaptureSession = nil
        activity.resetCaptureVisibility()
        sessionStartTask?.cancel()
        pendingPrepareForTask = false
        pendingFastVoiceWake = false
        launcherStartedMountedOnly = false
        preparingCellularImage = false
        wantsOn = false
        if AskPoki.app === self, let chat = AskPoki.chat, chat.isRunningInSplitView { chat.stop(endingAutomation: false) }
        // Screen History reads over the local connection whether or not Poki is on: while it is on,
        // the connection and its checks stay.
        let historyReads = HistoryCapture.isEnabled
        guard sessionOn else {
            if !computerPrepared, setup.loopback == .builtIn, !historyReads { tunnel.disconnect() }
            return
        }
        if !inFront, !historyReads { loopback.pause() }
        log.add("session", automationPath == .inProcess ? "turned off: closing the in-process session" : "turned off: ending the runner")
        // The session closes and Poki stays: the next turn-on opens a new one in this same launch.
        if automationPath == .inProcess { closeInProcess("turned off") }
        for approval in approvals { ApprovalNotice.clear(approval.id) }
        core.stop()
        localListener?.stop()
        launcher.stop()
        if !computerPrepared, setup.loopback == .builtIn, !historyReads { tunnel.disconnect() }
        if automationPath == .runner {
            if !Self.onSimulator { Task { await RunnerProbe.shutdown() } }
            confirmRunnerEnded()
        }
        idleTimer?.invalidate(); idleTimer = nil
        runnerPaused = false; host.setPaused(false)
        ownerPaused = false
        background.stop()
        activity.end()
        sessionOn = false
        if awaitingAuthorization { host.update(runner: .failed("Poki was turned off", fix: nil)) }
        chatTaskActive = false
        endLiveActivityTaskGeneration()
        stepUnderWay = nil
        runner = .idle
        relayStatus = .off
        activityText = "Idle"
    }

    func restartRunner() {
        if computerPrepared, runner.code == "ddi_not_mounted" {
            guard sessionOn, imageMounted() else { return }
            standBy(reason: nil)
            return
        }
        launcher.restart()
    }

    #if targetEnvironment(simulator)
    static let onSimulator = true
    #else
    static let onSimulator = false
    #endif

    /// Uses mounted-only startup when the developer disk image is already mounted in-process so the
    /// launcher does not block for seconds dialing 10.7.0.1 before falling back to `local_ddi`.
    nonisolated static func launcherConfigForLaunch(
        _ base: LauncherConfig,
        automationPath: AutomationPath,
        imageMounted: Bool,
        preparingCellularImage: Bool,
        forceLoopback: Bool
    ) -> LauncherConfig {
        var resolved = base
        if automationPath == .inProcess, imageMounted, !preparingCellularImage, !forceLoopback {
            resolved.mounted_only = true
        } else {
            resolved.mounted_only = nil
        }
        return resolved
    }

    private func launchRunner(forceLoopback: Bool = false) {
        #if targetEnvironment(simulator)
        // On a simulator, WebDriverAgent runs from Xcode on the Mac (`xcodebuild test` of
        // WebDriverAgentRunner, as in .github/workflows/ios-core.yml) and answers on 127.0.0.1:8100.
        if !computerPrepared {
            Task { [weak self] in
                let up = await RunnerProbe.answers()
                self?.runnerChanged(up ? RunnerStatus(state: "running") :
                    RunnerStatus(state: "failed", detail: "WebDriverAgent is not answering on 127.0.0.1:8100", fix: "Start WebDriverAgentRunner on this simulator from Xcode"))
            }
            return
        }
        #endif
        guard let launcherConfig else { return }
        let config = computerPrepared ? launcherConfig : Self.launcherConfigForLaunch(
            launcherConfig,
            automationPath: automationPath,
            imageMounted: imageMounted(),
            preparingCellularImage: preparingCellularImage,
            forceLoopback: forceLoopback
        )
        launcherStartedMountedOnly = config.mounted_only == true
        if !launcherStartedMountedOnly {
            recoverAutomationLoopback()
        }
        do {
            try launcher.start(config: config) { [weak self] status in Task { @MainActor in self?.runnerChanged(status) } }
        } catch { runnerChanged(RunnerStatus(state: "failed", detail: "\(error)")) }
    }

    /// Stops the runner, and with it iOS's automation banner, while the relay stays connected; the
    /// next agent request starts it again. From the Stop runner button, the Live Activity, or idle.
    static let liveActivityStop = "Stopped from the Live Activity"
    static let liveActivityEnd = "Ended from the Live Activity"

    private func isApprovalTapEcho(_ reason: String) -> Bool {
        guard reason == Self.liveActivityStop, let answered = lastApprovalAnswered else { return false }
        return Date().timeIntervalSince(answered) < 4
    }

    /// A repeated voice shortcut ends only the talk. The Live Activity can also stop other work.
    func stopTalkByOwner() {
        guard voice.isOn else { return }
        talkStoppedByOwner = true
        let startedAt = voice.activeFastVoiceStart
        voice.stop()
        if let startedAt { core.discardVoiceOrigin(startedAt: startedAt) }
    }

    /// The owner's Stop from outside Poki: Stop or End on the Live Activity.
    /// The talk, the chat's task, a waiting approval and the agent's steps all stop at once, and the
    /// Live Activity shows Stopped. End with nothing under way only ends the talk: the automation
    /// then closes as after a task (`closeAfterTalk`), so on iOS 18–26 the next talk needs no passcode.
    /// While Poki is on, its Live Activity stays (as when a talk ends, `TalkActivity`): an outside agent
    /// can start again from the background, where iOS starts no Live Activity, and its steps and Stop
    /// must show there.
    func stopFromOutside(_ reason: String) {
        if voice.isFastVoiceActive, reason == Self.liveActivityEnd || reason == Self.liveActivityStop {
            stopTalkByOwner()
            return
        }
        let chat = AskPoki.app === self ? AskPoki.chat : nil
        // A Split View task stops at once, even right after an approval (as in `pauseRunner`).
        if chat?.isRunningInSplitView != true, isApprovalTapEcho(reason) {
            log.add("runner", "a Stop from the Live Activity right after an approval was ignored")
            return
        }
        let busy = chat?.running == true || stepUnderWay != nil || !approvals.isEmpty
        stopTalkByOwner()
        guard busy || reason == Self.liveActivityStop else {
            log.add("session", "\(reason): the talk ends")
            return
        }
        log.add("session", "\(reason): the talk and the task stop")
        endLiveActivityTaskGeneration()
        if let chat, chat.running { chat.stop(endingAutomation: false) }
        else { activity.stopRun() }
        for approval in approvals { resolve(approval, approved: false) }
        pauseRunner(reason: reason, fromOutside: true)
        if !sessionOn, activity.state.phase != .stopped { activity.end() }
    }

    /// `fromOutside`: `stopFromOutside` has stopped the chat's task, checked the Stop is no echo of an
    /// approval's tap, and refused the approvals that wait, which end a moment later.
    func pauseRunner(reason: String = "Stopped", byOwner: Bool = true, fromOutside: Bool = false) {
        let splitChat = byOwner && !fromOutside && AskPoki.app === self && AskPoki.chat?.isRunningInSplitView == true ? AskPoki.chat : nil
        splitChat?.stop(endingAutomation: false)
        guard sessionOn, !runnerPaused || byOwner else { return }
        // Allow on the Live Activity is followed by its layout changing under the finger: a Stop
        // that lands within a few seconds of an answered approval is that same tap (build 144: an
        // Allow, then "Stopped from the Live Activity" 0.7 s after the approval ended). A running
        // Split View task still needs an immediate Stop, including during and just after approval.
        if splitChat == nil, !fromOutside, isApprovalTapEcho(reason) {
            log.add("runner", "a Stop from the Live Activity right after an approval was ignored")
            return
        }
        guard approvals.isEmpty || splitChat != nil || fromOutside else { return }
        if case .external(let session) = activity.captureOwner { externalCaptureTaskEnded(session) }
        if byOwner {
            invalidateAutomation()
            activity.stopRun()
        }
        ownerPaused = byOwner
        if runnerPaused {
            if automationPath == .inProcess { closeInProcess("stopped by the owner") }
            return
        }
        if automationPath == .inProcess {
            let awaitingAuthorization = passcodeConfirmationPending || inProcessPasscode
            if awaitingAuthorization { cancelPasscodeHeadsUp() }
            Task { [core] in _ = await core.finishTask(switching: false) }
            // The owner's own Stop ends the session; standing by on its own keeps it where the policy says so.
            closeInProcess("standing by", keepingSession: !byOwner && idleSessionPolicy == .pauseAutomation)
            standBy(reason: reason)
            if awaitingAuthorization {
                host.update(runner: .failed("Poki was stopped while waiting for automation authorization", fix: nil))
            }
            return
        }
        log.add("runner", "stopping: \(reason)")
        // The task ends with the runner; a client ending its session later sends nothing to it.
        Task { [core] in _ = await core.finishTask(switching: false) }
        // The runner is asked to shut itself down (it ends its test and exits) and the launcher's
        // session is closed; the launcher also ends the process through the developer services.
        if !Self.onSimulator { Task { await RunnerProbe.shutdown() } }
        let awaitingAuthorization = runner.code == "passcode"
        launcher.stop()
        standBy(reason: reason)
        if awaitingAuthorization {
            host.update(runner: .failed("Poki was stopped while waiting for automation authorization", fix: nil))
        }
        confirmRunnerEnded()
    }

    /// After a stop, watches the runner until it really ends (and with it the automation banner):
    /// once a second for 30 s. The log says how long it took. If it is still there after 10 s, the
    /// home screen says so, and the notice goes away by itself the moment the runner is gone.
    func confirmRunnerEnded() {
        // A simulator's runner belongs to Xcode on the Mac and stays up.
        guard !Self.onSimulator else { return }
        endCheck += 1
        let check = endCheck
        Task { [weak self] in
            for second in 1...30 {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.endCheck == check else { return }
                // An agent asked for the runner again in the meantime: nothing to watch.
                if self.sessionOn, !self.runnerPaused { self.clearStuckNotice(); return }
                if !(await RunnerProbe.answers()) {
                    self.log.add("runner", "ended \(second) s after Stop")
                    self.clearStuckNotice()
                    return
                }
                // Still up: the shutdown may have queued behind a long read in the runner, or the
                // developer connection the launcher kills through was gone. Ask again.
                if second == 4 || second == 12 || second == 20 {
                    self.log.add("runner", "still answering \(second) s after Stop: asking again")
                    await RunnerProbe.shutdown()
                    self.launcher.stop()
                }
                if second == 10 {
                    self.log.add("runner", "still answering 10 s after Stop")
                    self.problem = Self.stuckNotice
                }
            }
            guard let self, self.endCheck == check else { return }
            self.log.add("runner", "still answering 30 s after Stop")
        }
    }

    private static let stuckNotice = "Poki Runner is still running after Stop. Swipe it away in the app switcher; the banner goes with it."
    private func clearStuckNotice() { if problem == Self.stuckNotice { problem = nil } }

    func pauseByOwner() {
        guard sessionOn else { return }
        if runnerPaused {
            invalidateAutomation()
            ownerPaused = true
            if automationPath == .inProcess { closeInProcess("stopped by the owner") }
        } else { pauseRunner() }
    }

    /// The runner is off and starts on the next agent request.
    private func standBy(reason: String?, keepingDone: Bool = false) {
        preparingCellularImage = false
        runnerPaused = true
        endLiveActivityTaskGeneration()
        runner = RunnerStatus(state: "standby", detail: reason.map { "\($0). It starts again when an agent asks." } ?? "It starts when an agent asks.")
        host.update(runner: .starting(automationPath == .inProcess ? "opening the automation session" : "starting the runner"))
        host.setPaused(true)
        activityText = "Idle"
        activity.update { state in
            state.runnerPaused = true
            if state.phase == .stopped { return }
            // A task that just ended keeps its finished Live Activity, and one waiting on the owner
            // keeps what it asks.
            if keepingDone, state.phase == .done || state.handoff != nil || state.approval != nil || state.needsPokiInFront { return }
            state.phase = .idle; state.headline = "Runner asleep"; state.since = nil
        }
    }

    /// A task ended (the chat's turn, or an agent ended its session): the automation session, and
    /// with it iOS's banner, closes at once rather than after the idle time. The next phone step
    /// opens a new one. Not while another task, an approval or a hand-off still needs the session.
    /// Poki opened in front of the owner while a session is open (the task came back to ask them
    /// something, it ended here, or they opened Poki themselves): automation stops at once, as nothing
    /// is done in Poki. Not during a step (a tap that landed on the Live Activity brings Poki forward,
    /// and the core takes the agent back), nor while a session is still opening (iOS's own passcode
    /// screen hands the front back to Poki). The next phone step opens a new session.
    /// Task endings whose return to the app the task began in is still under way: that return needs
    /// the session, so Poki coming forward because of it does not close the session under it.
    private var endingTasks = 0 {
        didSet {
            historyTaskChanged()
            if reopenedDuringTaskCleanup { restoreCaptureActivityIfReady() }
        }
    }
    private var reopenedDuringTaskCleanup = false
    private var returningCaptureSession: String?

    private func restoreCaptureActivityIfReady() {
        guard inFront, signer.installFinish == .idle, endingTasks == 0, returningCaptureSession == nil,
              activity.reopenedAfterBackground() else { return }
        reopenedDuringTaskCleanup = false
        if sessionOn { activity.start(deviceName: deviceName) }
    }
    private var pendingLiveActivityReturnAt: Date?
    private(set) var liveActivityReturnTask: Task<Void, Never>?
    private var liveActivityReturnID: UUID?
    private var liveActivityTaskGeneration = 0

    private var canReturnFromLiveActivity: Bool {
        sessionOn && !runnerPaused
            && (automationPath != .inProcess || inProcessSession == .open)
            && (chatTaskActive || !outsideAgentsAtWork.isEmpty)
            && approvals.isEmpty && handoffText == nil
            && activity.state.question == nil
            && !drivesDuoCompanion && activitySplitViewSession == nil
    }

    private func cancelLiveActivityReturn() {
        pendingLiveActivityReturnAt = nil
        liveActivityReturnID = nil
        liveActivityReturnTask?.cancel()
        liveActivityReturnTask = nil
    }

    private func endLiveActivityTaskGeneration() {
        liveActivityTaskGeneration &+= 1
        cancelLiveActivityReturn()
    }

    private func returnToTargetAppFromLiveActivity() {
        guard canReturnFromLiveActivity else { return }
        let generation = liveActivityTaskGeneration
        let id = UUID()
        liveActivityReturnID = id
        liveActivityReturnTask?.cancel()
        liveActivityReturnTask = Task { [weak self, core, log] in
            defer {
                if let self, self.liveActivityReturnID == id {
                    self.liveActivityReturnID = nil
                    self.liveActivityReturnTask = nil
                }
            }
            let line = await core.bringBackTargetApp(why: "from the Live Activity", shouldRun: { @MainActor [weak self] in
                guard let self else { return false }
                return self.liveActivityTaskGeneration == generation && self.inFront && self.canReturnFromLiveActivity
            })
            if let line { log.add("app", line) }
        }
    }

    private func closeBecausePokiOpened() {
        guard automationPath == .inProcess, sessionOn, !runnerPaused, inProcessSession == .open, !inProcessWarming,
              !chatTaskActive, outsideAgentsAtWork.isEmpty, !voice.isOn,
              stepUnderWay == nil, approvals.isEmpty, !probeDriven, endingTasks == 0 else { return }
        log.add("runner", "Poki is in front: closing the automation session at once; the banner goes with it")
        closeInProcess("Poki in front", keepingSession: idleSessionPolicy == .pauseAutomation)
        standBy(reason: nil, keepingDone: true)
    }

    /// The outside agents whose steps ran on this iPhone since the owner was last told, by MCP
    /// session id (the id the core's events carry, whichever saved conversation shows the steps).
    private var outsideAgentsAtWork: [String: String] = [:] { didSet { historyTaskChanged() } }

    /// An outside agent's task is over (it ended its session, or went quiet for the idle time): the
    /// owner is told that it used the iPhone, in a notification that breaks through, wherever they
    /// are. Who, and nothing of what it did: that is in Poki.
    private func tellOwnerAgentsWereHere() {
        let agents = Set(outsideAgentsAtWork.values).sorted()
        outsideAgentsAtWork.removeAll()
        endLiveActivityTaskGeneration()
        for agent in agents { tellOwner(agentWasHere: agent) }
    }

    private func tellOwner(agentWasHere agent: String) {
        log.add("notice", "telling the owner that \(agent) used the iPhone")
        let content = UNMutableNotificationContent()
        content.title = "Poki"
        content.body = AppLocalization.text(LocalizedStringResource("\(agent) used this iPhone through Poki. Open Poki to see what it did."))
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        content.userInfo = ["poki_link": "poki://chat"]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "poki-agent-done-\(agent)", content: content, trigger: nil))
    }

    /// The agent handed a screen to the owner: while it is the owner's turn nothing is automated, so
    /// the session and the banner go once the step that handed over is through. The agent's next
    /// look or step opens a new one.
    private func closeForHandoff() {
        guard automationPath == .inProcess, sessionOn, !runnerPaused, inProcessSession == .open, approvals.isEmpty, !probeDriven else { return }
        log.add("runner", "the owner's turn: closing the automation session; the banner goes with it")
        closeInProcess("the owner's turn", keepingSession: idleSessionPolicy == .pauseAutomation)
        standBy(reason: nil, keepingDone: true)
    }

    private func closeAfterTask(_ why: String) {
        guard automationPath == .inProcess, sessionOn, !runnerPaused, !chatTaskActive, approvals.isEmpty,
              handoffText == nil, activityText == "Idle" else { return }
        log.add("runner", "\(why): closing the automation session at once; the banner goes with it")
        ownerPaused = false
        closeInProcess("the end of the task", keepingSession: idleSessionPolicy == .pauseAutomation)
        standBy(reason: nil, keepingDone: true)
    }

    /// A talk ended (End, the Action Button again, or silence): the automation its steps used closes
    /// as at the end of a task, so iOS's banner goes at once, not when Poki next comes to the front.
    /// A step still running closes it when it finishes.
    private var talkStepsToClose = false
    /// Monotonic timestamp when a voice session just ended cleanly so late-arriving AsyncStream
    /// `.toolStarted` events from that voice turn cannot re-enter `.working` and arm the 15 s timer.
    @ObservationIgnored private var lastVoiceEndedUptime: TimeInterval?
    private func talkEnded() {
        let stoppedByOwner = talkStoppedByOwner
        talkStoppedByOwner = false
        lastVoiceEndedUptime = ProcessInfo.processInfo.systemUptime
        // Keep a healthy in-process session warm for Fast Voice turns until explicit Stop or idle timeout.
        if !stoppedByOwner, voice.fastVoiceEnabled, automationPath == .inProcess, hasOpenInProcessSession, !ownerPaused {
            lastAgentActivity = Date()
            // Fast Voice runs on an isolated trusted path (`owner-fast-voice`) that never writes
            // task origin, approvals, or handoffs; ending a turn only clears its own screenshots.
            core.clearTaskScreenshots(localTask: "owner-fast-voice")
            return
        }
        if stoppedByOwner, handoffText != nil, automationPath == .inProcess, hasOpenInProcessSession {
            closeForHandoff()
            return
        }
        talkStepsToClose = true
        closeAfterTalk()
    }

    private func closeAfterTalk() {
        guard talkStepsToClose else { return }
        // A new talk or task owns the session now; its own end closes it.
        if voice.isOn || chatTaskActive { talkStepsToClose = false; return }
        guard stepUnderWay == nil, outsideAgentsAtWork.isEmpty else { return }
        talkStepsToClose = false
        closeAfterTask("the talk ended")
    }

    /// Starts a paused runner again (the next agent request, or the owner).
    func wakeRunner(asked: String = "an agent asked", updateActivity: Bool = true) {
        guard !PhoneOperationCancellation.stopped else { return }
        if computerPrepared, sessionOn, !capabilities.canAttemptAutomation {
            runnerPaused = false
            host.setPaused(false)
            runnerChanged(RunnerStatus(state: "failed", detail: Self.preparationNeeded, code: "ddi_not_mounted"))
            return
        }
        if computerPrepared, sessionOn, runner.code == "ddi_not_mounted" { standBy(reason: nil) }
        ownerPaused = false
        guard sessionOn else { return }
        resumeRestingSession()
        if automationPath == .inProcess {
            if case .closing = inProcessSession {
                inProcessSession = .closing(reopen: true)
                return
            }
            if inProcessSession == .idle { inProcessSession = .opening }
            if !runnerPaused { warmInProcess(asked); return }
        }
        guard sessionOn, runnerPaused else { return }
        runnerPaused = false
        host.setPaused(false)
        lastAgentActivity = Date()
        log.add("runner", automationPath == .inProcess ? "\(asked): opening the automation session again" : "\(asked): starting the runner")
        if updateActivity {
            activity.update { state in
                state.runnerPaused = false
                if state.approval == nil && state.handoff == nil {
                    state.phase = .working
                    state.headline = "Starting the runner"
                    state.since = Date()
                }
            }
        }
        if automationPath == .inProcess, runner.isRunning { warmInProcess(asked); return }
        launchRunner()
    }

    func checkIdle(now: Date = Date()) {
        restIfUnused(now: now)
        if !HistoryCapture.isEnabled { background.ensure("session check") }
        if automationPath == .inProcess, inProcessOpensInFlight > 0, !inProcessPasscode {
            let waited = automation.authorizationWaitSeconds()
            if waited > Self.passcodeEvidence { beginPasscodeWait(waited: waited) }
        }
        passcodeHint = inProcessPasscode || runner.state == "launching" && launchingSince.map { now.timeIntervalSince($0) > 10 } == true
        guard canStandByWhenIdle, now.timeIntervalSince(lastAgentActivity) >= Double(idleStopSeconds) else { return }
        let activityAtIdle = lastAgentActivity
        let reason = "Stopped after \(idleStopSeconds / 60 > 0 ? "\(idleStopSeconds / 60) min" : "\(idleStopSeconds) s") without agent activity"
        // If a normal task still holds a handoff, pending approval, or unexpired unused grant,
        // idle cleanup may only rest the local in-process session and must never finish that
        // task, clear its decisions/handoff, or switch back to its origin app.
        if handoffText != nil || core.hasActiveDecision {
            if automationPath == .inProcess, hasOpenInProcessSession {
                closeInProcess("idle with active owner decision", keepingSession: idleSessionPolicy == .pauseAutomation)
                standBy(reason: nil, keepingDone: true)
            }
            return
        }
        Task { [weak self, core] in
            guard let self, self.canStandByWhenIdle, self.lastAgentActivity == activityAtIdle,
                  self.handoffText == nil, !core.hasActiveDecision else { return }
            // Returning to Poki activates its scene before the runner answers the activation.
            // Keep that foreground callback from closing the session underneath the return.
            self.endingTasks += 1
            let line = await core.finishTask(ifNoLocalWorkspace: true)
            self.endingTasks -= 1
            if let line { self.log.add("runner", line) }
            guard self.canStandByWhenIdle, self.lastAgentActivity == activityAtIdle,
                  self.handoffText == nil, !core.hasActiveDecision else { return }
            self.pauseRunner(reason: reason, byOwner: false)
            self.tellOwnerAgentsWereHere()
        }
    }

    /// The in-process session stands by when idle with Poki in front too: it opens again on the next
    /// phone step. Never during the chat's task, during voice, or while Split View work is under way.
    private var canStandByWhenIdle: Bool {
        sessionOn && !runnerPaused && (automationPath == .inProcess || !inFront) && idleStopSeconds > 0 && approvals.isEmpty
            && activityText == "Idle" && !chatTaskActive && !voice.isOn && endingTasks == 0
            && !(preparingCellularImage && inProcessSession == .idle)
            && !(AskPoki.app === self && AskPoki.chat?.isRunningInSplitView == true)
    }

    /// iOS had moved the remote pairing service off the port Poki used, and Poki found it. The page
    /// may have said Working all along (lockdown answered), so no change of state starts things
    /// again: the launcher tries at once, and the pairing is checked on the port that answers.
    func pairingPortFound(_ port: UInt16) {
        guard !computerPrepared else { return }
        let starts = sessionOn && !runner.isRunning && !runnerPaused
        log.add("loopback", "using remote pairing port \(port) from now on" + (starts ? "; starting the runner now" : ""))
        if starts { launcher.restart() }
        Task { await verifyPairing(force: true) }
        signer.maintain()
    }

    /// The looks for a moved remote pairing port ended without one, or the network changed: a refused
    /// connection is handled as before again (on a mounted disk image, Poki's own session), so the
    /// launcher tries at once instead of waiting out its backoff.
    func pairingPortSearchEnded() {
        guard !computerPrepared else { return }
        let starts = sessionOn && !runner.isRunning && !runnerPaused
        log.add("loopback", "stopped looking for a moved remote pairing port" + (starts ? "; starting the runner now" : ""))
        if starts { launcher.restart() }
    }

    static func isLoopbackProblem(_ text: String) -> Bool {
        text.contains("local connection") || text.contains("local VPN")
    }

    func suppressesLoopbackProblem(_ text: String) -> Bool {
        let isLoopbackOrTunnel = text == tunnelAttention || Self.isLoopbackProblem(text)
        guard isLoopbackOrTunnel else { return false }
        return loopback.isWorking || hasOpenInProcessSession || canStartTasks || mountedImageStandsIn
    }

    private func clearLoopbackProblemIfNeeded() {
        if let tunnelAttention, problem == tunnelAttention {
            problem = nil
            self.tunnelAttention = nil
            return
        }
        tunnelAttention = nil
        if let problem, Self.isLoopbackProblem(problem) {
            self.problem = nil
        }
    }

    private var hasStaleLoopbackFailure: Bool {
        if runner.state == "waiting_network" {
            return runner.code != "network" && runner.code != "ddi_timeout"
        }
        return runner.state == "failed" && ["loopback", "handshake", "unreachable"].contains(runner.code)
    }

    private var automationNeedsLoopbackRecovery: Bool {
        guard sessionOn, !runnerPaused, !hasOpenInProcessSession, !InProcessWDA.automationDeclined else { return false }
        if automationPath == .runner || !imageMounted() { return true }
        if runner.code == "local_ddi" {
            guard case .failed(let code, _) = inProcessSession else { return false }
            return !["open_poki_first", "open_under_way", "passcode_declined"].contains(code)
        }
        return !hasPhonePairing
    }

    private func recoverAutomationLoopback() {
        guard !computerPrepared, !loopback.isWorking, automationNeedsLoopbackRecovery,
              canInterruptForLoopback(.automation) else { return }
        Task { await loopbackRecovery.restore(for: .automation) }
    }

    /// The loopback came or went. Going: logged with the time, and the agent's status says so instead
    /// of "Checking pairing". Back: the launcher tries at once instead of waiting out its backoff
    /// (the runner dies with the tunnel, so every drop costs a restart).
    func loopbackChanged(from old: LoopbackMonitor.State, to new: LoopbackMonitor.State) {
        guard !computerPrepared else { return }
        let wasWorking = old.isWorking
        // 10.7.0.1 answers with no connection chosen in Setup: something outside Poki (a proxy app set
        // up before, or by Poki Setup) provides it. The external connection is the recorded choice, so
        // Setup's loopback step is done and Turn on does not ask to choose one (0.2.8 build 91: the step
        // never let the owner continue although the loopback was on).
        if loopback.isWorking {
            loopbackRecovery.connectionRestored()
            if setup.loopback == .none || builtInShouldYieldToExternal {
                setup.loopback = .proxy
                log.add("loopback", "10.7.0.1 answers already: the external connection is the recorded choice")
            }
            clearLoopbackProblemIfNeeded()
        }
        if !loopback.isWorking, new != .checking {
            loopbackDropped = true
            HistoryCapture.shared.recoverLoopbackIfNeeded(self)
        }
        if wasWorking, !loopback.isWorking {
            retriedLocalDDIOnLoopback = false
            log.add("loopback", "dropped: 10.7.0.1 stopped answering (\(loopback.state)); the runner cannot survive this")
        } else if !wasWorking, loopback.isWorking {
            let wasSilent = servicesSilent
            servicesSilent = false
            let recovered = old != .checking || loopbackDropped || hasStaleLoopbackFailure
            loopbackDropped = false
            if recovered {
                let starts = sessionOn && !runner.isRunning && !runnerPaused
                log.add("loopback", "back: 10.7.0.1 answers again" + (starts ? "; starting the runner now" : ""))
                if hasStaleLoopbackFailure {
                    if starts {
                        runnerChanged(RunnerStatus(state: "connecting"))
                    } else if runnerPaused {
                        runner = RunnerStatus(state: "standby", detail: "It starts when an agent asks.")
                    } else if !sessionOn {
                        runner = .idle
                    }
                }
                if starts { launcher.restart() }
            }
            // The loopback answers: a failed local open goes the normal way, and the pairing is checked
            // now, before anything needs it.
            _ = retryLocalDDIOverLoopbackIfNeeded()
            Task { await verifyPairing(force: wasSilent) }
            // The signer's check at launch ran before the loopback was up and skipped the download: it
            // looks again now that it can reach the phone.
            signer.maintain()
        }
        if sessionOn { host.update(runner: coreState(of: runner)) }
    }

    /// The runner's state as the agent reads it. While the loopback is down, every pre-launch state
    /// is the same thing: waiting for the tunnel, said with the time it went and what to do.
    func coreState(of status: RunnerStatus) -> RunnerState {
        // In-process, a running launcher only mounted the disk image; tools wait for the session.
        if automationPath == .inProcess, status.isRunning {
            if inProcessSession == .open { return .automationReady(revision: automationRevision) }
            if passcodeConfirmationPending {
                return .awaitingAutomationAuthorization(AppLocalization.text(Self.passcodeConfirmationMessage))
            }
            if inProcessWarming, inProcessSession == .opening {
                return .openingAutomationSession("opening the in-process session")
            }
            return inProcessSession.agentState
        }
        if status.code == "passcode" {
            return .awaitingAutomationAuthorization("iOS is waiting for the owner to enter the passcode in the system prompt on the iPhone. The Live Activity asks them. Continue the task once automation is ready")
        }
        let preLaunch = ["connecting", "pairing", "tunnel", "waiting_network", "standby", "idle"].contains(status.state)
        if !computerPrepared, preLaunch, !loopback.isWorking, loopback.state != .checking || status.state == "waiting_network" {
            if loopback.cellularRefused {
                let since = loopback.droppedAt.map { " since \(Self.clock.string(from: $0))" } ?? ""
                return .starting(cellularNeedsWiFi
                    ? "waiting for the local developer connection\(since): the phone has only cellular, and the developer disk image is not mounted. Mounting it (once after each iPhone restart) needs Wi-Fi. Ask the owner to connect to Wi-Fi; Poki carries on by itself"
                    : "the phone has only cellular\(since): Poki is opening its own automation session on the mounted developer disk image. Call again in about 10 s; nothing is lost and no action is needed from you")
            }
            return .waitingForLoopback(since: loopback.droppedAt.map(Self.clock.string(from:)),
                                       tunnelWithoutAnswer: loopback.state == .noAnswer,
                                       connection: setup.loopback == .builtIn ? .builtIn : .external)
        }
        return status.coreState
    }
    private static let clock: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()

    func runnerChanged(_ status: RunnerStatus) {
        if status != runner { log.add("runner", "\(status.state)\(status.detail.map { ": \($0)" } ?? "")\(status.state == "failed" && runner.state != "failed" ? " [\(networkNote)]" : "")") }
        // Events from a launcher that was stopped for idle are old news.
        guard !runnerPaused else { return }
        if preparingCellularImage, status.isRunning || status.state == "failed" || status.state == "waiting_network" {
            preparingCellularImage = false
        }
        switch status.state {
        case "running" where status.code == "local_ddi":
            servicesSilent = false
            clearLoopbackProblemIfNeeded()
            // Only the mounted image was found: nothing reached the phone, so the pairing and the
            // setup steps stay as they were until the session opens (warmInProcess).
            log.add("runner", computerPrepared ? "using the computer-mounted developer disk image" : "the loopback did not answer; using the mounted developer disk image")
        case "launching", "running":
            // The phone accepted the pairing.
            if pairingTrouble != nil { log.add("pairing", "accepted again") }
            pairingTrouble = nil
            servicesSilent = false
            clearLoopbackProblemIfNeeded()
            pairingVerifiedAt = Date()
            // The disk image mounted and the runner is starting, so Developer Mode is on; a running
            // runner means UI Automation is on too. Setup's confirm steps tick themselves (a pairing
            // file from Poki Setup then needs nothing more on the phone).
            if !setup.developerMode { setup.developerMode = true; log.add("setup", "Developer Mode is on (the runner started)") }
            if status.state == "running", !setup.uiAutomation { setup.uiAutomation = true; log.add("setup", "UI Automation is on (the runner runs)") }
            if status.state == "running", automationPath == .runner { automationStarted() }
            if status.state == "launching", runner.state != "launching" { launchingSince = Date() }
        case "failed" where status.code == "handshake":
            servicesSilent = true
        case "failed" where status.code == "pairing":
            if pairingTrouble == nil { log.add("pairing", "refused: \(status.detail ?? "")") }
            pairingTrouble = status.detail ?? "The phone refused the pairing."
        default: break
        }
        if status.state != "launching" { launchingSince = nil; passcodeHint = inProcessPasscode }
        if status.code == "passcode", runner.code != "passcode" {
            // iOS is asking for the passcode before the first UI automation after a restart. The
            // launcher waits for it, and the Live Activity asks the owner.
            passcodeHint = true
            log.add("runner", "the runner has not answered for 12 s: asking the owner for the passcode on the Live Activity")
            activity.update { $0.phase = .handoff; $0.handoff = .init(id: Self.runnerPasscodeHandoff, kind: .runnerPasscode, text: nil, app: nil, since: Date()) }
        }
        if status.isRunning, activity.state.handoff?.id == Self.runnerPasscodeHandoff {
            activity.update { $0.handoff = nil; $0.phase = .idle; $0.headline = "Ready for the agent" }
        }
        if !computerPrepared, status.code == "ddi_bad", runner.code != "ddi_bad" {
            log.add("ddi", "the phone would not install the disk image: downloading it again")
            diskImage.redownload()
        }
        runner = status
        if ["loopback", "unreachable", "handshake", "pairing_port"].contains(status.code) {
            recoverAutomationLoopback()
        }
        host.update(runner: coreState(of: status))
        // Readiness can satisfy an outstanding phone step; preparation alone leaves it idle.
        if status.state == "running" {
            if !computerPrepared { diskImage.refreshAvailability() }
            warmInProcess("the launcher is ready")
        }
        if status.state == "failed" {
            let title = Self.problemText(code: status.code, fix: status.fix ?? status.detail ?? "The runner stopped")
            activity.update { $0.phase = .problem; $0.label = "Runner Stopped"; $0.headline = title }
        } else if activity.state.approval != nil || activity.state.handoff != nil {
            // Runner readiness must not replace a decision waiting for the owner.
        } else if let step = stepUnderWay {
            activity.update { $0.phase = .working; $0.headline = step.summary; $0.since = step.started; $0.runnerPaused = false }
        } else if !status.isRunning {
            activity.update { $0.phase = .idle; $0.headline = status.title }
        } else if activity.state.phase == .problem || activity.state.phase == .idle || activity.state.headline == "Starting the runner" || activity.state.headline == "Starting native services" {
            activity.update { $0.phase = .idle; $0.headline = "Waiting for agent" }
        }
    }

    func handle(_ event: ShellEvent) {
        if case .approvalRequested(let approval) = event, let probe = onProbeApproval { probe(approval) }
        // Every outside agent's session and step goes into the Sessions list, on or off.
        SessionStore.shared.observe(event, approvals: approvals)
        // The first agent through a connector names it (unless the owner did) and gives it its icon.
        if case .session(.started(_, let client, _, let connector?, _)) = event {
            identity.noteAgent(hash: connector, client: AgentName.pretty(client))
        }
        // A computer running Poki MCP is listed on External Connections › Computers; a new one waits for the owner.
        if case .session(.started(_, _, _, _, let computer?)) = event { ComputerAccess.shared.seen(computer) }
        // Events after Turn off (the core's own "stopped") are not for the screen. An approval is
        // the exception: a call that asks one (the on-device chat, the gym probe) waits on the
        // owner's answer whether or not Poki is on, and dropping it left that call waiting for the
        // whole approval time.
        switch event {
        case .approvalRequested, .approvalEnded: break
        default: guard sessionOn || probeDriven else { return }
        }
        for observer in shellObservers { observer(event) }
        switch event {
        case .session(let signal):
            lastShot = nil
            activity.clearThumbnail()
            if case .ended(let id) = signal {
                // Only that session's own task ends: the core returns the phone to where it began
                // (nothing happens when another session holds the task), and the automation session
                // closes only when no other agent is at work.
                let agent = outsideAgentsAtWork.removeValue(forKey: id)
                endingTasks += 1
                Task { [weak self, core] in
                    _ = await core.finishTask(session: id)
                    guard let self else { return }
                    self.externalCaptureTaskEnded(id)
                    self.endingTasks -= 1
                    if self.outsideAgentsAtWork.isEmpty { self.closeAfterTask("an agent ended its session") }
                    if let agent { self.tellOwner(agentWasHere: agent) }
                }
            }
        case .relay(let status):
            let effective: RelayStatus = relayEnabled ? status : .off
            if effective != relayStatus { log.add("relay", "\(effective)") }
            relayStatus = effective
        case .toolStarted(_, let summary, let session):
            // A step of an outside agent's own session (not the chat's): the owner is told when it is through.
            if let session, let client = SessionStore.shared.outsideClient(ofMCPSession: session) { outsideAgentsAtWork[session] = client }
            if !chatTaskActive { log.add("session-timing", String(format: "phone_step_received uptime=%.6f", ProcessInfo.processInfo.systemUptime)) }
            lastAgentActivity = Date(); lastStepAt = Date()
            if summary == "Look at the screen", AskPoki.chat?.waitingForSplitView == true { return }
            stepUnderWay = (summary, Date())
            activityText = summary
            log.add("agent", "started: \(summary)")
            if problem?.hasPrefix("An approval ran out") == true { problem = nil }
            let caller = currentCaller
            let isLateEndedVoiceEvent = session == nil
                && !chatTaskActive
                && !voice.isOn
                && outsideAgentsAtWork.isEmpty
                && lastVoiceEndedUptime.map { ProcessInfo.processInfo.systemUptime - $0 < 1.0 } == true
            if !isLateEndedVoiceEvent {
                activity.update { state in
                    if state.approval == nil && state.handoff == nil {
                        if state.phase != .working || state.since == nil { state.since = Date() }
                        state.phase = .working
                        state.headline = summary
                        state.caller = caller
                    }
                }
            }
        case .stepIntent(let session, let intent):
            if let session { agentIntents[session] = intent }
        case .sessionNote(let session, let text):
            // The agent's note, in the owner's record with the run it came from.
            ActionLog.shared.add(text, app: nil, ok: true, session: SessionStore.shared.activeSessionID,
                                 caller: session.flatMap { SessionStore.shared.outsideClient(ofMCPSession: $0) } ?? currentCaller, kind: .note)
        case .toolFinished(let summary, let delivery, let app, let thumbnail, let error, let stepSession):
            lastAgentActivity = Date(); lastStepAt = Date()
            if summary == "Look at the screen", AskPoki.chat?.waitingForSplitView == true { return }
            stepUnderWay = nil
            lastAction = "\(summary), \(delivery)"
            activityText = "Idle"
            if handoffText != nil { closeForHandoff() }
            let failed = delivery.hasPrefix("failed")
            log.add("agent", "\(failed ? "failed" : "done"): \(summary) · \(delivery.prefix(160))" + (error.map { " · \($0)" } ?? ""))
            if let app { currentApp = app }
            recentSteps.append(RecentStep(text: summary, app: app, failure: failed ? delivery : nil, at: Date()))
            // The owner's own record of every action, with the run it came from.
            let chat = AskPoki.chat
            // An outside agent's step carries its stated intent, in its own words.
            let intent = stepSession.flatMap { agentIntents.removeValue(forKey: $0) }
            ActionLog.shared.add(summary, app: app, ok: !failed,
                                 session: SessionStore.shared.activeSessionID ?? (chat?.running == true ? chat?.sessionID : nil),
                                 caller: currentCaller, detail: intent.map { "“\($0)”" })
            if recentSteps.count > 20 { recentSteps.removeFirst(recentSteps.count - 20) }
            activity.record(step: summary, ok: !failed)
            activity.update { state in state.app = app ?? state.app }
            activity.setThumbnail(thumbnail)
            lastShot = thumbnail.flatMap(UIImage.init(data:))
            closeAfterTalk()
        case .approvalRequested(let approval):
            let standardVoiceOn = voice.isOn && !voice.isFastVoiceActive
            let origin = ApprovalClassifier.origin(voiceOn: standardVoiceOn, outsideSession: approval.sourceSession)
            switch ApprovalClassifier.route(approval, voiceOn: standardVoiceOn, origin: origin, storage: storage) {
            case .allow:
                // The rules were on when Poki started and asking has been turned off since.
                checking.append(approval)
                log.add("approval", "requested \(approval.id) in \(approval.app): \(approval.summary); asking is off, allowed")
                core.resolveApproval(id: approval.id, approved: true)
            case .model(let reply):
                // The chat model checks it first: no Live Activity card, no notification, no tap. The chat shows it.
                checking.append(approval)
                log.add("approval", "requested \(approval.id) in \(approval.app): \(approval.summary); asking the auto-classifier")
                let storage = self.storage
                Task { [weak self] in
                    let verdict = await ApprovalClassifier.decide(approval, level: ApprovalClassifier.Level.saved(in: storage),
                                                                  voice: self?.voice.lines ?? [], origin: origin, storage: storage)
                    guard let self, self.checking.contains(where: { $0.id == approval.id }) else { return }
                    self.log.add("approval", "auto-classifier \(verdict.allowed ? "allowed" : "refused") \(approval.id): \(verdict.reason)")
                    if verdict.allowed || reply {
                        self.core.resolveApproval(id: approval.id, approved: verdict.allowed)
                    } else {
                        // With Confirmation: what the model would not allow is the owner's to answer.
                        self.checking.removeAll { $0.id == approval.id }
                        ApprovalClassifier.handToOwner(approval.id)
                        for observer in self.approvalObservers { observer(approval.id) }
                        self.askOwner(approval)
                    }
                }
            case .owner:
                askOwner(approval)
            }
        case .approvalEnded(let id, let approved):
            voice.clearPendingOnDeviceApproval(id: id)
            lastApprovalAnswered = Date()
            if let approval = approvals.first(where: { $0.id == id }) {
                record(approval, approved: approved)
            } else if let approval = checking.first(where: { $0.id == id }) {
                record(approval, approved: approved)
            }
            approvals.removeAll { $0.id == id }
            checking.removeAll { $0.id == id }
            log.add("approval", "ended \(id): \(approved.map { $0 ? "approved" : "denied" } ?? "expired or replaced")")
            if approved == nil, !ApprovalClassifier.modelAnswered(id) { problem = "An approval ran out before you answered, so that step was not done. The agent can ask again." }
            ApprovalNotice.clear(id)
            activity.update { state in
                if state.approval?.id == id { state.approval = nil; state.phase = .working; state.headline = approved == true ? "Continuing" : "Step skipped" }
            }
        case .handoffRequested(let id, let kind, let text, let app):
            lastAgentActivity = Date(); lastStepAt = Date()
            let shown = PokiActivityAttributes.Handoff.Kind(rawValue: kind) ?? .other
            handoffText = text ?? Self.handoffWording(shown)
            cancelLiveActivityReturn()
            log.add("handoff", "the agent handed over \(id) (\(kind))\(app.map { " in \($0)" } ?? ""): \(handoffText ?? "")")
            activity.update { state in
                state.phase = .handoff
                state.handoff = .init(id: id, kind: shown, text: text, app: app, since: Date())
                state.headline = "Your turn"
                state.app = app ?? state.app
            }
        case .handoffEnded(let id, let how):
            lastAgentActivity = Date(); lastStepAt = Date()
            log.add("handoff", "ended \(id): \(how)")
            handoffText = nil
            activity.update { state in
                if state.handoff?.id == id {
                    state.handoff = nil
                    if !state.runnerPaused {
                        state.phase = .working
                        state.headline = switch how {
                        case "done": "Carrying on"
                        case "taskEnded": "Finishing"
                        default: "The agent carried on by itself"
                        }
                    }
                }
            }
        }
    }

    // MARK: The chat's tools

    func finishEmptyDo(localSession: String? = nil) async -> String? {
        await core.finishTask(switching: duoCompanionTask == nil, localSession: localSession)
    }

    /// A tool call from the chat's model loop. Poki turns on first when it is off (the runner then starts
    /// on this call, like for an agent's first request); when it cannot, the answer says why.
    /// The chat's turn ended: the phone goes back to the app the task began in, and the log says how.
    func finishTask(switching: Bool = true, localTask: String? = nil, then: (@MainActor () -> Void)? = nil) {
        chatReleasesRun()
        if chatTaskActive { lastAgentActivity = Date() }
        chatTaskActive = false
        endLiveActivityTaskGeneration()
        lastShot = nil
        let companion = duoCompanionTask
        // The phone goes back to where the task began first: that still needs the session.
        endingTasks += 1
        Task { [weak self, core, log] in
            if let line = await core.finishTask(switching: switching && companion == nil, localTask: localTask) { log.add("runner", line) }
            if let companion, self?.duoCompanionTask == companion {
                PKInProcess.shared().endDuoCompanionTask()
                self?.duoCompanionTask = nil
            }
            self?.endingTasks -= 1
            self?.closeAfterTask("the task ended")
            then?()
        }
    }

    func clearTaskScreenshots(localTask: String) {
        core.clearTaskScreenshots(localTask: localTask)
    }

    func finishSplitViewTask(localSession: String, pairConfirmed: Bool = true, authorizationDeclined: Bool = false, cancelled: () -> Bool = { false }) async {
        endingTasks += 1
        defer { endingTasks -= 1 }
        if authorizationDeclined {
            await core.discardWorkspace(session: localSession)
        } else {
            _ = await core.settle(timeout: 30)
            if let line = await core.finishTask(switching: pairConfirmed && !cancelled(), localSession: localSession) { log.add("runner", line) }
        }
        if chatTaskActive { lastAgentActivity = Date() }
        chatTaskActive = false
        endLiveActivityTaskGeneration()
        lastShot = nil
        if !authorizationDeclined { closeAfterTask("the Split View task ended") }
        guard activitySplitViewSession == localSession else { return }
        activitySplitViewSession = nil
        lastAgentActivity = Date()
        if authorizationDeclined || cancelled() { activity.stopRun() }
        activity.setChatOwnsCompletion(false)
    }

    func reserveSplitViewWorkspace(session: String) async -> Bool {
        await core.prepareWorkspace(session: session)
    }

    func clearSplitViewPaneForSetup(session: String) async -> Bool {
        await core.clearWorkspacePaneForSetup(session: session)
    }

    func openSplitViewLauncherItem(labels: [String], menu: Bool, session: String) async throws -> Bool {
        lastAgentActivity = Date()
        let request: JSON = ["labels": .array(labels.map(JSON.string)), "menu": .bool(menu)]
        return try await core.workspaceLauncherStep(session: session, request: request).bool == true
    }

    // MARK: The chat's task

    func hideLiveActivityForCapture(task: ActivityController.CaptureTask) async -> PokiCore.ToolAnswer {
        guard UserDefaults.standard.object(forKey: ActivityController.capturePermissionKey) as? Bool ?? true else {
            return .init(text: "The owner has disabled hiding the Live Activity.", jpeg: nil, isError: true)
        }
        guard approvals.isEmpty, checking.isEmpty, handoffText == nil,
              activity.state.approval == nil, activity.state.handoff == nil, activity.state.question == nil, !core.hasPendingDecision else {
            return .init(text: "Wait for the owner to answer the pending approval, question or hand-off, then try again.", jpeg: nil, isError: true)
        }
        if case .external = task, !sessionOn || chatTaskActive || (AskPoki.app === self && AskPoki.chat?.running == true) {
            return .init(text: "The phone session is off or Poki’s chat is using it.", jpeg: nil, isError: true)
        }
        if activity.captureOwner == nil { reopenedDuringTaskCleanup = false }
        switch await activity.hideForCapture(task: task) {
        case .hidden:
            return .init(text: "Poki’s Live Activity is hidden until this task ends and Poki is opened again.", jpeg: nil, isError: false)
        case .ownedByAnotherTask:
            return .init(text: "Another task has already hidden the Live Activity. Wait for that task to end before requesting a new capture.", jpeg: nil, isError: true)
        case .dismissalUnconfirmed:
            return .init(text: "iOS has not confirmed that Poki’s Live Activity is hidden. Retry before capturing.", jpeg: nil, isError: true)
        }
    }

    func chatCaptureTaskEnded(_ taskID: UUID) {
        activity.captureTaskEnded(.chat(taskID))
        if reopenedDuringTaskCleanup { restoreCaptureActivityIfReady() }
    }

    private func externalCaptureTaskReturning(_ session: String) {
        if activity.captureOwner == .external(session) { returningCaptureSession = session }
    }

    private func externalCaptureTaskEnded(_ session: String) {
        if returningCaptureSession == session { returningCaptureSession = nil }
        activity.captureTaskEnded(.external(session))
        if reopenedDuringTaskCleanup { restoreCaptureActivityIfReady() }
    }

    private var duoCompanionTask: UUID?
    var drivesDuoCompanion: Bool { duoCompanionTask != nil }
    var hasVisibleDuoCompanion: Bool {
        guard automationPath == .inProcess, let placement = PKInProcess.shared().duoPlacement() else { return false }
        return placement != "fullscreen"
    }

    /// The chat ended without reporting a result: the Live
    /// Activity's quiet wait finishes the run, as it does an outside agent's.
    func chatReleasesRun() { activity.setChatOwnsCompletion(false) }

    func chatTaskStopped() {
        endLiveActivityTaskGeneration()
        lastShot = nil
        activity.stopRun()
    }

    func stopForManualUnlock(_ message: String) {
        pauseRunner(fromOutside: true)
        if !inFront { postReply(message) }
    }

    /// The chat's task began (Poki is in front): the Live Activity is there for it, with no old plan.
    /// The chat says when the task ends (chatTaskEnded), so until then a pause between steps, while the
    /// model thinks, never reads as the end of the run (ESP-954).
    func chatTaskBegan(splitViewSession: String? = nil) async {
        resumeRestingSession()
        log.add("session-timing", String(format: "task_submitted uptime=%.6f", ProcessInfo.processInfo.systemUptime))
        chatTaskActive = automationPath == .inProcess
        endLiveActivityTaskGeneration()
        if chatTaskActive { lastAgentActivity = Date() }
        if automationPath == .inProcess {
            let native = PKInProcess.shared()
            if duoCompanionTask != nil { native.endDuoCompanionTask() }
            duoCompanionTask = splitViewSession == nil && native.beginDuoCompanionTask() ? UUID() : nil
        }
        lastShot = nil
        activity.clearThumbnail()
        activitySplitViewSession = splitViewSession
        activity.setChatOwnsCompletion(true)
        if drivesDuoCompanion {
            prepareForTask()
            if let sessionStartTask { await sessionStartTask.value }
            let bound = sessionOn && !Task.isCancelled ? await core.bindCompanionTarget() : false
            log.add("runner", bound ? "Duo companion bound before the model started" : "Duo companion could not be bound at task start")
        }
        guard !Task.isCancelled else { return }
        // The owner sees that Poki took the task: the Live Activity (started here, while
        // Poki is in front) and iOS's background line say so before the model's first answer.
        if sessionOn {
            activity.update { state in
                state.plan = nil
                guard state.approval == nil, state.handoff == nil, state.question == nil, state.phase == .idle || state.phase.isRunOutcome else { return }
                state.phase = .working
                state.headline = "Thinking"
                state.since = Date()
            }
            if !activity.isRunning, inFront { activity.start(deviceName: deviceName) }
        } else {
            activity.update { $0.plan = nil }
        }
    }

    /// The chat's model published its plan: the Live Activity counts the same steps as the chat and
    /// says the one under way in the plan's words. A later report_plan that leaves out the title or
    /// the recipient keeps the first one's.
    func chatPlan(steps: [String], current: Int, title: String?, to: String?) {
        activity.update { state in
            let old = state.plan
            state.plan = .init(steps: steps.map { String($0.prefix(60)) }, current: current, title: title ?? old?.title, to: to ?? old?.to)
        }
    }

    /// The chat's model asked the owner something (ask_user) and waits: the Live Activity says so until
    /// the answer comes, and one notification reminds the owner after ten minutes, never more.
    func chatQuestionAsked(id: String, text: String) {
        activity.update { state in
            state.question = .init(id: id, text: String(text.prefix(160)), since: Date())
            state.phase = .question
        }
        QuestionNotice.schedule(text: text)
    }

    /// The question was answered, or its task stopped: the run goes on, or ends as a stopped task does.
    func chatQuestionEnded(id: String, answered: Bool) {
        QuestionNotice.cancel()
        activity.update { state in
            guard state.question?.id == id else { return }
            state.question = nil
            guard state.phase == .question else { return }
            // Unanswered (stopped) before any step: nothing ran, so nothing is left showing as working.
            if !answered, state.stepCount == 0 {
                state.phase = .idle; state.headline = "Waiting for agent"; state.since = nil
            } else {
                state.phase = .working
                if answered { state.headline = "Thinking" }
            }
        }
    }

    func chatWaitingForSplitView(_ waiting: Bool) {
        if waiting { lastShot = nil }
        activity.update { state in
            guard state.phase == .working, state.approval == nil, state.handoff == nil, state.question == nil else { return }
            if waiting { state.headline = "Waiting for Split View" }
            else if state.headline == "Waiting for Split View" { state.headline = "Continuing" }
        }
    }

    /// End the task, return to Poki and finish its Live Activity.
    func chatTaskEnded(reply: String?, session: String, acted: Bool, inSplitView: Bool = false, result: String? = nil, task: String? = nil, localTask: String? = nil) {
        lastShot = nil
        guard acted else {
            if !inSplitView { finishTask(localTask: localTask) }
            else if let localTask { clearTaskScreenshots(localTask: localTask) }
            // A turn that never touched the phone: nothing ran, so nothing is left showing as working.
            activity.update { state in
                state.plan = nil
                guard state.phase == .working, state.stepCount == 0, state.approval == nil, state.handoff == nil, state.question == nil else { return }
                state.phase = .idle; state.headline = "Waiting for agent"; state.since = nil
            }
            // The owner's own reply still reaches them when they are elsewhere (a task sent from a shortcut).
            if !inFront, let reply, session == AskPoki.chat?.sessionID { postReply(reply) }
            return
        }
        // On a Dynamic Island the activity's own pop-up says the task is over: no banner on top of it.
        let islandTold = activity.finishNow(alert: true, result: result, task: task)
        if !inSplitView {
            finishTask(localTask: localTask) { [weak self] in
                guard !islandTold else { return }
                // A task ends in Poki or with a notice that breaks through: when the phone could not be
                // brought back to Poki, the owner is told where they are.
                Task { @MainActor [weak self] in
                    // Coming forward takes a moment after the return is answered.
                    try? await Task.sleep(for: .seconds(1.5))
                    guard let self, UIApplication.shared.applicationState != .active else { return }
                    self.log.add("chat", "the task ended away from Poki: time-sensitive notification sent")
                    // The result stays in Poki: a reply can hold what the task just read on the screen.
                    self.postReply(AppLocalization.text(LocalizedStringResource("The task has ended. Open Poki to see the result.")), timeSensitive: true)
                }
            }
        }
    }

    /// A reply that touched no phone, while Poki is not in front (Send Task to Poki from a shortcut): the
    /// notification is where the owner reads it. A tap opens Poki.
    private func postReply(_ reply: String, timeSensitive: Bool = false) {
        let content = UNMutableNotificationContent()
        content.title = "Poki"
        content.body = reply
        content.sound = .default
        if timeSensitive {
            content.interruptionLevel = .timeSensitive
            content.userInfo = ["poki_link": "poki://chat"]
        }
        content.threadIdentifier = "chat"
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "poki-reply", content: content, trigger: nil))
    }

    func saveTaskMemories(_ writes: [TaskMemoryWrite], conversation: String, task: String) -> [Int] {
        core.saveTaskMemories(writes, conversation: conversation, task: task)
    }

    /// `conversation`: the chat a `skills` call comes from (a note keeps it as where it was heard).
    func runTool(_ name: String, arguments: String, localSession: String? = nil, expectedApps: Set<String>? = nil, conversation: String? = nil, localTask: String? = nil, offeredMemoryIDs: Set<String> = [], onActionSucceeded: PokiCore.ActionSucceeded? = nil) async -> PokiCore.ToolAnswer {
        let epoch = PhoneOperationCancellation.automation ?? host.automationCancellation
        return await PhoneOperationCancellation.$automation.withValue(epoch) {
            await runToolInAutomationScope(name, arguments: arguments, localSession: localSession, expectedApps: expectedApps,
                                           conversation: conversation, localTask: localTask, offeredMemoryIDs: offeredMemoryIDs,
                                           onActionSucceeded: onActionSucceeded)
        }
    }

    private func runToolInAutomationScope(_ name: String, arguments: String, localSession: String?, expectedApps: Set<String>?, conversation: String?, localTask: String?, offeredMemoryIDs: Set<String>, onActionSucceeded: PokiCore.ActionSucceeded?) async -> PokiCore.ToolAnswer {
        guard !PhoneOperationCancellation.stopped else { return PokiCore.ToolAnswer(text: "Task stopped. Nothing was sent.", jpeg: nil, isError: true) }
        if PhoneCapabilities.isBasicTool(name) { return await core.callTool(name, arguments: arguments, localSession: localSession, conversation: conversation) }
        if name == "get_screenshot" { return await core.callTool(name, arguments: arguments, localTask: localTask) }
        if probeDriven { return await core.callTool(name, arguments: arguments, localSession: localSession, expectedApps: expectedApps, localTask: localTask, offeredMemoryIDs: offeredMemoryIDs, onActionSucceeded: onActionSucceeded) }
        if computerPrepared, !capabilities.canAttemptAutomation {
            return PokiCore.ToolAnswer(text: "not_sent: \(Self.preparationNeeded)", jpeg: nil, isError: true)
        }
        if !sessionOn {
            if !sessionStarting { startSession() }
            if let task = sessionStartTask { await task.value }
        }
        guard !PhoneOperationCancellation.stopped else { return PokiCore.ToolAnswer(text: "Task stopped. Nothing was sent.", jpeg: nil, isError: true) }
        if passcodeConfirmationPending, automationPath != .inProcess || !sessionOn {
            return PokiCore.ToolAnswer(text: "not_sent: \(AppLocalization.text(Self.passcodeConfirmationMessage)) Nothing was sent.", jpeg: nil, isError: true)
        }
        guard sessionOn else {
            let why = problem ?? "Poki is off."
            return PokiCore.ToolAnswer(text: "not_sent: Poki could not turn on: \(why) Nothing was sent. Tell the owner what to fix.", jpeg: nil, isError: true)
        }
        lastAgentActivity = Date(); lastStepAt = Date()
        return await core.callTool(name, arguments: arguments, localSession: localSession, expectedApps: expectedApps, localTask: localTask, offeredMemoryIDs: offeredMemoryIDs, onActionSucceeded: onActionSucceeded)
    }

    func itemPictures(for card: ResultCard, localTask: String) async -> [String: Data]? {
        let requests = card.items.compactMap { item -> (String, ItemPictureRequest)? in
            guard let id = item.text("image_screenshot"), let box = item.box("image") else { return nil }
            return (item.id, ItemPictureRequest(screenshotID: id, box: box))
        }
        guard !requests.isEmpty else { return nil }
        let found = await core.itemPictures(Dictionary(requests, uniquingKeysWith: { first, _ in first }), localTask: localTask)
        let cut = found.reduce(into: [String: Data]()) { pictures, source in
            pictures.merge(ResultCardPictures.cut(source), uniquingKeysWith: { first, _ in first })
        }
        return cut.isEmpty ? nil : cut
    }

    /// After Stop: waits until the phone has finished the action a stopped call had already sent.
    func phoneSettles(within seconds: Double) async -> Bool { await core.settle(timeout: seconds) }

    // MARK: Approvals

    /// The saved preference can change while the card is open. Use the route chosen for this request.
    private func record(_ approval: PendingApproval, approved: Bool?) {
        let detail: String
        if approved == nil {
            detail = AppLocalization.text(LocalizedStringResource("Ran out before an answer"))
        } else if ApprovalClassifier.modelAnswered(approval.id), let verdict = ApprovalClassifier.verdicts[approval.id] {
            detail = (approved == true ? AppLocalization.text(LocalizedStringResource("Allowed automatically")) : AppLocalization.text(LocalizedStringResource("Not allowed automatically"))) + (verdict.reason.isEmpty ? "" : ": \(verdict.reason)")
        } else if approved == true, ApprovalClassifier.allowedWithoutAsking(approval.id) {
            detail = AppLocalization.text(LocalizedStringResource("Allowed, asking is off"))
        } else {
            detail = approved == true
                ? AppLocalization.text(LocalizedStringResource("You allowed it"))
                : AppLocalization.text(LocalizedStringResource("You did not allow it"))
        }
        let chat = AskPoki.chat
        ActionLog.shared.add(approval.summary, app: approval.app, ok: approved == true,
                             session: SessionStore.shared.activeSessionID ?? (chat?.running == true ? chat?.sessionID : nil),
                             caller: currentCaller, kind: .approval, detail: detail, why: approval.reason)
    }

    /// The island asks first. The notification is available if nobody answers before iOS folds it.
    private func askOwner(_ approval: PendingApproval) {
        approvals.append(approval)
        if !voice.isFastVoiceActive {
            voice.setPendingOnDeviceApproval(id: approval.id, reason: approval.reason)
        }
        cancelLiveActivityReturn()
        log.add("approval", "requested \(approval.id) in \(approval.app): \(approval.summary); Live Activity \(activity.isRunning ? "running" : "NOT running: \(activity.lastError ?? "no error")")")
        let caller = currentCaller
        activity.update { $0.phase = .approval; $0.approval = approval; $0.headline = "Allow this step?"; $0.caller = caller }
        if activity.isRunning {
            let delay = ActivityController.hasDynamicIsland() ? ApprovalNotice.islandReminderDelay : Self.nonIslandNoticeDelay
            ApprovalNotice.post(approval, after: delay)
            log.add("approval", "asked on the Live Activity with fallback notification after \(Int(delay)) s")
        } else {
            ApprovalNotice.post(approval, after: 0)
        }
    }

    /// A connector's step (Settings › Connectors) asks with the same approval as a step on the phone.
    func clearConnectorStep(connector: String, summary: String, always: Bool) async -> Bool {
        let clearance = await core.clearConnectorStep(connector: connector, summary: summary, always: always, waiting: VoiceModel.approvalWait)
        log.add("approval", "connector \(connector): \(clearance.mayTap ? "allowed" : "not allowed")")
        return clearance.mayTap
    }

    func resolve(_ approval: PendingApproval, approved: Bool) {
        ApprovalNotice.clear(approval.id)
        core.resolveApproval(id: approval.id, approved: approved)
    }

    /// Don’t Ask Again on an approval's card: this step goes through and approvals are off from now on.
    func stopAsking(_ approval: PendingApproval) {
        turnApprovalsOff()
        resolve(approval, approved: true)
    }

    private func turnApprovalsOff() {
        guard approvalMode != .off else { return }
        approvalMode = .off
        for observer in stopAskingObservers { observer() }
    }

    @ObservationIgnored private let mailboxNotifications = MailboxNotifications()

    final class MailboxNotifications {
        private var tokens: [Int32] = []

        func observe(_ name: String, action: @escaping @MainActor @Sendable () -> Void) {
            var token: Int32 = 0
            let status = notify_register_dispatch(name, &token, .main) { _ in
                MainActor.assumeIsolated { action() }
            }
            if status == NOTIFY_STATUS_OK { tokens.append(token) }
        }

        deinit {
            for token in tokens { notify_cancel(token) }
        }
    }

    private func listenForApprovals() {
        mailboxNotifications.observe(ApprovalMailbox.notification) { [weak self] in
            Task { @MainActor [weak self] in await self?.drainApprovals() }
        }
        mailboxNotifications.observe(ApprovalMailbox.stopRunner) { [weak self] in
            self?.stopFromOutside(AppModel.liveActivityStop)
        }
        mailboxNotifications.observe(ApprovalMailbox.handoffDone) { [weak self] in
            self?.handoffDone()
        }
    }

    /// The person tapped "Continue" on the Live Activity's "Your turn" card.
    func handoffDone() {
        guard let id = ApprovalMailbox.drainHandoffDone() else { return }
        handoffDone(id: id)
    }

    /// The same answer from the chat's "Your turn" card, while Poki is in front.
    func handoffDoneInApp() {
        guard let id = activity.state.handoff?.id else { return }
        handoffDone(id: id)
    }

    private func handoffDone(id: String) {
        log.add("handoff", "done by the owner: \(id)")
        if id == Self.runnerPasscodeHandoff {
            // The runner's own launch: the launcher notices by itself when the runner answers.
            activity.update { $0.handoff = nil; $0.phase = runner.isRunning ? .idle : .working; $0.headline = runner.isRunning ? "Ready for the agent" : "Starting the runner" }
        } else {
            activity.update { $0.handoff = nil; $0.phase = .working; $0.headline = "Carrying on" }
            core.handoffDone(id: id)
        }
    }
    static let runnerPasscodeHandoff = "runner-passcode"

    /// What the owner is asked to do, when the model gave no words of its own.
    static func handoffWording(_ kind: PokiActivityAttributes.Handoff.Kind) -> String {
        switch kind {
        case .runnerPasscode: "The phone asks for your passcode so the runner can start"
        case .automationPasscode: "The phone asks for your passcode to allow automation"
        case .passcode: "The screen asks for your passcode"
        case .password: "The screen asks for a password"
        case .verification: "The screen asks for a verification step"
        case .payment: "The screen asks you to confirm a payment"
        case .other: "The agent cannot act on this screen, please do this step"
        }
    }

    /// Decisions an intent left in the App Group mailbox because it ran outside the app.
    func drainApprovals() async {
        for decision in ApprovalMailbox.drain() { await decide(decision) }
    }

    /// A decision from the Live Activity or its fallback notification. Restore the progress display
    /// immediately. On a Dynamic Island phone, let the island fold before PokiCore sends input so the
    /// approved tap can land in the target app. On iPad and notch phones there is no island to
    /// collapse, and awaiting resolution before the intent returns prevents RunningBoard from
    /// suspending Poki before PokiCore receives the decision.
    func decide(_ decision: ApprovalDecision) async {
        // Don’t Ask Again is the owner's word about all later steps too, so it counts for a card whose
        // approval has already ended.
        if decision.stopAsking { turnApprovalsOff() }
        // A tap on an approval that already ended (answered in the app, or timed out) does nothing.
        guard approvals.contains(where: { $0.id == decision.approvalID }) else { return }
        guard activity.state.phase != .deciding || activity.state.approval?.id != decision.approvalID else { return }
        ApprovalNotice.clear(decision.approvalID)
        lastApprovalAnswered = Date()
        log.add("approval", "\(decision.approved ? "allowed" : "denied") \(decision.approvalID) on the Live Activity\(decision.stopAsking ? ", asking off" : "")")
        activity.update { state in
            guard state.approval?.id == decision.approvalID else { return }
            state.phase = .deciding
            state.decision = decision.approved
        }
        if decision.waitForIslandCollapse, ActivityController.hasDynamicIsland() {
            try? await Task.sleep(for: .seconds(Self.islandCollapse))
        }
        core.resolveApproval(id: decision.approvalID, approved: decision.approved)
    }

    /// How long the expanded island takes to fold after a tap on its button.
    static let islandCollapse: TimeInterval = 1.5
    /// Delay before posting a fallback approval notification after a non-island Live Activity banner dismisses.
    static let nonIslandNoticeDelay: TimeInterval = 7

    /// A launcher failure as the Live Activity's content line, in English (the face words it in the
    /// system's language). The codes the launcher sends (native/launcher/src/device.rs, ddi.rs,
    /// launch.rs) have names of a few words; a failure without one gives the first part of its fix.
    /// What to do is in the app, which shows the whole fix.
    nonisolated static func problemText(code: String?, fix: String) -> String {
        let short = [
            "loopback": "Loopback Off",
            "pairing_port": "Finding Pairing Port",
            "network": "No Internet",
            "ddi_timeout": "No Internet",
            "ddi_refused": "Disk Image Outdated",
            "ddi_bad": "Fetching Disk Image",
            "pairing": "Pairing Refused",
            "handshake": "Loopback or Pairing",
            "unreachable": "Can’t Reach iPhone",
            "developer_mode": "Developer Mode Off",
            "no_cryptexd": "Check Developer Mode",
            "ios_too_old": "Update iOS",
            "runner": "Poki Runner Missing",
            "runner_blocked": "Poki Runner Didn’t Start",
        ]
        return code.flatMap { short[$0] } ?? firstPart(fix)
    }

    /// A text up to its first colon or the end of its first sentence, capitalised.
    nonisolated static func firstPart(_ text: String) -> String {
        let mark = [": ", ". "].compactMap { text.range(of: $0) }.min { $0.lowerBound < $1.lowerBound }
        let part = mark.map { String(text[..<$0.lowerBound]) } ?? text
        return part.prefix(1).uppercased() + part.dropFirst()
    }

    // MARK: Pairing

    func importPairingFile(from url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        try importPairingFile(try Data(contentsOf: url), how: "imported")
    }

    /// A pairing file as bytes: from Files, AirDrop, a `poki://pairing` link or Poki Setup on a computer.
    func importPairingFile(_ data: Data, how: String) throws {
        try Self.checkPairingFileFormat(data)
        try FileManager.default.createDirectory(at: storage.pairingFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: storage.pairingFileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        // Chosen by hand: it replaces the phone's own pairing as well.
        try? FileManager.default.removeItem(at: storage.phonePairingFileURL)
        pairingFileSeen = true
        SetupVault.storePairing(data, storage: storage)
        pairingFileSaved(at: storage.pairingFileURL)
        log.add("pairing", "pairing file \(how)")
    }

    private func pairingFileSaved(at url: URL) {
        if pairing != nil { cancelPairing() }
        setup.pairingFile = url.path
        resetPairingVerification()
        pairingNote = nil
    }

    private func resetPairingVerification() {
        pairingCheck?.cancel()
        pairingCheck = nil
        pairingTrouble = nil
        pairingVerifiedAt = nil
    }

    private static func checkPairingFileFormat(_ data: Data) throws {
        guard let record = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              isRemotePairingRecord(record) || isLockdownPairingRecord(record) else {
            throw CocoaError(.propertyListReadCorrupt)
        }
    }

    private static func isRemotePairingRecord(_ record: [String: Any]) -> Bool {
        record["identifier"] is String && (record["public_key"] as? Data)?.count == 32 && (record["private_key"] as? Data)?.count == 32
    }

    private static func isLockdownPairingRecord(_ record: [String: Any]) -> Bool {
        // Required fields in the launcher's lockdown pairing format. EscrowBag and UDID are optional.
        let identifiers = ["HostID", "SystemBUID", "WiFiMACAddress"]
        let credentials = ["DeviceCertificate", "HostCertificate", "HostPrivateKey", "RootCertificate", "RootPrivateKey"]
        return identifiers.allSatisfy { record[$0] is String } && credentials.allSatisfy { record[$0] is Data }
    }

    /// What the last pairing link or file did, for the pairing page.
    var pairingNote: String?

    /// A link that would change the relay or the pairing file waits here for the owner's answer. Any web
    /// page, message, code or app can open a `poki://` link, so such a link alone never changes either.
    struct LinkAsk: Identifiable {
        enum Kind {
            case relay(RelayAddress)
            case pairingData(Data)
            case pairingURL(URL, sha256: String)
        }
        let id = UUID()
        let kind: Kind
        /// The relay's address, or the computer the pairing file comes from.
        let host: String
    }
    private(set) var linkAsk: LinkAsk?

    /// While one link waits for the owner, another is turned away, not queued and not put in its place:
    /// the alert on screen keeps the request it shows, so Allow never applies a link the owner did not see.
    private func canAskAboutLink() -> Bool {
        guard linkAsk == nil else {
            log.add("app", "a link came while another waits for the owner; it was not used")
            return false
        }
        return true
    }

    private func ask(_ kind: LinkAsk.Kind, host: String) {
        linkAsk = LinkAsk(kind: kind, host: host)
        if case .relay = kind {
            log.add("app", "a link asks to change the relay to \(host), waiting for the owner")
        } else {
            log.add("app", "a link asks to replace the pairing file, waiting for the owner")
        }
    }

    /// The owner's answer to `linkAsk`. `id` is the request the alert showed: an answer to any other
    /// request does nothing, and there is no answer that names none.
    func answerLink(_ allow: Bool, to id: LinkAsk.ID) {
        guard let ask = linkAsk, id == ask.id else { return }
        linkAsk = nil
        guard allow else {
            log.add("app", "the owner declined the link")
            if case .relay = ask.kind { return }
            pairingNote = AppLocalization.text(LocalizedStringResource("The pairing link was not used."))
            return
        }
        switch ask.kind {
        case .relay(let address):
            log.add("relay", setRelay(address.origin.absoluteString) ? "set by link, allowed by the owner" : "link carried no relay address")
        case .pairingData(let data):
            do { try importPairingFile(data, how: "received by link") } catch { pairingNote = AppLocalization.text(LocalizedStringResource("Invalid Pairing File. \(error.localizedDescription)")) }
        case .pairingURL(let from, let sha256):
            fetchPairingFile(from: from, expected: sha256)
        }
    }

    private func fetchPairingFile(from: URL, expected: String) {
        pairingNote = AppLocalization.text(LocalizedStringResource("Fetching the pairing file from \(from.host() ?? AppLocalization.text("your computer"))…"))
        Task {
            do {
                let (data, _) = try await URLSession.shared.data(from: from)
                if SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() != expected {
                    throw NSError(domain: "poki", code: 1, userInfo: [NSLocalizedDescriptionKey: AppLocalization.text(LocalizedStringResource("the file does not match the link"))])
                }
                try importPairingFile(data, how: "fetched from \(from.host() ?? "?")")
            } catch { pairingNote = AppLocalization.text(LocalizedStringResource("Could not get the pairing file. \(error.localizedDescription)")) }
        }
    }

    enum LinkOpening: Equatable {
        case ignored
        case continueRouting
        case showSetup(SetupStep)
    }

    /// A link Poki was opened with. `poki://pairing?url=…&sha256=…` fetches a pairing file (Poki
    /// Setup serves it on the local network and shows the link as a code); `poki://pairing?data=…`
    /// carries one in base64url; `poki://setup?relay=…` sets the relay. A file URL is a pairing file
    /// opened from AirDrop or Files. Ignored links leave the current page in place.
    ///
    /// A pairing or relay link from outside Poki only asks (`linkAsk`): nothing changes until the owner
    /// allows it. `scanned` is Poki's own scanner on the pairing page, which the owner pointed at the
    /// code: that is their answer already. The other links (`chat`, `log`, `voice`, a setup step) only
    /// show a screen and need no answer.
    func open(link url: URL, scanned: Bool = false) -> LinkOpening {
        if computerPrepared, url.isFileURL || url.host() == "pairing" || url.host() == "reconnect" { return .ignored }
        if url.isFileURL {
            do { try importPairingFile(from: url) } catch { pairingNote = AppLocalization.text(LocalizedStringResource("Invalid Pairing File. \(error.localizedDescription)")) }
            try? FileManager.default.removeItem(at: url)
            return .showSetup(.pairing)
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func item(_ name: String) -> String? { items.first { $0.name == name }?.value }
        switch url.host() {
        case "activity":
            guard canReturnFromLiveActivity else { return .continueRouting }
            if inFront {
                pendingLiveActivityReturnAt = nil
                returnToTargetAppFromLiveActivity()
            } else {
                pendingLiveActivityReturnAt = Date()
            }
            return .ignored
        case "pairing":
            guard scanned || canAskAboutLink() else { return .ignored }
            if let text = item("data"), let data = Data(base64URL: text) {
                do {
                    if scanned {
                        try importPairingFile(data, how: "scanned")
                    } else {
                        try Self.checkPairingFileFormat(data)
                        pairingNote = nil
                        ask(.pairingData(data), host: "")
                    }
                } catch {
                    pairingNote = AppLocalization.text(LocalizedStringResource("Invalid Pairing File. \(error.localizedDescription)"))
                }
            } else if let from = item("url").flatMap(URL.init(string:)), ["http", "https"].contains(from.scheme?.lowercased() ?? ""), let host = from.host(), !host.isEmpty {
                // The checksum is not optional: without it a link could have Poki fetch and keep any file.
                // Poki Setup always sends it.
                if let expected = item("sha256")?.lowercased(), expected.count == 64, expected.allSatisfy(\.isHexDigit) {
                    if scanned { fetchPairingFile(from: from, expected: expected) } else { pairingNote = nil; ask(.pairingURL(from, sha256: expected), host: host) }
                } else {
                    pairingNote = AppLocalization.text(LocalizedStringResource("This pairing link is incomplete. Make a new code in Poki Setup."))
                }
            } else {
                pairingNote = AppLocalization.text(LocalizedStringResource("The pairing link carried no file."))
            }
            return .showSetup(.pairing)
        case "setup" where item("step") != nil:
            // The Live Activity's link to a setup step (pairing).
            guard let step = item("step").flatMap(SetupStep.init(rawValue:)) else { return .continueRouting }
            guard setupSteps.contains(step) else { return .ignored }
            return .showSetup(step)
        case "setup":
            // Poki Setup hands over the relay it configured (the Cloudflare proxy). The relay can see the
            // screen and act on the phone, so the link only asks. The relay already in use needs no answer.
            guard let text = item("relay") else { return .continueRouting }
            guard canAskAboutLink() else { return .ignored }
            guard let address = RelayAddress(text) else {
                log.add("relay", "link carried no relay address")
                return .continueRouting
            }
            if address != relayAddress { ask(.relay(address), host: address.origin.absoluteString) }
            return .continueRouting
        default: return .continueRouting
        }
    }

    private var pairingRecovery: UUID?

    @discardableResult
    func startPairing() async -> Bool {
        guard !computerPrepared else { return false }
        guard !pairingUnderWay, pairingRecovery == nil else { return false }
        if !loopback.isWorking {
            let retriedAfterFailure = loopbackRecovery.attemptedDuringOutage
            let pending = UUID()
            pairingRecovery = pending
            let connected = await loopbackRecovery.restore(for: .pairing)
            guard pairingRecovery == pending else { return false }
            pairingRecovery = nil
            guard connected else {
                if retriedAfterFailure {
                    pairing = .failed(LoopbackRecovery.retryHelp)
                } else if !loopbackRecovery.attemptedDuringOutage {
                    pairing = .failed(AppLocalization.text(LocalizedStringResource("Enable a local connection in Setup and wait for the connection check to pass, then try pairing again.")))
                }
                return false
            }
        }
        let attempt = UUID()
        do {
            try pairer.start(hostName: "Poki", saveTo: storage.pairingFileURL) { [weak self] event in
                Task { @MainActor in
                    guard let self, self.pairingAttempt == attempt else { return }
                    self.pairingChanged(event)
                }
            }
        } catch {
            pairing = .failed(AppLocalization.text(LocalizedStringResource("Could not start pairing. Try again.")))
            log.add("pairing", "could not start: \(error)")
            return false
        }
        pairingAttempt = attempt
        pairing = .advertising
        pairingNote = nil
        PairingNotice.clear()
        stopGuide()
        // Started now, while Poki is in front: the PIN arrives while the person is in Settings, when
        // iOS no longer lets Poki start a Live Activity.
        activity.update { $0.phase = .pairing; $0.pin = nil; $0.headline = "Pair in Settings" }
        activity.start(deviceName: deviceName)
        // The person completes pairing in Settings. Keep the listener and Bonjour publication alive
        // there, before a regular Poki session can be started. Without it (audio can be busy, as in a
        // call) pairing still starts, as it did before the keep-alive.
        // Location keeps Poki running in Settings as well (While Using is enough, started here in front).
        background.holdForPairing()
        log.add("pairing", "staying on with location (\(background.allowed ? "allowed" : "not allowed yet")) and silent audio")
        do { try pairingKeepAlive.start() }
        catch { log.add("pairing", "keep-alive did not start (\(error.localizedDescription)); iOS may stop the pairing while Settings is open") }
        if !activity.isRunning {
            let center = UNUserNotificationCenter.current()
            if await center.notificationSettings().authorizationStatus == .notDetermined, pairingAttempt == attempt {
                _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
            }
        }
        return pairingAttempt == attempt && pairingUnderWay
    }

    func cancelPairing() {
        if pairingUnderWay { log.add("pairing", "stopped") }
        pairingAttempt = nil
        PairingNotice.clear()
        pairingRecovery = nil
        pairer.cancel()
        pairingKeepAlive.stop()
        background.releasePairing()
        pairing = nil
        let state = activity.state
        let failed = state.phase == .problem && state.label == "Pairing Failed"
        guard state.phase == .pairing || (state.phase == .idle && state.headline == "Paired") || failed else { return }
        if failed { AttentionNotice.clear() }
        if !sessionOn { activity.end(dismissalPolicy: .immediate) }
        activity.update { $0.phase = .idle; $0.pin = nil; $0.headline = "Waiting for agent"; $0.event = nil }
    }

    /// Waiting for Settings or showing a PIN: the listener, Bonjour and the keep-alive are running.
    var pairingUnderWay: Bool {
        switch pairing {
        case .advertising?, .pin?: true
        default: false
        }
    }

    /// The person left the pairing step in Poki (another tab, or another step): the pairing stops at
    /// once, and with it the background keep-alive. Going to Settings is not leaving.
    func leftPairing() {
        guard pairingUnderWay || pairingRecovery != nil else { return }
        // Only a move inside Poki counts. iOS can take pages down while Poki is in the background
        // (the person is in Settings typing the code) or while it comes back; that is not leaving.
        guard inFront, UIApplication.shared.applicationState == .active, Date().timeIntervalSince(cameToFront) > 2 else {
            log.add("pairing", "pairing page went away while Poki was not in front; the pairing goes on")
            return
        }
        log.add("pairing", "cancelled: the pairing step was left")
        cancelPairing()
    }

    private func pairingChanged(_ event: PairingEvent) {
        guard pairing != event else { return }
        pairing = event
        switch event {
        case .pin(let pin):
            // The PIN goes in the Live Activity, so it is visible while the user is in Settings.
            activity.start(deviceName: deviceName)
            activity.showPairingCode(pin)
            log.add("pairing", "code ready\(activity.isRunning ? "" : " (no Live Activity: \(activity.lastError ?? "unknown reason"))")")
        case .paired(let url):
            pairingAttempt = nil
            PairingNotice.clear()
            pairingKeepAlive.stop()
            background.releasePairing()
            try? (url as NSURL).setResourceValue(URLFileProtection.completeUntilFirstUserAuthentication, forKey: .fileProtectionKey)
            setup.pairingFile = url.path
            if let data = try? Data(contentsOf: url) {
                SetupVault.storePairing(data, storage: storage)
                try? data.write(to: storage.phonePairingFileURL, options: .completeFileProtectionUntilFirstUserAuthentication)
            }
            resetPairingVerification()
            log.add("pairing", "paired on the phone")
            activity.update { $0.phase = .idle; $0.pin = nil; $0.headline = "Paired" }
            if !sessionOn {
                Task {
                    try? await Task.sleep(for: .seconds(4))
                    if !self.sessionOn, self.pairing == event, self.activity.state.phase == .idle { self.activity.end() }
                }
            }
        case .failed(let why):
            pairingAttempt = nil
            PairingNotice.clear()
            pairingKeepAlive.stop()
            background.releasePairing()
            activity.update { $0.phase = .problem; $0.pin = nil; $0.label = "Pairing Failed"; $0.headline = Self.firstPart(why) }
            if !sessionOn {
                Task {
                    try? await Task.sleep(for: .seconds(8))
                    if !self.sessionOn, self.pairing == event, self.activity.state.label == "Pairing Failed" { self.activity.end() }
                }
            }
        case .advertising: break
        }
    }

    // MARK: Setup guide

    var setupSteps: [SetupStep] { computerPrepared ? SetupStep.prepared : SetupStep.shown }

    /// The person is going to Settings for a setup step: the Live Activity shows the step and what to
    /// tap, so it stays in view there. Ended when they come back and the step is done.
    func guide(_ step: SetupStep) {
        guiding = step
        guard !sessionOn else { return }
        let steps = setupSteps
        activity.update {
            $0.phase = .setup
            $0.headline = "Setting up Poki"
            $0.guide = .init(number: (steps.firstIndex(of: step) ?? 0) + 1, count: steps.count, title: step.activityTitle)
        }
        activity.start(deviceName: deviceName)
    }

    func stopGuide() {
        guard guiding != nil else { return }
        guiding = nil
        if !sessionOn, activity.state.phase == .setup { activity.end() }
        activity.update { $0.guide = nil }
    }

    func isDone(_ step: SetupStep) -> Bool {
        switch step {
        case .runner: setup.runnerInstalled
        case .developerMode: setup.developerMode
        // A loopback that answers is the step done, whichever app provides it: one set up before Poki
        // (or by Poki Setup on a computer) has no row tapped here, and `loopbackChanged` records it.
        // Poki's own session open on the mounted image does the step's job without it (ESP-448).
        case .loopback: loopback.isWorking || hasOpenInProcessSession
        // The disk image downloads by itself (and is checked again when Poki turns on): it does not hold the step open.
        case .pairing: pairingPath != nil && pairingTrouble == nil
        case .automation: setup.uiAutomation
        // Only Always keeps Poki up without the location indicator: While Using is not set up.
        case .background: background.always
        }
    }

    var setupComplete: Bool { setupSteps.allSatisfy(isDone) }

    /// A step as Home, the tab badge and the status pill show it: the loopback's first check after
    /// launch (a connection was chosen before) counts as done until it says otherwise, so Poki shows
    /// Ready rather than Paused and a warning for the second it takes. The Setup page keeps isDone.
    func looksDone(_ step: SetupStep) -> Bool {
        if step == .loopback, loopback.state == .checking, setup.loopback != .none { return true }
        return isDone(step)
    }
    var setupLooksComplete: Bool { setupSteps.allSatisfy(looksDone) }

    func stepReadyForUse(_ step: SetupStep) -> Bool {
        step == .loopback && (canStartTasks || mountedImageStandsIn) ? true : looksDone(step)
    }

    /// The launcher hands every new task to the mounted disk image when the loopback does not answer
    /// (Poki's own session, a pairing made on this iPhone, the image mounted), so the loopback is not
    /// what keeps Poki from acting. Unlike `canStartTasks`, this still holds once that task ended and
    /// the runner stands by without `local_ddi`, and it leaves an open step elsewhere to name itself.
    var mountedImageStandsIn: Bool {
        automationPath == .inProcess && setup.loopback != .none && hasPhonePairing && imageMounted()
    }

    /// The pairing is an RPPairing record made on this iPhone, the only kind the launcher can hand to the mounted image.
    private var hasPhonePairing: Bool {
        let path = pairingPath
        if cachedPhonePairing.path == path { return cachedPhonePairing.value }
        let value = path.flatMap(Self.pairingRecord(at:)).map(Self.isRemotePairingRecord) ?? false
        cachedPhonePairing = (path, value)
        return value
    }
    var setupReadyForUse: Bool { computerPrepared || setupSteps.allSatisfy(stepReadyForUse) }

    /// A setup step is still to do. The loopback counts as done once a connection is chosen: whether it
    /// answers right now is checked live and is off whenever Poki is (the built-in connection), which is
    /// not a step left for the owner.
    var setupStepsLeft: Bool {
        setupSteps.contains { $0 == .loopback ? setup.loopback == .none : !isDone($0) }
    }

    /// Home offers Start although the loopback is not answering: the image is mounted and the
    /// pairing is Poki's own, so a new task can open Poki's session on cellular (ESP-448).
    var canStartFromHome: Bool { canStartFromHome(localDDIAvailable: diskImage.isReady && imageMounted()) }

    /// Poki can start a task: setup looks complete, or on cellular the mounted image stands in for the
    /// loopback, because the launcher already handed a task to it or Home can start one there (ESP-448).
    var canStartTasks: Bool { computerPrepared ? capabilities.canAttemptAutomation : runner.code == "local_ddi" || canStartFromHome }

    func canStartFromHome(localDDIAvailable: @autoclosure () -> Bool) -> Bool {
        if computerPrepared { return capabilities.canAttemptAutomation }
        if setupLooksComplete { return true }
        guard automationPath == .inProcess, setup.loopback != .none, !setupStepsLeft, hasPhonePairing else { return false }
        return localDDIAvailable()
    }

    /// A file the mounted developer disk image puts on the phone (the XCTest framework Poki loads).
    nonisolated static let ddiMarker = "/System/Developer/Library/Frameworks/XCUIAutomation.framework/XCUIAutomation"

    /// Whether the developer disk image is mounted now: `localDDIMounted`, or a fake in tests.
    let imageMounted: () -> Bool

    /// The developer disk image is mounted, as the launcher checks it (`ddi_marker`).
    /// Cached briefly to avoid synchronous filesystem stat calls on every SwiftUI body evaluation.
    nonisolated private static let ddiCacheLock = NSLock()
    nonisolated(unsafe) private static var ddiCache: (at: TimeInterval, mounted: Bool)?

    nonisolated static var localDDIMounted: Bool {
        let now = ProcessInfo.processInfo.systemUptime
        if let cached = ddiCacheLock.withLock({ ddiCache }), now - cached.at < 3.0 {
            return cached.mounted
        }
        var isDirectory: ObjCBool = false
        let mounted = FileManager.default.fileExists(atPath: ddiMarker, isDirectory: &isDirectory) && !isDirectory.boolValue
        ddiCacheLock.withLock { ddiCache = (now, mounted) }
        return mounted
    }

    /// Poki's own session did not open after the launcher found only the mounted image (ESP-448):
    /// what Home says instead of the loopback's trouble, which it showed before the hand-over. Nil
    /// while the session opens or is open.
    var localSessionTrouble: (text: String, opensSetup: Bool)? {
        guard sessionOn, runner.isRunning, runner.code == "local_ddi" else { return nil }
        switch inProcessSession {
        // Waiting its turn: Poki not in front, or another open asking for the passcode.
        case .idle, .closing, .opening, .open, .waitingForPasscode, .failed("open_poki_first", _), .failed("open_under_way", _):
            return nil
        case .passcodeMissed, .failed("passcode_declined", _):
            return (AppLocalization.text(LocalizedStringResource("iOS asked for the iPhone passcode to allow automation, but it was not entered. Turn Poki off and on, then enter the passcode.")), false)
        case .failed where computerPrepared:
            return (AppLocalization.text(LocalizedStringResource("Automation could not start. Check Developer Mode and UI Automation, then prepare this iPhone again with Poki Setup.")), true)
        case .failed(let code, _) where loopback.cellularOnly:
            return (AppLocalization.text(LocalizedStringResource("Poki could not open its own automation session (\(code)). Connect to Wi-Fi and try again.")), false)
        case .failed(let code, _) where runner.loopbackHandshakeDropped == true:
            return (AppLocalization.text(LocalizedStringResource("The loopback connection closed during the opening handshake, and Poki could not open its own automation session (\(code)). Check the loopback in Setup, then try again.")), true)
        case .failed(let code, _):
            return (AppLocalization.text(LocalizedStringResource("Poki could not open its own automation session (\(code)), and the loopback refused the connection. Check the loopback in Setup, then try again.")), true)
        }
    }

    /// Why the signer cannot reach the phone: the pairing comes first; on cellular the loopback it
    /// needs waits for Wi-Fi (ESP-448).
    var signerUnreachable: SelfSigner.Unreachable {
        if pairingPath == nil { return .unpaired }
        return loopback.cellularOnly && !loopback.isWorking ? .cellular : .loopback
    }

    /// On cellular a new task can still start on the mounted image; otherwise it waits for Wi-Fi.
    var cellularNeedsWiFi: Bool {
        loopback.cellularRefused && !hasOpenInProcessSession && !(automationPath == .inProcess && imageMounted())
    }

    var activityProblem: String? { activity.lastError }
    var activitiesEnabled: Bool { activity.enabled }

    // MARK: Relay and connectors

    static let noRelay = "Enter your relay’s address first in Settings › External Connections › Address. Poki has no default relay."

    /// Saves the relay address the person entered; false when it is not one. A running session moves
    /// to the new relay at once.
    func setRelay(_ text: String) -> Bool {
        guard let address = RelayAddress(text) else { return false }
        guard address != relayAddress else { return true }
        RelayAddress.setSaved(address, in: storage)
        let first = relayAddress == nil
        relayAddress = address
        log.add("relay", "address set to \(address.origin.host() ?? "?")")
        if problem == Self.noRelay { problem = nil }
        // A relay just set is on.
        if first || !relayEnabled { relayEnabled = true; storage.defaults.set(true, forKey: "relayEnabled") }
        if sessionOn {
            resumeRestingSession()
            core.stop()
            core.start(relay: address)
        }
        return true
    }

    /// The MCP address for a connector, on the person's relay; nil until a relay is set.
    func connectorURL(for secret: ConnectorSecret) -> URL? {
        relayAddress.map { identity.url(for: secret, relay: $0) }
    }

    func addConnector(name: String) -> ConnectorSecret {
        let secret = identity.addSecret(name: name)
        accessChanged()
        return secret
    }
    func revoke(_ secret: ConnectorSecret) { identity.revoke(secret); accessChanged() }
    func rename(_ secret: ConnectorSecret, to name: String) { identity.rename(secret, to: name) }
    private func accessChanged() {
        host.update(key: identity.signingKey, hashes: identity.accessHashes)
        identity.onLoaded = { [weak self] in
            guard let self else { return }
            self.host.update(key: self.identity.signingKey, hashes: self.identity.accessHashes)
            if self.sessionOn { self.core.accessChanged() }
        }
        core.accessChanged()
    }
}

/// Whether WebDriverAgent answers /status right now (2 s at most).
enum RunnerProbe {
    /// Asks the runner to shut itself down: it ends its test and exits, which takes the automation
    /// banner with it. Nothing happens when it is not running.
    static func shutdown() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        let session = URLSession(configuration: configuration)
        func send(_ method: String, _ path: String) async -> Data? {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:8100\(path)")!, timeoutInterval: 2)
            request.httpMethod = method
            return try? await session.data(for: request).0
        }
        // The shutdown request waits in WDA's queue behind a slow tree read; ending the session first
        // voids whatever is queued, so the shutdown is handled at once.
        if let status = await send("GET", "/status"),
           let json = try? JSONSerialization.jsonObject(with: status) as? [String: Any],
           let id = json["sessionId"] as? String, !id.isEmpty {
            _ = await send("DELETE", "/session/\(id)")
        }
        _ = await send("GET", "/wda/shutdown")
    }

    static func answers() async -> Bool {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:8100/status")!, timeoutInterval: 2)
        request.httpMethod = "GET"
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        guard let (_, response) = try? await URLSession(configuration: configuration).data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }
}

/// When this iPhone last started (kern.boottime, seconds): iOS asks for the passcode before the first
/// automation after each start.
enum BootClock {
    static let current: Double = {
        var boot = timeval()
        var size = MemoryLayout<timeval>.size
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        guard sysctl(&mib, 2, &boot, &size, nil, 0) == 0 else { return 0 }
        return Double(boot.tv_sec)
    }()
}

/// When automation last started: the boot it was in, and when. On iOS 27 a relaunched Poki opens
/// automation without the passcode in that boot (on the phone, 2 h after the passcode, the first open
/// answered in 2.6 s). iOS asks again 8 hours later (the passcode notice, `ActivityFace`), so past 8
/// hours after the last start the first open waits for Poki in front again.
struct AutomationAllowance: Equatable {
    let boot: Double
    let at: Date
    static let lasts: TimeInterval = 8 * 3600
    static let key = "automationAllowance"

    func covers(boot current: Double, at now: Date) -> Bool {
        boot == current && now >= at && now.timeIntervalSince(at) < Self.lasts
    }

    static var saved: AutomationAllowance? { saved(in: .live) }

    static func saved(in storage: PokiStorage = .live) -> AutomationAllowance? {
        guard let pair = storage.defaults.array(forKey: key) as? [Double], pair.count == 2 else { return nil }
        return AutomationAllowance(boot: pair[0], at: Date(timeIntervalSince1970: pair[1]))
    }

    func save(in storage: PokiStorage = .live) { storage.defaults.set([boot, at.timeIntervalSince1970], forKey: Self.key) }
}
