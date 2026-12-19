import AVFoundation
import Photos
import PhotosUI
import SwiftUI

/// The chat is the app. Before your first message it is the home page: the fog-blue ground, Poki's
/// picture at the top, one line of greeting and what you could ask. Your first message turns it into
/// the conversation: the ground sinks away and your words rise out of the message field. The top bar
/// stays where it is through all of it: the conversations on the left, Poki in the middle, a new
/// conversation on the right. An approval or a hand-over shows as a card above the message field,
/// where iOS hides the Dynamic Island while Poki is in front.
/// One-shot, session-scoped search navigation. A fresh id lets the same hit be reopened.
struct ConversationSearchJump: Equatable {
    let sessionID: String
    let entryID: UUID
    let requestID = UUID()
}

struct ChatView: View {
    @Environment(AppModel.self) private var model
    @Environment(ChatModel.self) private var chat
    var sharedDraft: Binding<String>? = nil
    var openVoice: () -> Void
    var openChatGPTSignIn: () -> Void = {}
    var openSetup: () -> Void
    var openSetupStep: (SetupStep) -> Void = { _ in }
    var openModel: () -> Void
    var searchJump: ConversationSearchJump? = nil
    var revealedSearchEntryID: UUID? = nil
    var onSearchJumpApplied: (UUID) -> Void = { _ in }
    /// Opens where the OpenAI key for Talk with Poki goes: the key's form, or Live Voice when it is off.
    var openVoiceKey: () -> Void = {}
    /// Opens the conversations (the drawer on iPhone); nil where the list is always beside the chat.
    var openThreads: (() -> Void)? = nil
    /// Opens External Agents, from the home page's hint.
    var openAgents: () -> Void = {}
    /// Opens Updates, from the home page's hint.
    var openUpdates: () -> Void = {}
    var sessionStore: SessionStore = .shared
    var shortcutStore: HomeShortcutStore = .shared

    private var voice: VoiceModel { model.voice }
    /// The taps on Poki's picture, for the bear to answer.
    @State private var pokes = 0
    /// How far Poki's picture rises from the home page into the top bar.
    @State private var flightRise: CGFloat = 0
    @State private var customizationOpen = false
    @Environment(\.bearCovered) private var bearCovered

    private func tapPoki() {
        writing = false
        adding = false
        pokes += 1
    }

    private func openCustomization() {
        customizationOpen = true
    }

    /// The message field has the keyboard.
    @State private var writing = false
    @State private var prepareTask: Task<Void, Never>?
    @State private var composerSettingsPresented = false
    /// Plus's sheet is up: apps, photos, files and connectors.
    @State private var adding = false
    @State private var scrollReplyQuestion: UUID?
    @State private var standaloneDraft = ""
    private var draft: Binding<String> { sharedDraft ?? $standaloneDraft }
    /// Taps on New Conversation on the home page, for the message field (`ComposerInputView.restarts`).
    @State private var restarts = 0
    /// The page's height, for how far your first words rise.
    @State private var pageHeight: CGFloat = 0
    @State private var shownCache = ShownEntriesCache()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @Environment(\.coveredByDrawer) private var coveredByDrawer
    @Environment(\.inDuoSplitView) private var inDuoSplitView

    private var sampleScene: String? { UserDefaults.standard.string(forKey: "pokiChat") }

    /// No message of yours yet: the page is the bear and what you could ask, not a transcript.
    private var isGreeting: Bool {
        if Self.containsSearchEntry(chat.entries, id: searchJump?.entryID ?? revealedSearchEntryID) { return false }
        guard !chat.running, !voice.isOn, voice.lines.isEmpty else { return false }
        return !chat.entries.contains(where: Self.isContent)
    }

    /// Anything but the time and Poki's own opening lines.
    private static func isContent(_ entry: ChatEntry) -> Bool {
        switch entry.kind {
        case .time, .poki: false
        default: true
        }
    }

    /// The conversation without the greeting's lines, which the home page said itself.
    private var shown: [ChatEntry] {
        shownCache.entries(from: chat.entries, revealed: searchJump?.entryID ?? revealedSearchEntryID)
    }

    private static func containsSearchEntry(_ entries: [ChatEntry], id: UUID?) -> Bool {
        guard let id else { return false }
        return entries.contains { $0.id == id }
    }

    static func transcriptEntries(_ entries: [ChatEntry], revealed: UUID?) -> [ChatEntry] {
        guard let first = entries.firstIndex(where: Self.isContent) else {
            // A greeting-only conversation normally stays on the home page. A
            // selected saved row may be shown, but no unrelated opening line.
            return entries.filter { $0.id == revealed }
        }
        return entries.enumerated().compactMap { i, entry in
            if entry.id == revealed { return entry }
            if i < first, case .poki = entry.kind { return nil }
            return entry
        }
    }

    /// The task is under way; the screenshots' sample scenes stand still in that state.
    private var live: Bool { busy || sampleScene == "setupHint" }

    /// Poki is at work (or the sample scene shows it at work): the message field offers Stop.
    private var busy: Bool {
        chat.running || ["working", "approval", "handoff", "question", "questionApps", "questionMeaning", "answered"].contains(sampleScene ?? "")
    }

    /// A newer Poki is on the channel, or downloaded and ready to install: its version, for the home
    /// page's hint. `-pokiUpdate <version>` shows the hint for the screenshots.
    private var update: String? {
        if let sample = UserDefaults.standard.string(forKey: "pokiUpdate") { return sample }
        guard sampleScene == nil else { return nil }
        if model.signer.updateNotReady, let latest = model.signer.latest { return latest.version }
        if let next = model.signer.next, next.kind == "update" { return next.version }
        return nil
    }

    /// `-pokiChat backdrop`: the home page's ground alone, to lay beside the design's rendering of it.
    private var bare: Bool { sampleScene == "backdrop" }

    /// What the core last saw of the screen, for the live task's card. A sample scene and the demo
    /// have no phone behind them: they show a drawn stand-in.
    private var shot: Image? {
        if sampleScene != nil { return SampleShot.image(dark: scheme == .dark) }
        return model.lastShot.map { Image(uiImage: $0) }
    }

    var body: some View {
        chatContent
            .environment(\.bearCovered, bearCovered || customizationOpen)
            .fullScreenCover(isPresented: $customizationOpen) {
                BearCustomizationView()
                    .environment(\.bearOutfitPreview, true)
            }
    }

    @ViewBuilder private var chatContent: some View {
        let status = PokiStatus.current(model: model, chat: chat)
        let home = isGreeting
        // The Duo's left pane can inherit a leading inset from the unfolded display.
        let homeEdges: Edge.Set = home && openThreads != nil && !coveredByDrawer && inDuoSplitView
            ? .leading : []
        ZStack {
            // The empty home page mounts no transcript (main #679): its scroll view and tracking cost
            // time on every launch and keystroke for nothing on screen.
            if !home {
                ChatTranscript(entries: shown, jump: searchJump,
                               onSearchJumpApplied: onSearchJumpApplied, typing: chat.awaitingModel, canRetry: chat.canRetry, retry: chat.retry, session: chat.sessionID,
                               live: live, waiting: !model.approvals.isEmpty || sampleScene == "approval" || chat.demoAsk != nil || chat.contextAsk != nil,
                               handedOver: model.handoffText != nil || sampleScene == "handoff",
                               plan: chat.planSteps, app: sampleScene == nil ? chat.taskApp : ChatModel.Sample.app(sampleScene),
                               shot: shot, rise: reduceMotion || !(sampleScene == nil || sampleScene == "demo") ? nil : rise,
                               waitingQuestion: chat.waitingQuestion?.id, answer: { chat.answer($0, picked: true) }, otherAnswer: { writing = true },
                               cardActions: cardActions) {
                    if let hint = currentSetupHint {
                        SetupHintLine(hint: hint, openSetupStep: openSetupStep, openSetup: openSetup, openModel: openModel)
                    }
                    LiveVoiceTranscript(voice: voice)
                }
            }
            // The home page stays in the tree while the conversation is in front, neither seen nor
            // touched, so a new conversation brings it back on the same animation.
            HomePage(home: home, writing: writing || composerSettingsPresented, rise: flightRise, sessionStore: sessionStore, shortcutStore: shortcutStore,
                     pick: { model.prepareForTask(); chat.setDraftActivity(true); draft.wrappedValue = $0; writing = true }) {
                if home, let update { UpdatePill(version: update, open: openUpdates) }
                if home, let hint = homeHint {
                    SetupHintLine(hint: hint, openSetupStep: openSetupStep, openSetup: openSetup, openModel: openModel,
                                  openAgents: openAgents, openUpdates: openUpdates)
                }
            }
            .allowsHitTesting(home)
            .accessibilityHidden(!home)
        }
        .contentShape(.rect)
        .gesture(TapGesture().onEnded { if adding { adding = false } else { writing = false } }, isEnabled: writing || adding)
        .opacity(bare ? 0 : 1)
        // The conversation passes under the top bar's floating controls through the system's soft
        // scroll edge (`topBar`), with no line under them.
        .topBar {
            if !bare {
                ChatTopBar(status: status, home: home, busy: busy, openThreads: openThreads,
                           newConversation: { if home { restarts += 1 } else { chat.newConversation() } },
                           openDetails: tapPoki, openModel: openModel, openCustomization: openCustomization)
                    .logStartupAppearance(.topBar)
            }
        }
        .bottomBar(softEdge: true) {
            if !bare { VStack(spacing: 8) {
                asks
                if chat.waitingForSplitView {
                    Label(ActivityWords.local("Waiting for Split View"), systemImage: "rectangle.split.2x1")
                        .font(.allo(.footnote)).foregroundStyle(.secondary)
                }
                if !busy, let question = chat.countedScrollQuestion {
                    if scrollReplyQuestion == question {
                        HStack {
                            Label("Replying to Poki", systemImage: "arrowshape.turn.up.left")
                            Spacer()
                            Button("New message") { scrollReplyQuestion = nil }
                        }
                        .font(.allo(.footnote))
                    } else {
                        Button {
                            scrollReplyQuestion = question
                            writing = true
                        } label: {
                            Label("Reply to Poki", systemImage: "arrowshape.turn.up.left")
                                .font(.allo(.footnote))
                        }
                        .accessibilityIdentifier("chat.counted-scroll.reply")
                    }
                }
                ComposerInputView(input: draft, focused: $writing, adding: $adding,
                                  settingsPresented: $composerSettingsPresented, running: busy,
                                  answering: chat.waitingQuestion?.other == true,
                                  waitingForAnswer: chat.waitingQuestion != nil,
                                  progress: progress, restarts: restarts, conversationID: chat.sessionID,
                                  send: { text, attachments in
                                      let reply = scrollReplyQuestion == chat.countedScrollQuestion ? scrollReplyQuestion : nil
                                      scrollReplyQuestion = nil
                                      chat.send(text, attachments: attachments, replyingTo: reply)
                                  }, stop: chat.stop, openVoice: openVoice, openChatGPTSignIn: openChatGPTSignIn, openVoiceKey: openVoiceKey,
                                  openModel: openModel, onDraftActivityChanged: { chat.setDraftActivity($0) },
                                  noticeHeight: max(120, pageHeight * 0.6))
                    .logStartupAppearance(.composer)
            }
            .padding(.horizontal, 18).padding(.top, 6).padding(.bottom, 10)
            .frame(maxWidth: 720) }
        }
        .background { HomeBackdrop(home: home, working: busy, frozen: bare, paused: writing || voice.isOn) }
        .overlayPreferenceValue(PicturePlaceKey.self) { anchors in
            GeometryReader { proxy in
                if !bare {
                    PokiFlight(status: status, home: home, writing: writing, places: anchors.mapValues { proxy[$0] }, pokes: pokes,
                               tap: tapPoki, openModel: openModel, openCustomization: openCustomization, travel: { flightRise = $0 })
                }
            }
        }
        // While you talk with Poki: its light along the bottom edge, over the page, following the talk.
        .overlay {
            ZStack {
                if let talk = voice.talkState, !talk.isFailed {
                    TalkEdgeGlow(strength: talk.glow).transition(.opacity)
                }
            }
            .animation(TalkMotion.glow, value: voice.talkState)
        }
        #if DEBUG
        .overlay(alignment: .top) { ComposerDraftCleanupControl() }
        #endif
        // The bear says hi as a talk begins.
        .onChange(of: voice.isOn) { _, on in if on { pokes += 1 } }
        .onChange(of: writing) { _, focused in
            prepareTask?.cancel()
            prepareTask = nil
            FramePacingProbe.shared.markPhase(focused ? "composer_focused" : "composer_unfocused")
            guard focused else { return }
            // Defer runner warm-up until the keyboard slide-up spring settles so frame 0 stays hitch-free.
            prepareTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled, writing else { return }
                model.prepareForTask()
            }
        }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { pageHeight = $0 }
        .animation(.snappy, value: voice.isOn)
        .animation(.snappy, value: model.approvals.first?.id)
        .animation(.snappy, value: model.handoffText)
        .animation(.snappy, value: chat.demoAsk?.id)
        .ignoresSafeArea(.container, edges: homeEdges)
        .animation(.snappy, value: chat.contextAsk?.id)
        .toolbar(.hidden, for: .navigationBar)
        .onChange(of: chat.running) { was, now in
            if was, !now, endedWell { DoneLinger.shared.celebrate() }
        }
        .onChange(of: MessageFieldAsk.shared.pending, initial: true) { if MessageFieldAsk.shared.take() { writing = true } }
    }

    /// A result card's taps: select an item, or send a button's sentence as your message.
    private var cardActions: ResultCardActions {
        let chat = chat
        return ResultCardActions(busy: busy, choose: { chat.choose($1, on: $0) }, say: { chat.send($0) })
    }

    /// How far your first words rise: from the message field to their place under the top bar.
    private var rise: CGFloat { max(120, pageHeight - 240) }

    // MARK: What waits for you

    /// The step waiting for your answer, or the hand-over, above the message field.
    @ViewBuilder private var asks: some View {
        if sampleScene == "approval" {
            let sample = ChatModel.Sample.approval
            ApprovalAskCard(title: sample.question, expires: sample.expires, answer: { _ in }, stopAsking: {})
        } else if sampleScene == "handoff" {
            TurnCard(text: Self.local(AppModel.handoffWording(.passcode)), done: {})
        } else if let ask = chat.demoAsk {
            ApprovalAskCard(title: ChatModel.Sample.demoApproval.question, expires: ask.expires, answer: chat.answerDemo)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if let ask = chat.contextAsk {
            ApprovalAskCard(title: AppLocalization.text(LocalizedStringResource("Share This From Screen History?")), expires: ask.expires,
                            answer: { approved in chat.answerContext(approved) })
                .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if let approval = model.approvals.first {
            ApprovalAskCard(title: approval.question, expires: approval.expires,
                            answer: { approved in model.resolve(approval, approved: approved) },
                            stopAsking: approval.offersStopAsking ? { model.stopAsking(approval) } : nil)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        } else if model.passcodeHint {
            Label(Self.local(AppModel.handoffWording(.automationPasscode)), systemImage: "lock")
                .font(.allo(.callout)).padding(12)
                .frame(maxWidth: .infinity)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                .accessibilityIdentifier("session.passcode")
        } else if model.preparingPhone {
            HStack(spacing: 8) {
                ProgressView()
                Text("Preparing")
            }
            .font(.allo(.callout)).padding(8)
            .accessibilityIdentifier("session.preparing")
        } else if let text = model.handoffText {
            TurnCard(text: Self.local(text), done: model.handoffDoneInApp)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    /// The app's own hand-over wordings in the phone's language; the model's own words as they are.
    private static func local(_ text: String) -> String {
        AppLocalization.bundle.localizedString(forKey: text, value: text, table: nil)
    }

    /// How far the task is, for the ring around Stop: the finished steps out of the model's plan, or
    /// out of the steps so far when it published none.
    private var progress: Double? {
        guard busy else { return nil }
        for entry in chat.entries.reversed() {
            switch entry.kind {
            case .plan(let steps):
                let total = max(chat.planSteps?.count ?? 0, steps.count)
                return total > 0 ? Double(steps.filter { $0.state == .done }.count) / Double(total) : nil
            case .you, .request: return nil
            default: continue
            }
        }
        return nil
    }

    /// The task that just ended went through: its last steps hold no failure and it did not end on a problem.
    private var endedWell: Bool {
        for entry in chat.entries.reversed() {
            switch entry.kind {
            case .note(.problem): return false
            case .plan(let steps):
                return entry.stopped != true && entry.interrupted != true && entry.failed != true && entry.saveFailed != true
                    && !steps.contains { $0.state == .failed }
            case .you, .request: return false
            default: continue
            }
        }
        return false
    }

    /// When a setup step or model account keeps Poki from acting, the chat shows one grey line and a
    /// link straight to that item (ESP-174 board "C1 Chat setup hint").
    private var currentSetupHint: SetupIssueHint? {
        if sampleScene == "setupHint" {
            return SetupIssueHint(
                message: AppLocalization.text(LocalizedStringResource("Poki can’t tap Send yet: UI Automation is off.")),
                link: AppLocalization.text(LocalizedStringResource("Turn On UI Automation ›")),
                target: .step(.automation)
            )
        }
        guard sampleScene == nil else { return nil }
        return SetupIssueHint.first(model: model)
    }

    private var homeHint: SetupIssueHint? {
        sampleScene == nil ? SetupIssueHint.homeLine(model: model) : currentSetupHint
    }
}

extension View {
    /// The message field's place on the bottom edge: a safe-area bar on iOS 26 (the conversation fades
    /// under it, as under the system's bars), an inset before it.
    @ViewBuilder func bottomBar<Bar: View>(softEdge: Bool = false, @ViewBuilder _ bar: () -> Bar) -> some View {
        if #available(iOS 26.0, *) {
            safeAreaBar(edge: .bottom, spacing: 0) { bar().glassGroup(spacing: 8) }
                .scrollEdgeEffectStyle(softEdge ? .soft : .automatic, for: .bottom)
                .overlayPreferenceValue(MentionFloatKey.self) { MentionFloatLayer(float: $0) }
        } else {
            safeAreaInset(edge: .bottom, spacing: 0) { bar() }
                .overlayPreferenceValue(MentionFloatKey.self) { MentionFloatLayer(float: $0) }
        }
    }

    /// A page's own top bar (the chat's, the conversations'): a safe-area bar on iOS 26, so what
    /// scrolls passes under it through the system's soft scroll edge, as under the system's bars; an
    /// inset before it. The bar draws no ground of its own: a ground would cover the edge effect and
    /// leave a hard line where it ends.
    @ViewBuilder func topBar<Bar: View>(@ViewBuilder _ bar: () -> Bar) -> some View {
        if #available(iOS 26.0, *) {
            safeAreaBar(edge: .top, spacing: 0) { bar() }.softTopEdge()
        } else {
            safeAreaInset(edge: .top, spacing: 0) { bar() }
        }
    }

    /// The one place the top scroll edge's style is set, for every scroll view under this view: the
    /// system's soft edge, a blur that thins out from the bar down, on iOS 26 and later. `automatic`
    /// leaves the style to the system, which may draw the hard edge, a nearly opaque band with a
    /// straight line under it (Apple's `ScrollEdgeEffectStyle`). Nothing before iOS 26.
    @ViewBuilder func softTopEdge() -> some View {
        if #available(iOS 26.0, *) { scrollEdgeEffectStyle(.soft, for: .top) } else { self }
    }

    /// Marks the bear Poki's profile zooms out of.
    @ViewBuilder func profileSource(_ namespace: Namespace.ID?, id: String = "poki") -> some View {
        if let namespace { matchedTransitionSource(id: id, in: namespace) } else { self }
    }
}

/// A setup or account issue surfaced inline in the chat, with a direct link to the exact item.
struct SetupIssueHint: Equatable {
    enum Target: Equatable {
        case step(SetupStep)
        case model
        case setup
        /// Agents and Relay (Home only).
        case agents
        /// Health › Updates, where the renewed build installs (Home only).
        case updates
    }
    var message: String
    var link: String
    var target: Target

    /// Runner or pairing failure from the launcher (#78 failure codes: `unreachable` "Can't Reach iPhone",
    /// `handshake`, `pairing`, `developer_mode`, `no_cryptexd`, `runner_blocked`, `runner`, `loopback`).
    @MainActor static func runnerIssue(model: AppModel) -> SetupIssueHint? {
        if let trouble = model.pairingTrouble {
            return SetupIssueHint(
                message: AppLocalization.text(LocalizedStringResource("The phone no longer accepts Poki’s pairing (\(trouble)). Pair again in Setup, it takes a minute.")),
                link: AppLocalization.text(LocalizedStringResource("Pair This iPhone ›")),
                target: .step(.pairing)
            )
        }
        let runner = model.runner
        if runner.state == "failed" || model.servicesSilent {
            let code = runner.code ?? (model.servicesSilent ? "handshake" : nil)
            let headline = AppModel.problemText(code: code, fix: runner.fix ?? "Can’t Reach iPhone")
            let localizedHeadline = AppLocalization.bundle.localizedString(forKey: headline, value: headline, table: "LiveActivity")
            let rawFix = runner.fix ?? ""
            let detail = rawFix.isEmpty
                ? localizedHeadline
                : AppLocalization.bundle.localizedString(forKey: rawFix, value: rawFix, table: nil)
            let message = detail.contains(localizedHeadline) ? detail : "\(localizedHeadline): \(detail)"
            switch code {
            case "unreachable", "handshake", "loopback":
                return SetupIssueHint(
                    message: message,
                    link: AppLocalization.text(LocalizedStringResource("Turn On Local Connection ›")),
                    target: .step(.loopback)
                )
            case "pairing":
                return SetupIssueHint(
                    message: message,
                    link: AppLocalization.text(LocalizedStringResource("Pair This iPhone ›")),
                    target: .step(.pairing)
                )
            case "developer_mode", "no_cryptexd":
                return SetupIssueHint(
                    message: message,
                    link: AppLocalization.text(LocalizedStringResource("Turn On Developer Mode ›")),
                    target: .step(.developerMode)
                )
            case "runner_blocked":
                return SetupIssueHint(
                    message: message,
                    link: AppLocalization.text(LocalizedStringResource("Turn On UI Automation ›")),
                    target: .step(.automation)
                )
            case "runner":
                return SetupIssueHint(
                    message: message,
                    link: AppLocalization.text(LocalizedStringResource("Install Poki Runner ›")),
                    target: .step(.runner)
                )
            default:
                return SetupIssueHint(
                    message: message,
                    link: AppLocalization.text(LocalizedStringResource("Open Setup ›")),
                    target: .setup
                )
            }
        }
        return nil
    }

    /// Steps count as `AppModel.stepReadyForUse` shows them, so a configured loopback check in flight
    /// or an active local session does not flash an off hint.
    @MainActor static func first(model: AppModel) -> SetupIssueHint? {
        if let runnerHint = runnerIssue(model: model) {
            return runnerHint
        }
        if let localHint = localSessionIssue(model: model) {
            return localHint
        }
        if !model.setupReadyForUse {
            for step in SetupStep.shown where !model.stepReadyForUse(step) {
                switch step {
                case .runner:
                    return SetupIssueHint(
                        message: AppLocalization.text(LocalizedStringResource("Poki can’t act yet: Poki Runner isn’t installed.")),
                        link: AppLocalization.text(LocalizedStringResource("Install Poki Runner ›")),
                        target: .step(.runner)
                    )
                case .developerMode:
                    return SetupIssueHint(
                        message: AppLocalization.text(LocalizedStringResource("Poki can’t act yet: Developer Mode is off.")),
                        link: AppLocalization.text(LocalizedStringResource("Turn On Developer Mode ›")),
                        target: .step(.developerMode)
                    )
                case .loopback:
                    return SetupIssueHint(
                        message: AppLocalization.text(LocalizedStringResource("Poki can’t connect yet: Local Connection is off.")),
                        link: AppLocalization.text(LocalizedStringResource("Turn On Local Connection ›")),
                        target: .step(.loopback)
                    )
                case .pairing:
                    return SetupIssueHint(
                        message: AppLocalization.text(LocalizedStringResource("Poki can’t act yet: this iPhone isn’t paired.")),
                        link: AppLocalization.text(LocalizedStringResource("Pair This iPhone ›")),
                        target: .step(.pairing)
                    )
                case .automation:
                    return SetupIssueHint(
                        message: AppLocalization.text(LocalizedStringResource("Poki can’t tap Send yet: UI Automation is off.")),
                        link: AppLocalization.text(LocalizedStringResource("Turn On UI Automation ›")),
                        target: .step(.automation)
                    )
                case .background:
                    return SetupIssueHint(
                        message: AppLocalization.text(LocalizedStringResource("Poki can’t stay on in the background yet.")),
                        link: AppLocalization.text(LocalizedStringResource("Turn On Background ›")),
                        target: .step(.background)
                    )
                }
            }
        }
        if !ModelKeys.hasUsableKey {
            return SetupIssueHint(
                message: AppLocalization.text(LocalizedStringResource("Poki needs a model account before it can reply.")),
                link: AppLocalization.text(LocalizedStringResource("Add an Account ›")),
                target: .model
            )
        }
        return nil
    }

    /// Poki's own session did not open on the mounted image (ESP-448).
    @MainActor static func localSessionIssue(model: AppModel) -> SetupIssueHint? {
        model.localSessionTrouble.map { SetupIssueHint(message: $0.text, link: AppLocalization.text(LocalizedStringResource("Open Setup ›")), target: .setup) }
    }
}

extension SetupIssueHint {
    /// The home page's line. In the last two days of signing it says Poki stops opening (main's home
    /// warning, ESP-222): after what keeps the current task from running, ahead of open setup steps.
    @MainActor static func homeLine(model: AppModel) -> SetupIssueHint? {
        if let now = runnerIssue(model: model) ?? localSessionIssue(model: model) { return now }
        if let warning = ExpiryWarning(expiry: model.signer.expiry) {
            return SetupIssueHint(message: AppLocalization.text(LocalizedStringResource("Poki’s signing ends soon")) + "\n" + warning.message,
                                  link: AppLocalization.text(LocalizedStringResource("Open Updates ›")), target: .updates)
        }
        return first(model: model) ?? relayIssue(model: model)
    }

    /// The conversations drawer's reminder row (ESP-321): what main's two tab dots said, one problem at
    /// a time, in the home line's order. A runner or pairing failure, then the last two days of signing,
    /// then an open setup step (Setup's dot), then no chat account, then the relay offline (the Agents
    /// dot). The chat doesn't show the relay: it needs no relay to reply.
    @MainActor static func home(model: AppModel) -> SetupIssueHint? {
        homeLine(model: model)
    }

    /// The relay is offline, so agents can't reach this iPhone (main's Agents dot and its "Relay
    /// offline" row). Not shown while the relay is off or connecting.
    @MainActor static func relayIssue(model: AppModel) -> SetupIssueHint? {
        guard model.relayStatus.isOffline else { return nil }
        return SetupIssueHint(
            message: AppLocalization.text(LocalizedStringResource("MCP Relay is offline: agents can’t reach this iPhone.")),
            link: AppLocalization.text(LocalizedStringResource("External Connections ›")),
            target: .agents
        )
    }
}

/// One grey line and a blue direct link under the bubbles (ESP-174 board "C1 Chat setup hint").
struct SetupHintLine: View {
    var hint: SetupIssueHint
    var openSetupStep: (SetupStep) -> Void
    var openSetup: () -> Void
    var openModel: () -> Void
    var openAgents: () -> Void = {}
    var openUpdates: () -> Void = {}
    var sessionStore: SessionStore = .shared
    var shortcutStore: HomeShortcutStore = .shared

    var body: some View {
        VStack(spacing: 2) {
            Text(verbatim: hint.message)
                .font(.allo(.footnote))
                .foregroundStyle(Color(.secondaryLabel))
                .multilineTextAlignment(.center)
            Button {
                switch hint.target {
                case .step(let step): openSetupStep(step)
                case .model: openModel()
                case .setup: openSetup()
                case .agents: openAgents()
                case .updates: openUpdates()
                }
            } label: {
                Text(verbatim: hint.link)
                    .font(.allo(.footnote, .semibold))
                    .foregroundStyle(Tint.blueText)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("chat.setupHintLink")
        }
        .padding(.horizontal, 24)
        .padding(.top, 6)
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity)
    }
}

/// The bubbles of one conversation: an in-app chat, a hand-off from an outside agent, or an outside
/// agent's own steps (grey lines). Used by the chat and by a saved session.
/// Brings a row that has just been written up from `distance` below its place: your first words,
/// rising out of the message field into their bubble (spring: response 0.45, damping 0.85, from
/// 40 ms). A row that was already there when the page opened just stands in its place.
private struct RiseIn: ViewModifier {
    var distance: CGFloat
    @State private var up: Bool

    init(distance: CGFloat?, born: Date) {
        self.distance = distance ?? 0
        _up = State(initialValue: distance == nil || Date().timeIntervalSince(born) > 1)
    }

    func body(content: Content) -> some View {
        content
            .opacity(up ? 1 : 0)
            .animation(HomeMotion.paced(.easeOut(duration: 0.12).delay(0.04)), value: up)
            .offset(y: up ? 0 : distance)
            .animation(HomeMotion.paced(.spring(response: 0.45, dampingFraction: 0.85).delay(0.04)), value: up)
            .onAppear { up = true }
    }
}

/// Group facts are shared by all plan cards for one request, including browser visits after a card.
struct TranscriptLayout {
    struct Row: Identifiable {
        let id: UUID
        let index: Int
        let group: Int
        let startsRun: Bool
    }

    struct Group {
        var title: String?
        var asker: String?
        var usedBrowser = false
    }

    struct AnimationKey: Equatable {
        var count: Int
        var lastID: UUID?
        var stepCount: Int?
        var stepState: PlanStep.State?
        var questionState: ChatQuestion.State?
    }

    private(set) var rows: [Row] = []
    private(set) var groups = [Group()]
    private(set) var lastSent: UUID?
    private(set) var lastOutgoing: UUID?
    private(set) var lastIncoming: UUID?
    private(set) var lastPlan: UUID?
    private(set) var animationKey: AnimationKey

    init(_ entries: some RandomAccessCollection<ChatEntry>) {
        animationKey = AnimationKey(count: entries.count, lastID: entries.last?.id)
        rows.reserveCapacity(entries.count)
        var previousSide: Bool?
        var afterSeparator = false
        for (index, entry) in entries.enumerated() {
            let incoming = entry.isPoki
            let startsRun = afterSeparator || previousSide.map { $0 != incoming } == true
            switch entry.kind {
            case .you(let title, _):
                groups.append(Group(title: title))
                lastSent = entry.id
                lastOutgoing = entry.id
            case .request(let title, let from):
                groups.append(Group(title: title, asker: from))
                lastOutgoing = entry.id
            case .answer:
                lastSent = entry.id
                lastOutgoing = entry.id
            case .browser:
                groups[groups.count - 1].usedBrowser = true
            case .plan(let steps):
                lastPlan = entry.id
                animationKey.stepCount = steps.count
                animationKey.stepState = steps.last?.state
            case .question(let question):
                animationKey.questionState = question.state
            default: break
            }
            if incoming { lastIncoming = entry.id }
            rows.append(Row(id: entry.id, index: index, group: groups.count - 1, startsRun: startsRun))
            switch entry.kind {
            case .note: break
            case .time, .step: afterSeparator = true
            default:
                previousSide = incoming
                afterSeparator = false
            }
        }
    }
}

/// Caches the filtered transcript array so identical `chat.entries` buffers preserve array identity
/// and keep `TranscriptLayoutCache.isTriviallyIdentical` hitting across unrelated view updates.
final class ShownEntriesCache {
    private var source: [ChatEntry] = []
    private var revealed: UUID?
    private var hasCached = false
    private var cached: [ChatEntry] = []

    func entries(from entries: [ChatEntry], revealed: UUID?) -> [ChatEntry] {
        if hasCached, self.revealed == revealed, source.isTriviallyIdentical(to: entries) {
            return cached
        }
        source = entries
        self.revealed = revealed
        hasCached = true
        cached = ChatView.transcriptEntries(entries, revealed: revealed)
        return cached
    }
}

private final class TranscriptLayoutCache {
    private var entries: [ChatEntry] = []
    private var cached = TranscriptLayout([])

    func layout(for entries: [ChatEntry]) -> TranscriptLayout {
        if !self.entries.isTriviallyIdentical(to: entries) {
            self.entries = entries
            cached = TranscriptLayout(entries)
        }
        return cached
    }
}

private final class TranscriptScrollGeometry {
    var frame = ChatFollow.Frame.zero
}

struct ChatTranscript<Footer: View>: View {
    var entries: [ChatEntry]
    var jump: ConversationSearchJump? = nil
    var onSearchJumpApplied: (UUID) -> Void = { _ in }
    var typing = false
    var canRetry = false
    var retry: () -> Void = {}
    /// The run these entries belong to, for the details of its steps (the Activity Log's session).
    var session: String? = nil
    /// The conversation's task is under way: its last plan is the live task card.
    var live = false
    /// A step of it waits for your answer, or the phone is handed back to you.
    var waiting = false
    var handedOver = false
    /// The live task's whole plan, when the model published it, and the app it is in.
    var plan: [String]? = nil
    var app: String? = nil
    /// What the core last saw of the screen, for the live task's card.
    var shot: Image? = nil
    /// The task's name and who asked, for a task no message in this conversation asked for (an outside
    /// agent's own steps).
    var taskTitle: String? = nil
    var taskAsker: String? = nil
    /// How far your first words rise out of the message field when they open the conversation
    /// (the chat only); nil where a first message just appears.
    var rise: CGFloat? = nil
    /// The question the task under way waits on, and what its options and Other Answer do.
    var waitingQuestion: String? = nil
    var answer: (String) -> Void = { _ in }
    var otherAnswer: () -> Void = {}
    /// What a result card can do here; nil where the conversation is only shown.
    var cardActions: ResultCardActions? = nil
    @ViewBuilder var footer: () -> Footer

    /// Your first message is all there is: its bubble rises from the message field, and Poki's dots
    /// wait until the page has changed (600 ms, ESP-376).
    private var opening: Bool { rise != nil && entries.count <= 2 }

    @State private var position = ScrollPosition(idType: UUID.self)
    @State private var follow = ChatFollow.newest
    @State private var visibleSearchEntries: Set<UUID> = []
    @State private var finishedSearchJump: UUID?

    private var seekingSearchEntry: Bool {
        guard let jump else { return false }
        return finishedSearchJump != jump.requestID
    }

    private var tracksScroll: Bool { !entries.isEmpty || typing || canRetry || live || Footer.self != EmptyView.self }

    @State private var layoutCache = TranscriptLayoutCache()
    @State private var scrollGeometry = TranscriptScrollGeometry()

    var body: some View {
        let layout = layoutCache.layout(for: entries)
        ScrollView {
            // Keep LazyVStack full-width at x = 0 so `.scrollTargetLayout()` has zero leading inset;
            // each child applies the 16 pt horizontal padding and 720 pt centered reading column.
            LazyVStack(spacing: 4) {
                Spacer(minLength: 0)
                ForEach(layout.rows) { item in
                    row(entries[item.index], item: item, layout: layout)
                        .padding(.horizontal, 16)
                        .frame(maxWidth: 720)
                        .frame(maxWidth: .infinity)
                        .id(item.id)
                        .accessibilityIdentifier("chat.entry.\(item.id)")
                }
                if typing {
                    HStack { TypingBubble(); Spacer(minLength: .messageInsetPadding) }
                        .padding(.top, 10)
                        .transition(opening ? .opacity.animation(HomeMotion.paced(.easeOut(duration: 0.15).delay(0.56)))
                                            : .opacity.combined(with: .scale(scale: 0.8, anchor: .bottomLeading)))
                        .padding(.horizontal, 16)
                        .frame(maxWidth: 720)
                        .frame(maxWidth: .infinity)
                }
                if canRetry {
                    Button("Try Again", systemImage: "arrow.clockwise", action: retry)
                        .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.small).tint(Color(.label))
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4).padding(.bottom, 6)
                        .padding(.horizontal, 16)
                        .frame(maxWidth: 720)
                        .frame(maxWidth: .infinity)
                }
                Group { footer() }
                    .padding(.horizontal, 16)
                    .frame(maxWidth: 720)
                    .frame(maxWidth: .infinity)
            }
            .scrollTargetLayout()
            .padding(.top, 12).padding(.bottom, 10)
            .frame(maxWidth: .infinity)
            .animation(PlanMotion.enter, value: layout.animationKey)
            .animation(.easeOut(duration: 0.2), value: typing)
        }
        // Opens at the newest message; a short chat starts under the top bar, as the boards draw it
        // (ESP-376). A frame fixed to the screen's height here cut off everything above it.
        .scrollPosition($position)
        // No vertical scroll bar: dragging the drawer open and back moves the whole chat, and the bar
        // the drag's vertical part showed could stay on the screen as a grey line over the messages.
        // The newest button below brings you back down.
        .scrollIndicators(.hidden, axes: .vertical)
        .defaultScrollAnchor(.bottom)
        .defaultScrollAnchor(.top, for: .alignment)
        // At the newest message, every reply, step, card and keyboard keeps it in view; read back and
        // nothing moves under you (ESP-468). The bottom anchor alone did neither: a new conversation,
        // still shorter than the screen, stayed at its top while the keyboard and the approval card
        // covered its task card, and a reader further up was dragged down by every reply.
        .defaultScrollAnchor(tracksScroll && follow != .reading && !seekingSearchEntry ? .bottom : nil, for: .sizeChanges)
        .onScrollTargetVisibilityChange(idType: UUID.self, threshold: 0.1) { ids in
            visibleSearchEntries = Set(ids)
        }
        .onScrollGeometryChange(for: ChatFollow.Frame.self, of: ChatFollow.Frame.init) { old, new in
            scrollGeometry.frame = new
            // The keyboard and navigation transition can resize the transcript
            // while an exact-message jump is still settling. Do not follow the
            // bottom in competition with that one-shot request.
            guard tracksScroll, !seekingSearchEntry else { return }
            let next = follow.after(old, new)
            follow = next.follow
            if next.scroll { scrollToBottom(in: new) }
        }
        // Your finger stops the chat on its way down to the newest: from there on you are reading.
        .onScrollPhaseChange { _, phase, context in
            guard tracksScroll else { return }
            if phase == .interacting, seekingSearchEntry, let jump {
                // Once the reader takes over, never fight their gesture.
                finishedSearchJump = jump.requestID
                follow = .reading
                return
            }
            if phase == .interacting, follow == .reaching, !ChatFollow.Frame(context.geometry).atEnd { follow = .reading }
        }
        .task(id: jump) {
            // Only read the exact saved entry; never create or send a new action.
            guard let jump, entries.contains(where: { $0.id == jump.entryID }) else { return }
            await Task.yield()
            guard !Task.isCancelled, finishedSearchJump != jump.requestID else { return }
            follow = .reading
            // SwiftUI can accept scrollTo before the new transcript is laid out.
            // Confirm the real target enters the viewport before acknowledging
            // the jump, with bounded retries only during the transition.
            for _ in 0..<12 {
                guard !Task.isCancelled, finishedSearchJump != jump.requestID else { return }
                position.scrollTo(id: jump.entryID, anchor: .center)
                do { try await Task.sleep(for: .milliseconds(125)) }
                catch { return }
                guard !Task.isCancelled, finishedSearchJump != jump.requestID else { return }
                if visibleSearchEntries.contains(jump.entryID) {
                    finishedSearchJump = jump.requestID
                    onSearchJumpApplied(jump.requestID)
                    return
                }
            }
            // Leave the request unacknowledged if the target never appeared.
            // Stop retrying so normal reading and subsequent sends still work.
            finishedSearchJump = jump.requestID
        }
        .onChange(of: layout.lastSent) { _, sent in
            if sent != nil, !seekingSearchEntry { toNewest(animated: false) }
        }
        // Reserve the scroll-to-bottom button's height in the bottom bar while reading back so it
        // never sits over a result card's action button.
        .bottomBar(softEdge: true) {
            if follow == .reading {
                NewestButton { toNewest(animated: true) }
                    .padding(.top, 4)
                    .padding(.bottom, 10)
                    .frame(maxWidth: .infinity)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.25), value: follow)
        .scrollDismissesKeyboard(.interactively)
    }

    private func scrollToBottom(in frame: ChatFollow.Frame) {
        guard frame.visible > 0 else { return }
        // Scroll by explicit coordinates instead of `scrollTo(edge: .bottom)`, which shifts
        // `contentOffset.x` to LazyVStack's leading inset under `.scrollTargetLayout()`.
        position.scrollTo(x: 0, y: frame.bottomY)
    }

    private func toNewest(animated: Bool) {
        follow = .reaching
        let frame = scrollGeometry.frame
        if animated {
            withAnimation(.snappy(duration: 0.35)) { scrollToBottom(in: frame) }
        } else {
            scrollToBottom(in: frame)
        }
    }

    @ViewBuilder private func row(_ entry: ChatEntry, item: TranscriptLayout.Row, layout: TranscriptLayout) -> some View {
        let i = item.index
        switch entry.kind {
        case .time(let date):
            Text(ChatTime.header(date))
                .font(.allo(.caption)).foregroundStyle(Color(.secondaryLabel))
                .padding(.bottom, 6).frame(maxWidth: .infinity)
        case .you(let text, let delivered):
            let last = item.id == layout.lastOutgoing
            VStack(alignment: .trailing, spacing: 4) {
                if let pictures = entry.attachments {
                    HStack(spacing: 6) {
                        ForEach(Array(pictures.enumerated()), id: \.offset) { _, data in AttachmentThumb(data: data, side: 96) }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text("^[\(pictures.count) attachment](inflect: true)"))
                }
                if let documents = entry.textDocuments {
                    ForEach(Array(documents.enumerated()), id: \.offset) { _, document in
                        ChatTextDocumentChip(document: document)
                    }
                }
                if !text.isEmpty { MessageBubble(direction: .outgoing, text: text, tail: last) }
                if last, delivered {
                    Text("Delivered").font(.allo(.caption2, .medium)).foregroundStyle(Color(.secondaryLabel))
                        .padding(.horizontal, 4).padding(.bottom, 4)
                        .transition(.opacity)
                }
            }
            .padding(.top, item.startsRun ? 8 : 0)
            // Your first words rise out of the message field on their own spring. Not as a transition:
            // the list's spring for new rows took a transition over and threw the bubble 40 points
            // past its place.
            .modifier(RiseIn(distance: i <= 1 ? rise : nil, born: entry.at))
            .transition(rise != nil && i <= 1 ? .identity : .move(edge: .bottom).combined(with: .opacity))
        case .request(let text, let from):
            // A guest's request: who asked and how above it, and the ink bubble that sets it apart from
            // your grey one. Every request comes through ask_poki, an MCP tool.
            VStack(alignment: .trailing, spacing: 5) {
                if item.startsRun || i == 0 {
                    Text("\(from) asked over MCP").font(.allo(.caption2, .medium)).foregroundStyle(Color(.secondaryLabel)).padding(.trailing, 4)
                }
                MessageBubble(direction: .guest, text: text, tail: item.id == layout.lastOutgoing)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.top, item.startsRun ? 8 : 0)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        case .poki(let text):
            MessageBubble(direction: .incoming, text: text, tail: item.id == layout.lastIncoming)
                .padding(.top, item.startsRun ? 8 : 0)
                .transition(PlanMotion.stepTransition)
        case .question(let question):
            // The options can be tapped only while this question is the active waiting question.
            let open = question.state == .asking && waitingQuestion == question.id
            QuestionCard(question: question, open: open, tail: item.id == layout.lastIncoming, answer: answer, other: otherAnswer)
                .padding(.top, item.startsRun ? 10 : 0)
                .transition(PlanMotion.stepTransition)
        case .answer(let text):
            // Your answer to Poki's question: your bubble, marked as an answer.
            VStack(alignment: .trailing, spacing: 4) {
                MessageBubble(direction: .outgoing, text: text, tail: item.id == layout.lastOutgoing)
                Text("Answered").font(.caption2.weight(.medium)).foregroundStyle(Color(.secondaryLabel))
                    .padding(.horizontal, 4).padding(.bottom, 8)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.top, item.startsRun ? 10 : 0)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        case .plan(let steps):
            let group = layout.groups[item.group]
            let current = live && entry.ended == nil && item.id == layout.lastPlan
            TaskCard(title: entry.title ?? group.title ?? taskTitle ?? AppLocalization.text(LocalizedStringResource("Task")), steps: steps,
                     state: TaskCardState(steps: steps, live: current, waiting: waiting, handedOver: handedOver,
                                          stopped: entry.stopped == true, saveFailed: entry.saveFailed == true || entry.failed == true,
                                          interrupted: entry.interrupted == true, succeeded: current ? nil : entry.succeeded),
                     upcoming: current ? Array((plan ?? []).dropFirst(steps.count)) : [],
                     planned: !current || plan != nil,
                     asker: item.group == 0 ? taskAsker : group.asker, app: current ? app : entry.app, usedBrowser: group.usedBrowser, started: entry.at, shot: current ? shot : nil,
                     ended: current ? nil : entry.ended, plannedTotal: entry.total, resultSummary: entry.resultSummary, memoryUse: entry.memoryUse)
                .contentShape(.contextMenuPreview, .rect(cornerRadius: .cornerRadius, style: .continuous))

                .padding(.vertical, 4)
                .transition(PlanMotion.stepTransition)
        case .note(.approval(let approval)):
            HStack {
                Group {
                    if let share = approval.history {
                        SensesShareCard(note: approval, share: share)
                    } else {
                        ApprovalNoteCard(note: approval)
                    }
                }
                .contentShape(.contextMenuPreview, .rect(cornerRadius: .cornerRadius, style: .continuous))

                Spacer(minLength: .messageInsetPadding)
            }
            .padding(.vertical, 4)
            .transition(PlanMotion.stepTransition)
        case .note(.problem(let text)):
            // Trouble is something Poki says, in its own bubble (board 05), not a grey status line.
            MessageBubble(direction: .incoming, text: text, tail: true)
                .padding(.top, 6)
                .transition(PlanMotion.stepTransition)
        case .note(let note):
            NoteLine(note: note)
        case .step(let text, let ok):
            StepLine(text: text, ok: ok)
        case .browser(let visit):
            BrowserCard(id: entry.id, visit: visit)
                .padding(.top, 6)
                .transition(PlanMotion.stepTransition)
        case .card(let card):
            ResultCardView(entry: entry.id, card: card, chosen: entry.chosen, actions: cardActions)
                .padding(.vertical, 4)
                .transition(PlanMotion.stepTransition)
        }
    }
}

/// Whether the conversation keeps its newest message in view, is on its way down to it, or you are
/// reading further up.
enum ChatFollow: Equatable {
    case newest, reaching, reading

    /// What of the scroll view's geometry decides it. The container is the part between the top bar
    /// and the message field (with the keyboard and any card over it); the insets are those bars.
    struct Frame: Equatable {
        var offset: CGFloat
        var top: CGFloat
        var content: CGFloat
        var visible: CGFloat

        static let zero = Frame(offset: 0, top: 0, content: 0, visible: 0)

        init(offset: CGFloat, top: CGFloat, content: CGFloat, visible: CGFloat) {
            self.offset = offset
            self.top = top
            self.content = content
            self.visible = visible
        }

        init(_ geometry: ScrollGeometry) {
            offset = geometry.contentOffset.y
            top = geometry.contentInsets.top
            content = geometry.contentSize.height
            visible = geometry.containerSize.height
        }

        /// The end of the conversation is within a few points of the message field.
        var atEnd: Bool { offset + top + visible >= content - 24 }

        /// Content-space vertical offset that brings the end of the transcript to the bottom of the viewport.
        var bottomY: CGFloat { max(0, content - visible) }
    }

    /// After the geometry changed. What grew or shrank (a reply, a card, the keyboard) brings the newest
    /// back into view unless you are reading; a scroll that leaves the end is yours, unless the chat
    /// itself is on its way down.
    func after(_ old: Frame, _ new: Frame) -> (follow: ChatFollow, scroll: Bool) {
        if new.visible <= 0 { return (self, false) }
        if new.atEnd { return (.newest, false) }
        let resized = old.content != new.content || old.visible != new.visible
        switch self {
        case .reading: return (.reading, false)
        case .reaching: return (.reaching, resized)
        case .newest: return resized ? (.reaching, true) : (.reading, false)
        }
    }
}

/// Back to the newest message, over the bottom of a conversation you have scrolled up in.
private struct NewestButton: View {
    var action: () -> Void
    var controlSize = CompactControlMetrics(base: 44, maximum: 52)

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.down")
                .font(.allo(.body, .semibold))
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .foregroundStyle(Color(.label))
                .frame(width: controlSize.side, height: controlSize.side)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .glassSurface(in: Circle(), interactive: true)
        .accessibilityLabel(Text("Newest Messages", tableName: "Chat"))
        .accessibilityIdentifier("chat.latest")
        .accessibilityShowsLargeContentViewer {
            Label { Text("Newest Messages", tableName: "Chat") } icon: { Image(systemName: "arrow.down") }
        }
    }
}

extension ChatTranscript where Footer == EmptyView {
    init(entries: [ChatEntry]) { self.init(entries: entries, footer: { EmptyView() }) }
}

/// "Today 9:41 AM", "Yesterday 6:02 PM", "Monday 8:15 AM", "Oct 3, 8:15 AM", as Messages writes them.
enum ChatTime {
    static func header(_ date: Date) -> AttributedString {
        let calendar = Calendar.current
        let time = date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(AppLocalization.locale))
        let day: String
        if calendar.isDateInToday(date) { day = AppLocalization.text(LocalizedStringResource("Today")) }
        else if calendar.isDateInYesterday(date) { day = AppLocalization.text(LocalizedStringResource("Yesterday")) }
        else if let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: Date())).day, days < 7 {
            day = date.formatted(.dateTime.weekday(.wide).locale(AppLocalization.locale))
        } else {
            day = date.formatted(.dateTime.month(.abbreviated).day().locale(AppLocalization.locale))
        }
        var bold = AttributedString(day)
        bold.font = .caption.weight(.semibold)
        return bold + AttributedString(" \(time)")
    }

    /// The Sessions list's right-hand time: "9:41 AM", "Yesterday", "Monday", "10/3/26".
    static func row(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(AppLocalization.locale)) }
        if calendar.isDateInYesterday(date) { return AppLocalization.text(LocalizedStringResource("Yesterday")) }
        if let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: Date())).day, days < 7 {
            return date.formatted(.dateTime.weekday(.wide).locale(AppLocalization.locale))
        }
        return date.formatted(Date.FormatStyle(date: .numeric, time: .omitted).locale(AppLocalization.locale))
    }
}

/// Three dots that rise in turn: the model is working on its answer.
struct TypingBubble: View {
    @Environment(\.coveredByDrawer) private var covered
    /// Dot i's height in 0...1 at time t. Typed step by step: as one expression inside the view
    /// builder it can exceed the type checker's time limit on a busy CI runner.
    static func phase(_ t: Double, _ i: Int) -> Double {
        let angle: Double = t * 2 * Double.pi / 1.2 - Double(i) * 0.9
        let wave: Double = sin(angle)
        return (wave + 1) / 2
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: covered)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 6) {
                ForEach(0..<3) { i in
                    let phase = TypingBubble.phase(t, i)
                    Circle().fill(ChatColor.secondary.opacity(0.4 + 0.5 * phase)).frame(width: 8, height: 8).offset(y: -3 * phase)
                }
            }
            .padding(.vertical, 19).padding(.horizontal, 20)
        }
        .pokiBubble(tail: true)
        .accessibilityLabel(Text("Poki is typing"))
    }
}

/// The mark in front of a status line. Steps, approvals and the plan all draw the same tick and cross.
enum StatusGlyph: Equatable {
    case ok, failed, working, warning, island, none

    @ViewBuilder var view: some View {
        switch self {
        case .ok: Image(systemName: "checkmark").font(.allo(.caption2, .bold)).foregroundStyle(Tint.green)
        case .failed: Image(systemName: "xmark").font(.allo(.caption2, .bold)).foregroundStyle(Tint.red)
        case .working: ProgressView().controlSize(.mini)
        case .warning: Image(systemName: "exclamationmark.triangle.fill").font(.allo(.caption2)).foregroundStyle(Tint.amber)
        // The Dynamic Island, small.
        case .island: Capsule().fill(Color(hex: 0x1C1C1E)).frame(width: 22, height: 8)
        case .none: EmptyView()
        }
    }
}

/// One status line of the conversation: a mark and grey words that wrap, on the bubbles' leading edge.
/// A notice (an approval or a problem) sits on a grey card; a step is bare, so a run of them reads as a list.
struct StatusLine: View {
    var glyph: StatusGlyph
    var text: String
    var card = false

    var body: some View {
        HStack(spacing: 0) {
            HStack(alignment: .center, spacing: 6) {
                if glyph != .none { glyph.view.frame(minWidth: 14) }
                Text(text).fixedSize(horizontal: false, vertical: true)
            }
            .font(.allo(.footnote)).foregroundStyle(Color(.secondaryLabel))
            .multilineTextAlignment(.leading)
            .padding(.vertical, card ? 8 : 2).padding(.horizontal, card ? 12 : 2)
            .background { if card { RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(.secondarySystemBackground)) } }
            Spacer(minLength: card ? .messageInsetPadding : 16)
        }
        .padding(.vertical, card ? 4 : 0)
        .accessibilityElement(children: .combine)
        .transition(.opacity)
    }
}

/// An outside agent's own step: one grey line, ticked when it went through.
private struct StepLine: View {
    var text: String
    var ok: Bool?
    var body: some View {
        StatusLine(glyph: ok == true ? .ok : ok == false ? .failed : .working, text: ActivityWords.label(text))
    }
}

// MARK: Header

// MessageListHeader is from GetStream/swiftui-iMessage-clone (commit df114b4,
// iMessageClone/MessageList/View/Header/MessageListHeader.swift, by Stefan Blos; the repository has no
// licence file). Changed: Poki's picture at the board's 56 pt instead of 20, the 12 pt name with its
// chevron, no video button, and a view of its own instead of a toolbar item.
struct MessageListHeader: View {
    var backSize = CompactControlMetrics(base: 44, maximum: 52)
    var dark: Bool
    /// The model answering, under the name (the chat); nil on the voice page.
    var subtitle: String? = nil
    var title: String = "Poki"
    var back: (() -> Void)? = nil
    /// Settings › Models, for the menu's Add Model.
    var openModel: () -> Void = {}

    var body: some View {
        PokiMenu(openModel: openModel,
                 anchor: .below(),
                 accessibilityLabel: AppLocalization.text("\(title), details"),
                 accessibilityIdentifier: "chat.header.details") {
            VStack(spacing: 4) {
                PokiAvatar(size: 56)
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(verbatim: title)
                        .font(.system(size: 12))
                        .foregroundStyle(dark ? Color.white : Color(.label))
                    Image(systemName: "chevron.right")
                        .resizable()
                        .scaledToFit()
                        .fontWeight(.semibold)
                        .frame(width: 5, height: 8)
                        .foregroundStyle(dark ? Color.white.opacity(0.7) : ChatColor.secondary)
                }
                if let subtitle, !subtitle.isEmpty {
                    Text(verbatim: subtitle).font(.allo(size: 11, relativeTo: .caption2)).foregroundStyle(ChatColor.secondary).lineLimit(1)
                }
            }
            .padding(.top, 2).padding(.bottom, 8)
            .frame(maxWidth: .infinity)
            .contentShape(.rect)
        }
        .overlay(alignment: .topLeading) {
            if let back, UserDefaults.standard.string(forKey: "pokiChat") == nil, UserDefaults.standard.string(forKey: "pokiVoiceSample") == nil {
                Button(action: back) {
                    Image(systemName: "chevron.backward")
                        .font(.alloRounded(.title3, .semibold))
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        .foregroundStyle(dark ? .white : Site.blue)
                        .frame(width: backSize.side, height: backSize.side).contentShape(.rect)
                }
                .buttonStyle(.plain).padding(.leading, 6)
                .accessibilityLabel(Text("Sessions"))
                .accessibilityShowsLargeContentViewer {
                    Label("Sessions", systemImage: "chevron.backward")
                }
            }
        }
        .background {
            if !dark {
                Rectangle().fill(.bar).ignoresSafeArea(edges: .top)
                    .overlay(alignment: .bottom) { Color(hex: 0xC6C6C8).opacity(0.75).frame(height: 0.75) }
            }
        }
    }
}

// MARK: Notes

/// A notice about an approval or a problem, on a grey card under the steps.
private struct NoteLine: View {
    var note: ChatNote
    var body: some View {
        StatusLine(glyph: glyph, text: text, card: true)
    }

    private var glyph: StatusGlyph {
        switch note {
        case .waiting: .island
        case .approved, .modelApproved: .ok
        case .approval(let note): note.state == .allowed ? StatusGlyph.ok : note.state == .asking ? StatusGlyph.working : StatusGlyph.failed
        case .declined, .modelDeclined: .failed
        case .expired, .problem: .warning
        case .modelChecking: .working
        }
    }

    private var text: String {
        switch note {
        case .waiting: AppLocalization.text(LocalizedStringResource("Waiting for your approval"))
        case .approved(let at): AppLocalization.text(LocalizedStringResource("Approved, \(at.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(AppLocalization.locale)))"))
        case .declined: AppLocalization.text(LocalizedStringResource("Not approved, so Poki skipped that step"))
        case .expired: AppLocalization.text(LocalizedStringResource("The approval ran out, so Poki skipped that step"))
        case .problem(let text): text
        case .approval(let note): ActivityWords.label(note.summary)
        case .modelChecking: AppLocalization.text(LocalizedStringResource("The model is checking this step"))
        case .modelApproved(let why): why.isEmpty ? AppLocalization.text(LocalizedStringResource("Approved by model")) : AppLocalization.text(LocalizedStringResource("Approved by model, \(why)"))
        case .modelDeclined(let why):
            why.isEmpty ? AppLocalization.text(LocalizedStringResource("Not approved by model. Say yes in the chat to allow it."))
                : AppLocalization.text(LocalizedStringResource("Not approved by model, \(why). Say yes in the chat to allow it."))
        }
    }
}

/// An approval in the conversation: what was asked, why it needed an answer, and who answered what.
struct ApprovalNoteCard: View {
    var note: ApprovalNote

    private var title: String {
        switch (note.state, note.byModel) {
        case (.asking, true): AppLocalization.text(LocalizedStringResource("Checking This Step"))
        case (.asking, false): AppLocalization.text(LocalizedStringResource("Waiting for Your Approval"))
        case (.allowed, true): AppLocalization.text(LocalizedStringResource("Approved Automatically"))
        case (.allowed, false): AppLocalization.text(LocalizedStringResource("You Approved"))
        case (.refused, true): AppLocalization.text(LocalizedStringResource("Not Approved"))
        case (.refused, false): AppLocalization.text(LocalizedStringResource("You Did Not Approve"))
        case (.expired, _): AppLocalization.text(LocalizedStringResource("Approval Ran Out"))
        }
    }

    private var symbol: String {
        switch note.state {
        case .asking: "shield.lefthalf.filled"
        case .allowed: "checkmark.shield.fill"
        case .refused: "xmark.shield.fill"
        case .expired: "exclamationmark.shield.fill"
        }
    }

    private var tint: Color {
        switch note.state {
        case .asking: note.byModel ? Tint.blueText : Tint.amberInk
        case .allowed: Tint.greenInk
        case .refused: Tint.redInk
        case .expired: Tint.amberInk
        }
    }

    /// "Messages · sending a message": the app and PokiCore's reason, without its quoted word.
    private var context: String {
        let why = ActivityWords.reason(note.why)
        let app = note.app.contains("(") ? nil : AppName.display(note.app)
        return [app, why.isEmpty ? nil : why].compactMap { $0 }.joined(separator: ", ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.allo(.subheadline, .semibold)).foregroundStyle(tint)
                Text(verbatim: title).font(.allo(.footnote, .semibold)).foregroundStyle(tint)
                Spacer(minLength: 4)
                if note.state == .asking, note.byModel {
                    ProgressView().controlSize(.mini)
                } else if let at = note.answered {
                    Text(at.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(AppLocalization.locale))).font(.allo(.caption2)).foregroundStyle(Color(.secondaryLabel))
                }
            }
            Text(verbatim: ActivityWords.label(note.summary)).font(.allo(.subheadline)).foregroundStyle(Color(.label))
                .fixedSize(horizontal: false, vertical: true)
            if !context.isEmpty {
                Text(verbatim: context).font(.allo(.caption)).foregroundStyle(Color(.secondaryLabel))
            }
            if !note.reason.isEmpty {
                Text(verbatim: AppLocalization.bundle.localizedString(forKey: note.reason, value: note.reason, table: nil)).font(.allo(.footnote)).foregroundStyle(Color(.secondaryLabel))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if note.state == .refused, note.reply {
                Text("Say yes in the chat to allow it.").font(.allo(.caption)).foregroundStyle(Color(.secondaryLabel))
            }
        }
        .padding(.vertical, 10).padding(.horizontal, 13)
        .frame(maxWidth: 300, alignment: .leading)
        .chatSurface(RoundedRectangle(cornerRadius: .cornerRadius, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

// MARK: Chat and Voice

enum RootPage: Hashable { case chat, voice }

/// CHAT and VOICE under the page, like Photo and Video in Camera: the page's own word sits in the middle.
struct ModeLabels: View {
    var page: RootPage
    var dark: Bool
    var select: ((RootPage) -> Void)? = nil

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 22) {
                label("CHAT", .chat)
                label("VOICE", .voice)
            }
            // The board's 66 and 62 pt: the page's word in the middle.
            .padding(.leading, page == .chat ? 66 : 0).padding(.trailing, page == .voice ? 62 : 0)
            .padding(.top, 6).padding(.bottom, 4)
        }
        .frame(maxWidth: .infinity)
    }

    private func label(_ title: LocalizedStringKey, _ target: RootPage) -> some View {
        Button { select?(target) } label: {
            Text(title).font(.allo(size: 13, relativeTo: .footnote, .semibold)).tracking(13 * 0.06)
                .foregroundStyle(color(target))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(page == target ? .isSelected : [])
    }

    private func color(_ target: RootPage) -> Color {
        if dark { return page == target ? .white : .white.opacity(0.55) }
        return page == target ? Site.blue : ChatColor.secondary
    }
}

// MARK: Composer

// ComposerInputView started from GetStream/swiftui-iMessage-clone (commit df114b4,
// iMessageClone/MessageList/View/Composer/ComposerInputView.swift, by Stefan Blos; no licence file in
// the repository), with the plus button in front from exyte/Chat (commit f382a14,
// Sources/ExyteChat/Views/InputView/InputView.swift, Copyright (c) 2019 exyte, MIT License). Now one
// row on one sheet of glass: the plus menu, the
// message, the microphone when Settings › Voice shows it, and one button that talks, sends or stops;
// the photos and PDFs picked for the message stand over it.
@MainActor
struct ComposerAttachments {
    private(set) var generation = UUID()
    var items: [ChatAttachment] = []

    mutating func reset() {
        generation = UUID()
        items.removeAll()
    }
}

enum ComposerPhotoImport {
    static func read<Item>(_ items: [Item], stillCurrent: () -> Bool,
                           load: (Item) async -> Data?, receive: (Data?) -> Void) async {
        for item in items {
            guard stillCurrent(), !Task.isCancelled else { return }
            let data = await load(item)
            guard stillCurrent(), !Task.isCancelled else { return }
            receive(data)
        }
    }
}

struct ComposerInputView: View {
    @Environment(AppModel.self) private var model
    /// The message being written; the greeting's suggestions fill it.
    @Binding var input: String
    /// The message field has the keyboard; the home page's suggestions set it.
    @Binding var focused: Bool
    /// Plus is open: its sheet is up until it is closed or something it opened has added to the message.
    @Binding var adding: Bool
    @Binding var settingsPresented: Bool
    var running: Bool
    /// A question from Poki waits and takes the owner's own words: what is typed is the answer, sent
    /// with the arrow while the task keeps running.
    var answering = false
    /// Any question from Poki is waiting (even when `allow_other` is false): attachments cannot go
    /// with an answer and are not added or silently dropped.
    var waitingForAnswer = false
    var isSettingsPreview = false
    @AppStorage(ComposerSettingsView.modelKey) private var showsModelShortcut = true
    @State private var previewTaps = 0
    /// How far the running task is, 0 to 1, for the ring around Stop; nil when unknown.
    var progress: Double? = nil
    /// Goes up with each tap on New Conversation on the home page: a message under way (words or
    /// pictures) is cleared and the keyboard goes down, as the page first was; an empty field takes
    /// the keyboard.
    var restarts = 0
    var conversationID = ""
    @State private var attachmentDraft = ComposerAttachments()
    @State private var pickerGeneration = UUID()
    var send: (String, [ChatAttachment]) -> Void
    var stop: () -> Void
    /// Starts the live voice conversation.
    var openVoice: () -> Void
    var openChatGPTSignIn: () -> Void = {}
    /// Settings, where the OpenAI key that Talk with Poki needs is added (or Live Voice turned on).
    var openVoiceKey: () -> Void = {}
    var openModel: () -> Void = {}
    var onDraftActivityChanged: ((Bool) -> Void)? = nil
    @State private var taskSettings = ComposerTaskSettings.Kind.simulatorPreview
    @State private var modelPreviewSelection = ComposerTaskSettings.ModelSelection.simulatorPreview
    @State private var resumeEditing: Bool = false
    @State private var showModelSetupAfterDismiss = false
    /// Leave conversation context above a long voice notice; its content remains scrollable.
    var noticeHeight: CGFloat = 360
    @State private var voiceContentHeight: CGFloat = 0
    @State private var dictation = FieldDictation()
    /// Talk with Poki was asked for with no voice key: the field says so, in its own place.
    @State private var needsKey = false
    /// When the talk on now began, for its time in the field.
    @State private var talkStarted: Date?
    @State private var sent: (text: String, at: Date)?
    @State private var sends = 0
    /// Settings › Voice: the microphone for dictation beside the main button. On unless you turn it off.
    @AppStorage(FieldDictation.buttonKey) private var dictationButton = FieldDictation.buttonShown
    /// Photos and PDFs for the next message, and the three ways to add them.
    private var attachments: [ChatAttachment] {
        get { attachmentDraft.items }
        nonmutating set { attachmentDraft.items = newValue }
    }
    @State private var choosingPhotos = false
    @State private var picked: [PhotosPickerItem] = []
    @State private var takingPhoto = false
    @State private var choosingFiles = false
    /// Recent photos tapped in plus's sheet, by their library id, so a second tap takes one out again.
    @State private var photoAssets: [String: UUID] = [:]
    /// What the field writes at its caret, for the list of apps and connectors that follows it.
    @State private var mentions = MentionBridge()
    /// The composer's glass in the window, where the list is placed over the caret.
    @State private var barFrame: CGRect = .zero
    /// The message field's frame in the composer's own coordinate space ("composer"), where the
    /// mention list is placed.
    @State private var fieldFrame: CGRect = .zero
    /// A file Poki can't read, said for a moment over the message field.
    @State private var problem: String?
    /// The field's notices: one at a time, on glass just above it.
    @State private var notices = NoticeQueue()
    @State private var fieldScroll = CapsuleScroll()
    @State private var editorBridge = CapsuleEditorBridge()
    @State private var mentionReady = false
    @State private var mentionCaretX: CGFloat?
    @State private var composerWidth: CGFloat = 340
    @State private var showingAllApps = false
    /// More was tapped in Plus's sheet: the app browser opens when the sheet has gone down.
    @State private var allAppsAfterAdding = false
    @State private var allAppsInitialSearch = ""
    @State private var pendingMentionReplaceLength = 0
    @State private var recentAppsVersion = 0
    /// A swipe down that started on a message scrolled away from its first line: it scrolls the message.
    @State private var swipeScrolls: Bool?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Bumped when the chosen model changes, so the model button shows the new name.
    @State private var modelVersion = 0
    @ScaledMetric(relativeTo: .body) private var scaledButtonDiameter = 44.0
    @ScaledMetric(relativeTo: .body) private var scaledControlInset = 6.0
    @ScaledMetric(relativeTo: .body) private var scaledControlSpacing = 8.0
    @ScaledMetric(relativeTo: .body) private var fieldHeight = 112.0

    private var buttonDiameter: CGFloat { min(56, max(36, scaledButtonDiameter)) }
    private var buttonHitSide: CGFloat { max(44, buttonDiameter) }
    private var controlInset: CGFloat { min(8, max(4, scaledControlInset)) }
    private var controlSpacing: CGFloat { min(12, max(6, scaledControlSpacing)) }
    private var cornerRadius: CGFloat {
        let radius = (buttonHitSide + 2 * controlInset) / 2
        return expanded ? min(24, radius) : radius
    }
    private var shortcutsVisible: Bool { focused || taskSettings != nil || resumeEditing }
    private var expanded: Bool {
        // The Input Field preview shows the expanded field only while the model button is on, as writing does.
        ((isSettingsPreview || shortcutsVisible) && showsModelShortcut) || typeSize >= .xxxLarge
    }
    private var expansionAnimation: Animation? { reduceMotion ? nil : .smooth(duration: 0.28) }

    private var controlIdentifierPrefix: String { isSettingsPreview ? "composer.preview" : "composer" }

    private var voice: VoiceModel { model.voice }
    private var hasText: Bool { !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    /// A talk is under way, so its row stands where the field was (a talk that broke is a notice).
    private var talking: Bool { voice.talkState.map { !$0.isFailed } ?? false }

    private static let voiceKeyNotice = "voice.key"
    private static let fileNotice = "composer.file"
    private static let dictationNotice = "composer.dictation"

    /// Talk with Poki with no voice key (or Live Voice off): what it is missing, and where to add it.
    private func postVoiceKeyNotice() {
        let off = (ModelKeys.hasKey(.openai) || ModelKeys.hasKey(.gemini)) && VoiceDirect.account == nil
        notices.post(Notice(id: Self.voiceKeyNotice, style: .warning,
                            title: AppLocalization.text(off ? LocalizedStringResource("Live Voice Is Off") : LocalizedStringResource("No Voice Key Set Up")),
                            message: AppLocalization.text(off ? LocalizedStringResource("Turn it on in Settings. Dictate works without it.")
                                                              : LocalizedStringResource("Talk needs ChatGPT, an OpenAI key, or a Gemini key. Dictate works without one.")),
                            actionTitle: AppLocalization.text(off ? LocalizedStringResource("Open Settings") : LocalizedStringResource("Add Key"))),
                     action: { needsKey = false; openVoiceKey() }, onDismiss: { needsKey = false })
    }

    private func showVoiceFailure(_ state: TalkState) {
        notices.postVoiceFailure(state, openPoki: { focused = true }, retry: openVoice)
        voice.dismissProblem()
        #if DEBUG && targetEnvironment(simulator)
        voice.staged = nil
        #endif
    }
    /// Something to send: words, or pictures on their own.
    private var canSend: Bool { hasText || !attachments.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !isSettingsPreview, talking, voice.canShareVideo {
                LiveVideoControls(video: voice.video)
            }
            if !isSettingsPreview, talking, voice.canTypeInCall, attachments.isEmpty {
                LiveCallComposer(voice: voice, input: $input)
            }
            if !attachments.isEmpty {
                AttachmentStrip(attachments: attachments) { item in
                    withAnimation(.snappy) { attachments.removeAll { $0.id == item.id } }
                    photoAssets = photoAssets.filter { $0.value != item.id }
                }
            }
            // One row on one glass sheet (ESP-376): plus, the message, and the one button that talks,
            // sends or stops. The buttons inside are plain fills: no glass on glass.
            Group {
                // The talk's own row while a talk runs. What goes wrong with it (no key, a lost
                // connection) is said in the notice slot above, never in this pill.
                if !isSettingsPreview, talking, let talk = voice.talkState {
                    ScrollView {
                        Group {
                            TalkBar(state: talk, since: talkStarted, muted: voice.muted,
                                    liveCaption: voice.fastVoiceLiveCaption,
                                    toggleMute: { voice.muted.toggle() },
                                    interrupt: voice.stopTalking, end: { voice.stop() },
                                    retry: {
                                        let needsSignIn = voice.needsChatGPTSignIn
                                        voice.dismissProblem()
                                        if needsSignIn { openChatGPTSignIn() } else { openVoice() }
                                    }, dismiss: voice.dismissProblem, signInAgain: voice.needsChatGPTSignIn)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { voiceContentHeight = $0 }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(height: min(voiceContentHeight, noticeHeight))
                    .transition(.blurReplace)
                } else {
                    ComposerLayout(expansion: expanded ? 1 : 0, spacing: controlSpacing) {
                        plus
                        // An app's name in the message shows as its capsule (ESP-377); the text itself stays plain.
                        CapsuleField(text: $input, focused: $focused, maxLines: 6, maxHeight: min(200, fieldHeight), scroll: fieldScroll,
                                     editorBridge: editorBridge,
                                     onSwipe: { up in if up { focused = true } else if focused { focused = false } },
                                     onMentionReady: { mentionReady = $0 },
                                     onMentionCaretX: { mentionCaretX = $0 },
                                     onSubmit: submit,
                                     mentions: mentions)
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("composer")) } action: { fieldFrame = $0 }
                            .overlay(alignment: .topLeading) {
                                if input.isEmpty {
                                    Text(dictation.on ? "Listening…" : answering ? "Type another answer" : attachments.isEmpty ? "Message Poki" : "Add a message")
                                        .foregroundStyle(Tint.homePlaceholder).lineLimit(1)
                                        .padding(.top, 6)
                                        .overlay(alignment: .leading) {
                                            if isSettingsPreview {
                                                Capsule()
                                                    .fill(Color.accentColor)
                                                    .frame(width: 2)
                                                    .padding(.top, 6)
                                                    .phaseAnimator([true, false]) { caret, visible in
                                                        caret.opacity(visible || reduceMotion ? 1 : 0)
                                                    } animation: { _ in
                                                        reduceMotion ? nil : .easeInOut(duration: 0.12).delay(0.42)
                                                    }
                                            }
                                        }
                                        .allowsHitTesting(false).accessibilityHidden(true)
                                }
                            }
                            .allowsHitTesting(!isSettingsPreview)
                            .accessibilitySortPriority(1)
                        HStack(spacing: 4) {
                            if dictation.on { dictating } else if dictationButton, !running { microphone }
                            mainButton
                        }
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        modelButton
                            .disabled(running)
                    }
                    .simultaneousGesture(swipe)
                    .transition(.blurReplace)
                }
            }
            .padding(controlInset)
            .contentShape(.rect)
            .onTapGesture { if !isSettingsPreview, !talking, taskSettings == nil { focused = true } }
            .glassSurface(in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous), fallback: .bar)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { composerWidth = $0 }
            .animation(expansionAnimation, value: expanded)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { barFrame = $0 }
            .coordinateSpace(.named("composer"))
            .animation(.snappy(duration: 0.22), value: mentions.query == nil)
            .sheet(item: $taskSettings, onDismiss: finishTaskSettings) { kind in
                ComposerTaskSettings(kind: kind, previewSelection: $modelPreviewSelection) {
                    showModelSetupAfterDismiss = true
                    resumeEditing = false
                    taskSettings = nil
                }
            }
        }
        .preference(key: MentionFloatKey.self, value: mentionFloat)
        .animation(.snappy, value: dictation.on)
        .animation(reduceMotion ? nil : .snappy(duration: 0.26), value: adding)
        .animation(TalkMotion.enter, value: talking)
        .animation(TalkMotion.enter, value: needsKey)
        .onChange(of: voice.isOn, initial: true) { _, on in talkStarted = on ? Date() : nil }
        // Talk with Poki with no voice key, from the field's button, a link or Poki's profile: what it is
        // missing. The keyboard goes down: the field it belongs to is not on screen.
        .onChange(of: voice.keyAsked, initial: true) { _, asked in
            guard !isSettingsPreview, asked else { return }
            voice.keyAsked = false
            focused = false
            needsKey = true
        }
        // The talk's bar stands where the field was: the keyboard goes down with the field.
        .onChange(of: talking) { _, talking in if talking { focused = false; needsKey = false } }
        // A suggestion picked or a task starting puts the key's message away.
        .onChange(of: input) { _, text in if !text.isEmpty, !dictation.on { needsKey = false } }
        .onChange(of: hasText, initial: true) { _, active in onDraftActivityChanged?(active) }
        // The keyboard asked for (a suggestion, New Conversation) while the talk's bar stands in the
        // field's place has no field to go to; over the key's message it brings the field back.
        .onChange(of: focused) { _, now in
            guard now else { return }
            if talking { focused = false } else { needsKey = false }
        }
        .onChange(of: running) { _, now in if now { needsKey = false } }
        .animation(.snappy, value: running)
        .animation(.snappy, value: attachments)
        .animation(.snappy, value: problem)
        // Everything the field has to say goes to the one notice slot above it.
        .onChange(of: needsKey) { _, needs in
            if needs { postVoiceKeyNotice() } else { notices.clear(Self.voiceKeyNotice) }
        }
        .onChange(of: voice.talkState) { _, state in
            guard case .failed = state, let state else { return }
            showVoiceFailure(state)
        }
        .onChange(of: problem) { _, problem in
            if let problem {
                notices.post(Notice(id: Self.fileNotice, style: .error, title: problem), onDismiss: { self.problem = nil })
            } else {
                notices.clear(Self.fileNotice)
            }
        }
        .onChange(of: dictation.problem) { _, problem in
            if let problem {
                notices.post(Notice(id: Self.dictationNotice, style: .warning, title: AppLocalization.text(LocalizedStringResource("Dictation Can’t Start")),
                                    message: problem))
            } else {
                notices.clear(Self.dictationNotice)
            }
        }
        .onChange(of: dictation.text) { _, text in if dictation.on { input = dictation.base + text } }
        // A keyboard that was still composing (autocorrect, Pinyin) can commit its text after Send has
        // emptied the field, which put the sent message back: for a moment after Send, that is undone.
        .onChange(of: input) { _, text in
            if let sent, text == sent.text, Date().timeIntervalSince(sent.at) < 1 { input = "" }
        }
        .onDisappear { if !isSettingsPreview { dictation.stop(model) } }
        .sensoryFeedback(.selection, trigger: previewTaps)
        .sensoryFeedback(.impact(weight: .light), trigger: sends)
        .task(id: problem) {
            guard problem != nil else { return }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { problem = nil }
        }
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            picked = []
            adding = false
            let generation = pickerGeneration
            Task { await addPhotos(items, generation: generation) }
        }
        // Plus: a sheet that rises from the bottom (it was a menu that appeared at once). The library,
        // Files and the camera open over it, and it goes down once they have added something.
        // More in the sheet opens every app (AllAppsBrowserSheet) once the sheet is down: two sheets at
        // once on one view do not present.
        .sheet(isPresented: $adding, onDismiss: {
            guard allAppsAfterAdding else { return }
            allAppsAfterAdding = false
            showingAllApps = true
        }) { addSheet }
        .onAppear { _ = MCPConnectors.shared }
        .onChange(of: focused) { _, now in if !now { mentions.update(nil) } }
        .sheet(isPresented: $showingAllApps, onDismiss: {
            pendingMentionReplaceLength = 0
            allAppsInitialSearch = ""
        }) {
            AllAppsBrowserSheet(
                recentIDs: recentAppIDs,
                mentionedIDs: AppPickerCatalog.mentionedBundleIDs(in: input),
                initialSearch: allAppsInitialSearch,
                onPick: { app in
                    let replaceLength = pendingMentionReplaceLength
                    pendingMentionReplaceLength = 0
                    showingAllApps = false
                    pickApp(app, replacing: replaceLength, keepFocus: true)
                },
                onClose: { showingAllApps = false }
            )
        }
        .onChange(of: conversationID) {
            sent = nil
            resumeEditing = false
            taskSettings = nil
            withAnimation(.snappy) { attachmentDraft.reset() }
            problem = nil
        }
        .onChange(of: restarts) {
            sent = nil
            resumeEditing = false
            taskSettings = nil
            let hadDraft = !input.isEmpty || !attachments.isEmpty
            withAnimation(.snappy) { attachmentDraft.reset() }
            adding = false
            if hadDraft {
                input = ""
                withAnimation(.snappy) { attachmentDraft.reset() }
                photoAssets = [:]
                focused = false
            } else {
                focused = true
            }
        }
        #if DEBUG && targetEnvironment(simulator)
        .onAppear { if !isSettingsPreview, let item = TestAttachment.take() { attachments.append(item) } }
        // Screenshots of talking, from a simulator's development build: `-pokiTalk needs-key` (Talk with
        // Poki without a key), `add-key` (where its Add Key leads), `talk` (a talk under way; with
        // `-pokiTalkRehearsal 1` it runs TalkRehearsal's turn) and `ended` (that talk, ended by End).
        .task {
            guard !isSettingsPreview, let shot = UserDefaults.standard.string(forKey: "pokiTalk") else { return }
            try? await Task.sleep(for: .seconds(1))
            switch shot {
            case "needs-key": needsKey = true
            case "failed": voice.staged = .failed(TalkState.connectionLost)
            case "file-problem": problem = AppLocalization.text(LocalizedStringResource("Couldn’t read this file."))
            case "add-key": openVoiceKey()
            case "talk":
                openVoice()
                // `-pokiTalkHold <state>`: once the rehearsal has brought the talk there, it stays.
                guard let hold = TalkRehearsal.hold else { break }
                for _ in 0..<600 where voice.talkState != hold { try? await Task.sleep(for: .milliseconds(50)) }
                voice.staged = hold
                // The screenshot script waits for this line.
                FileHandle.standardError.write(Data("POKI-TALK held\n".utf8))
            case "ended":
                openVoice()
                try? await Task.sleep(for: .seconds(9))
                voice.stop()
            default: break
            }
        }
        .task {
            guard !isSettingsPreview, let scene = UserDefaults.standard.string(forKey: "pokiAppPicker") else { return }
            try? await Task.sleep(for: .milliseconds(600))
            switch scene {
            case "plus":
                focused = false
                adding = true
            case "more":
                adding = false
                allAppsInitialSearch = ""
                showingAllApps = true
            case "more-empty":
                adding = false
                allAppsInitialSearch = "xyznotfound"
                try? await Task.sleep(for: .milliseconds(50))
                showingAllApps = true
            case "mention":
                adding = false
                input = "帮我用 @m"
                focused = true
                mentionReady = true
            case "mention-empty":
                adding = false
                input = "帮我用 @xyz"
                focused = true
                mentionReady = true
            case "filled":
                adding = false
                input = "打开 小红书 搜盐田海边\n咖啡并记进 备忘录 "
                focused = true
                mentionReady = false
            default: break
            }
        }
        #endif
    }

    /// A swipe up on the message field brings the keyboard, a swipe down puts it away on the home
    /// page and in the chat. Only a mostly upright drag of some length counts,
    /// so a tap on plus or Send stays a tap and a sideways drag does nothing. It lives on the field
    /// alone, so the conversation above scrolls as before; a swipe down on a long message scrolled
    /// away from its first line scrolls it back instead.
    private var swipe: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { _ in if swipeScrolls == nil { swipeScrolls = fieldScroll.scrolledDown } }
            .onEnded { drag in
                let scrolled = swipeScrolls ?? false
                swipeScrolls = nil
                guard !isSettingsPreview else { return }
                let (dx, dy) = (drag.translation.width, drag.predictedEndTranslation.height)
                guard abs(drag.translation.height) > abs(dx) * 1.5 else { return }
                if dy < -36, !focused { focused = true }
                if dy > 36, focused, !scrolled { focused = false }
            }
    }

    /// While dictation listens: the way to stop it. The words appear in the field; nothing is sent
    /// until you tap Send.
    private var dictating: some View {
        Button { dictation.stop(model) } label: {
            Image(systemName: "mic.fill")
                .font(.allo(.body, .medium)).foregroundStyle(Tint.red)
                .symbolEffect(.pulse, isActive: !reduceMotion)
                .frame(width: buttonHitSide, height: buttonHitSide).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Stop Dictation"))
        .accessibilityShowsLargeContentViewer {
            Label("Stop Dictation", systemImage: "mic.fill")
        }
    }

    /// Settings › Voice turned it on: dictation into the field. The words appear in the field; nothing
    /// is sent until you tap Send.
    private var microphone: some View {
        Button {
            guard !isSettingsPreview else { previewTaps += 1; return }
            dictation.start(model, after: input)
        } label: {
            Image(systemName: "mic")
                .font(.allo(.body, .medium)).foregroundStyle(Color(.label))
                .frame(width: buttonHitSide, height: buttonHitSide).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!isSettingsPreview && voice.isOn)
        .accessibilityLabel(Text("Dictate"))
        .accessibilityIdentifier("\(controlIdentifierPrefix).dictate")
        .accessibilityShowsLargeContentViewer {
            Label("Dictate", systemImage: "mic")
        }
    }

    /// Where the message's text starts inside the glass: after plus on one row, near the edge on two.
    private var mentionFieldInset: CGFloat { expanded ? 8 : buttonHitSide + controlSpacing }

    /// The model that answers, as a button under the message while you write (as in the ChatGPT and
    /// Claude apps): it opens the models, with how Poki asks before it acts below them.
    private var modelButton: some View {
        let _ = modelVersion
        let visible = showsModelShortcut && (isSettingsPreview || shortcutsVisible)
        let hasModel = isSettingsPreview || ModelKeys.hasUsableKey(in: model.storage)
        let name = isSettingsPreview || !hasModel ? nil : ModelKeys.selectedShortModelName(in: model.storage)
        return Button {
            guard !isSettingsPreview else { previewTaps += 1; return }
            settingsPresented = true
            resumeEditing = focused
            taskSettings = .model
            adding = false
            focused = false
        } label: {
            HStack(spacing: 5) {
                Group {
                    if let name { Text(verbatim: name) } else if hasModel { Text("Model") } else { Text("Add Model") }
                }
                .foregroundStyle(Color(.label))
                .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 14)
            .frame(height: buttonDiameter)
            .background(Color(.label).opacity(scheme == .dark ? 0.16 : 0.12), in: .capsule)
            .frame(height: buttonHitSide)
            .contentShape(.interaction, Rectangle())
        }
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityLabel(hasModel ? Text("Model") : Text("Add Model"))
        .accessibilityValue(name.map { Text(verbatim: $0) } ?? Text(verbatim: ""))
        .accessibilityIdentifier("\(controlIdentifierPrefix).settings.model")
        .accessibilityHidden(!visible)
        .allowsHitTesting(visible && taskSettings == nil)
        .modifier(ComposerShortcutReveal(progress: visible ? 1 : 0))
        .animation(expansionAnimation, value: visible)
        .onReceive(NotificationCenter.default.publisher(for: ModelKeys.changed)) { _ in modelVersion += 1 }
    }

    private func finishTaskSettings() {
        // Keep the home suggestions hidden until the editor has its focus back.
        defer { settingsPresented = false }
        if showModelSetupAfterDismiss {
            showModelSetupAfterDismiss = false
            openModel()
        } else if resumeEditing, voice.talkState == nil, !needsKey {
            focused = true
        }
        resumeEditing = false
    }

    // MARK: The plus menu

    /// At most this many photos and PDFs go with one message.
    private static let most = 6

    /// Plus: what you add to the message you are writing (Scheme A1), quick apps, photos from the library, a
    /// photo from the camera, or a picture or PDF from Files. Rotates 45° when expanded.
    private var plus: some View {
        Button {
            guard !isSettingsPreview else { previewTaps += 1; return }
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.26)) { adding.toggle() }
        } label: {
            Image(systemName: "plus")
                .font(.alloRounded(.title3, .medium)).dynamicTypeSize(...DynamicTypeSize.xxxLarge).foregroundStyle(Color(.label))
                .frame(width: buttonDiameter, height: buttonDiameter)
                .background(Color(.label).opacity(scheme == .dark ? 0.16 : 0.12), in: .circle)
                .frame(width: buttonHitSide, height: buttonHitSide)
                .contentShape(.interaction, Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Add Photos or Files"))
        .accessibilityAddTraits(adding ? .isSelected : [])
        .accessibilityIdentifier("\(controlIdentifierPrefix).plus")
        .accessibilityShowsLargeContentViewer {
            Label("Add Apps, Photos or Files", systemImage: "plus")
        }
    }

    private var recentAppIDs: [String] {
        _ = recentAppsVersion
        // One list for the sheet's row and the browser's Recently Used: names sent or picked in Poki
        // (MentionRecents) first, then what the browser recorded.
        var seen = Set<String>()
        return (MentionRecents.ids + RecentAppsStore.shared.recentIDs).filter { seen.insert($0.lowercased()).inserted }
    }

    private var attachmentRoom: Int {
        waitingForAnswer ? 0 : max(0, Self.most - attachments.count)
    }

    private var canAddAttachments: Bool {
        attachmentRoom > 0
    }

    /// Plus's sheet, with the library, Files and the camera opening over it.
    private var addSheet: some View {
        ComposerAddSheet(room: attachmentRoom,
                         choosePhotos: { pickerGeneration = attachmentDraft.generation; choosingPhotos = true },
                         takePhoto: { pickerGeneration = attachmentDraft.generation; takingPhoto = true },
                         chooseFiles: { pickerGeneration = attachmentDraft.generation; choosingFiles = true },
                         mention: mention,
                         moreApps: {
                             // The full list of this iPhone's apps (AllAppsBrowserSheet), over the conversation.
                             pendingMentionReplaceLength = 0
                             allAppsInitialSearch = ""
                             allAppsAfterAdding = true
                             adding = false
                         },
                         mentionedIDs: AppPickerCatalog.mentionedBundleIDs(in: input))
            .photosPicker(isPresented: $choosingPhotos, selection: $picked, maxSelectionCount: max(1, attachmentRoom), matching: .images)
            .fileImporter(isPresented: $choosingFiles, allowedContentTypes: AttachmentReader.fileTypes, allowsMultipleSelection: true) { result in
                guard pickerGeneration == attachmentDraft.generation, case .success(let urls) = result else { return }
                for url in urls { add { try AttachmentReader.file(url) } }
                adding = false
            }
            .fullScreenCover(isPresented: $takingPhoto) {
                CameraPicker { image in
                    takingPhoto = false
                    if pickerGeneration == attachmentDraft.generation, let image {
                        add { try AttachmentReader.photo(image) }
                        adding = false
                    }
                }
                .ignoresSafeArea()
            }
    }

    /// An app or connector picked in plus's sheet: its name goes at the end of the message, as its capsule.
    private func mention(_ match: MentionMatch) {
        if !match.isConnector { CapsuleText.confirm(match.insert); MentionRecents.used(match.capsule.id) }
        let separator = input.isEmpty || input.hasSuffix(" ") || input.hasSuffix("\n") ? "" : " "
        input += separator + match.insert + " "
        focused = true
    }

    /// The apps and connectors to offer for the words at the caret, or nil when the list is closed.
    private var mentionMatches: (matches: [MentionMatch], x: CGFloat)? {
        guard focused, !adding, let query = mentions.query else { return nil }
        let matches = MentionSearch.matches(query.text, pending: query.pending, explicit: query.explicit)
        guard !matches.isEmpty, query.explicit || !query.pending || query.text.count >= 2 else { return nil }
        // Starting under the caret's letter and staying clear of the bar's trailing edge.
        let x = min(max(0, fieldFrame.minX + query.caret.minX - 14), max(0, barFrame.width - 260))
        return (matches, x)
    }

    /// The apps and connectors that fit the words at the caret, just above the field. It is handed up
    /// to the page (`bottomBar` draws it), so the bar never grows and the conversation never moves
    /// when it opens, and its taps land: drawn outside the bar's own frame, they went through to the
    /// conversation. It grows out of the caret's corner on a soft spring, and only fades with Reduce Motion.
    private var mentionFloat: MentionFloat? {
        guard let shown = mentionMatches else { return noticeFloat }
        let picker = MentionPicker(matches: shown.matches, pick: { mentions.pick($0) }, dismiss: { mentions.dismiss() })
            .padding(.bottom, 4)
        return MentionFloat(ids: shown.matches.map(\.id), origin: CGPoint(x: barFrame.minX + shown.x, y: barFrame.minY),
                            reduceMotion: reduceMotion, view: AnyView(picker))
    }

    /// The current notice, as wide as the bar, just above it (while no mention list is open).
    private var noticeFloat: MentionFloat? {
        guard let notice = notices.current, !adding, barFrame.width > 0 else { return nil }
        let view = NoticeView(notice: notice, act: { notices.act(notice.id) }, dismiss: { notices.dismiss(notice.id) })
            .frame(width: barFrame.width)
            .padding(.bottom, 8)
            .task(id: notice.id) {
                guard let lasts = notice.lasts else { return }
                try? await Task.sleep(for: lasts)
                if !Task.isCancelled { notices.clear(notice.id) }
            }
        return MentionFloat(ids: ["notice." + notice.id, notice.title, notice.message ?? ""], origin: CGPoint(x: barFrame.minX, y: barFrame.minY),
                            reduceMotion: reduceMotion, view: AnyView(view))
    }

    private func pickApp(_ app: AppPickerEntry, replacing length: Int = 0, keepFocus: Bool = false) {
        let result = AppPickerCatalog.insertApp(
            app,
            into: input,
            cursorUTF16: editorBridge.plainCursorUTF16,
            replacing: length
        )
        editorBridge.scheduleCursor(result.cursorUTF16)
        input = result.text
        RecentAppsStore.shared.record(app.id)
        MentionRecents.used(app.id)
        recentAppsVersion += 1
        adding = false
        if keepFocus {
            DispatchQueue.main.async { focused = true }
        }
    }

    private func addPhotos(_ items: [PhotosPickerItem], generation: UUID) async {
        await ComposerPhotoImport.read(items, stillCurrent: { generation == attachmentDraft.generation }, load: {
            try? await $0.loadTransferable(type: Data.self)
        }, receive: { data in
            guard let data else {
                problem = AppLocalization.text(LocalizedStringResource("Couldn’t read this file."))
                return
            }
            add { try AttachmentReader.photo(data) }
        })
    }

    /// One more photo or PDF, up to the limit; a file Poki can't read says so.
    @discardableResult
    private func add(_ read: () throws -> ChatAttachment) -> UUID? {
        guard canAddAttachments else { return nil }
        do {
            let item = try read()
            withAnimation(.snappy) { attachments.append(item) }
            return item.id
        } catch AttachmentReader.Failure.tooLarge {
            problem = AppLocalization.text(LocalizedStringResource("Text files must be 100 KB or smaller."))
        } catch AttachmentReader.Failure.invalidUTF8 {
            problem = AppLocalization.text(LocalizedStringResource("This text file must use UTF-8 encoding."))
        } catch AttachmentReader.Failure.unsupported {
            problem = AppLocalization.text(LocalizedStringResource("Only images, PDFs, JSON, Markdown, and plain text files can be added."))
        } catch {
            problem = AppLocalization.text(LocalizedStringResource("Couldn’t read this file."))
        }
        return nil
    }

    /// One button: talk when the field is empty, send when it has words, stop while a task runs. Poki's
    /// blue while it is yours to press for Poki; ink while it stops a task, with the task's progress
    /// as a ring around it.
    private var mainButton: some View {
        // While a question waits, words in the field send it as the answer; empty, the button stops.
        let running = self.running && !(answering && hasText)
        return Button {
            guard !isSettingsPreview else { previewTaps += 1; return }
            // On an empty field: Talk with Poki at once. Dictation has its own
            // button beside this one. Without a voice key `openVoice` has the field say so.
            if running { stop() } else if canSend { submit() } else { dictation.stop(model); openVoice() }
        } label: {
            Image(systemName: running ? "stop.fill" : canSend ? "arrow.up" : "waveform")
                .font(.allo(.body, .semibold))
                .contentTransition(.symbolEffect(.replace))
                .foregroundStyle(running ? Tint.onSolid : .white)
                .frame(width: buttonDiameter, height: buttonDiameter)
                .background(running ? Tint.solid : Tint.blue, in: .circle)
                .overlay {
                    if running {
                        // How far the task is; a short arc from the start, so it reads as a ring.
                        Circle().trim(from: 0, to: max(0.06, min(progress ?? 0.06, 1)))
                            .stroke(Tint.blue, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                            .rotationEffect(.degrees(-90)).padding(1.5)
                            .animation(.easeInOut(duration: 0.4), value: progress)
                    }
                }
                .frame(width: buttonHitSide, height: buttonHitSide)
                .contentShape(.interaction, Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(running ? "Stop" : canSend ? "Send" : "Talk with Poki"))
        .accessibilityIdentifier("\(controlIdentifierPrefix).main")
        .accessibilityShowsLargeContentViewer {
            Label(running ? "Stop" : canSend ? "Send" : "Talk with Poki",
                  systemImage: running ? "stop.fill" : canSend ? "arrow.up" : "waveform")
        }
        .contextMenu {
            if !running, hasText {
                Button("New Line", systemImage: "return") {
                    input.append("\n")
                    focused = true
                }
            }
        }
    }

    private func submit() {
        if waitingForAnswer && !attachments.isEmpty {
            problem = ChatModel.attachmentsNotAllowedWithAnswerMessage
            return
        }
        guard !running || answering && hasText, canSend else { return }
        guard !editorBridge.isComposingMarkedText else { return }
        problem = nil
        dictation.cancel(model)
        let text = input
        send(text, attachments)
        MentionRecents.sent(text)
        mentions.update(nil)
        adding = false
        withAnimation(.snappy) { attachmentDraft.reset() }
        photoAssets = [:]
        sends += 1
        sent = (text, Date())
        editorBridge.willReplaceTextExternally()
        input = ""
        // Once more after the keyboard has settled, for a commit that arrives in pieces.
        // A new conversation or another send owns a different draft by then.
        let generation = attachmentDraft.generation
        Task { @MainActor in
            #if DEBUG
            await ComposerDraftUITestFixture.cleanup.wait()
            defer { ComposerDraftUITestFixture.cleanup.finished = true }
            #endif
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, attachmentDraft.generation == generation else { return }
            if input == text {
                editorBridge.willReplaceTextExternally()
                input = ""
            }
        }
    }
}

/// Dictation into the message field (Apple's speech recognition, on the device when it can), separate
/// from the live conversation: it only writes words, it never sends them.
@MainActor
@Observable
final class FieldDictation {
    /// The setting (Settings › Voice) that shows the microphone beside Send.
    nonisolated static let buttonKey = "pokiDictationButton"
    /// Shown unless turned off: the field's main button starts a talk with Poki,
    /// so the microphone is the one way to dictate.
    nonisolated static let buttonShown = true
    /// Set once the first launch of the version with this setting has decided it (see `keepButtonForUpgrade`).
    nonisolated static let buttonSettledKey = "pokiDictationButton.settled"

    /// Earlier versions always showed the microphone, and the setting defaults to hidden, so a person
    /// updating from one would lose it. The first launch with the setting turns it on for someone who
    /// used the app before; a fresh install keeps the default (hidden). "Used before" is any trace an earlier
    /// version left (`EarlierVersion`). Once only, so a person who turns it off later keeps it off, and one
    /// who installed fresh and used the app for a while is not mistaken for an upgrade. Call it before
    /// anything reads the setting.
    nonisolated static func keepButtonForUpgrade(defaults: UserDefaults = .standard, sessionsFolder: URL = SessionStore.defaultFolder) {
        guard !defaults.bool(forKey: buttonSettledKey) else { return }
        defer { defaults.set(true, forKey: buttonSettledKey) }
        guard defaults.object(forKey: buttonKey) == nil else { return }
        if EarlierVersion.leftTraces(defaults: defaults, sessionsFolder: sessionsFolder) {
            defaults.set(true, forKey: buttonKey)
        }
    }
    private(set) var on = false
    private(set) var text = ""
    private(set) var base = ""
    private(set) var problem: String?
    private var engine: Dictation?
    /// Between the tap and the microphone being on (the permission question can sit in between).
    private var starting = false
    private var generation = UUID()

    func start(_ model: AppModel, after current: String, allowed: @escaping @MainActor () async -> Bool = { await Dictation.allowed() }) {
        guard !on, !starting else { return }
        model.prepareForTask()
        starting = true
        let currentGeneration = UUID()
        generation = currentGeneration
        problem = nil
        let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
        base = trimmed.isEmpty ? "" : trimmed + " "
        text = ""
        Task {
            let allowed = await allowed()
            guard generation == currentGeneration, starting else { return }
            guard allowed else {
                starting = false
                problem = AppLocalization.text(LocalizedStringResource("Poki needs the microphone and speech recognition. Allow them in Settings › Poki."))
                return
            }
            guard starting else { return }
            starting = false
            let engine = Dictation()
            engine.onHeard = { [weak self] heard in
                guard let self, self.generation == currentGeneration, self.on else { return }
                self.text = heard
            }
            model.background.pauseAudio()
            do {
                try engine.listen()
                self.engine = engine
                on = true
            } catch {
                model.background.resumeAudio()
                problem = error.localizedDescription
            }
        }
    }

    /// Send was tapped: dictation ends, also one that was still asking for the microphone.
    func cancel(_ model: AppModel) {
        stop(model)
    }

    func stop(_ model: AppModel) {
        starting = false
        generation = UUID()
        guard on, let engine else { return }
        on = false
        self.engine = nil
        engine.cancel()
        if !model.voice.isOn {
            model.background.resumeAudio()
        }
    }
}

// MARK: Live voice

/// What was said in the live conversation, as bubbles under the chat: your words (grey while Poki is
/// still hearing them), Poki's answers, and its steps as grey lines.
struct LiveVoiceTranscript: View {
    var voice: VoiceModel
    @Environment(\.colorScheme) private var scheme
    /// Words still being heard are lighter than words said. On the light page a bubble much lighter
    /// than that all but disappears into the ground.
    private var hearing: Double { scheme == .dark ? 0.6 : 0.85 }

    var body: some View {
        if voice.isOn || !voice.lines.isEmpty {
            let lines = voice.lines
            LazyVStack(spacing: 4) {
                Label(voice.isOn ? LocalizedStringKey("Talk with Poki") : LocalizedStringKey("Voice conversation"), systemImage: "waveform")
                    .font(.allo(.caption, .medium)).foregroundStyle(ChatColor.secondary)
                    .padding(.top, 12).padding(.bottom, 4).frame(maxWidth: .infinity)
                ForEach(Array(lines.enumerated()), id: \.element.id) { i, line in
                    let pending = i == lines.count - 1 && line.role == .you && voice.phase == .hearing
                    switch line.role {
                    case .you:
                        MessageBubble(direction: .outgoing, text: line.text, tail: true).opacity(pending ? hearing : 1)
                    case .poki:
                        MessageBubble(direction: .incoming, text: line.text, tail: true)
                    case .tool, .note:
                        StatusLine(glyph: .none, text: line.text)
                    }
                }
                if voice.phase == .hearing, lines.last?.role != .you {
                    MessageBubble(direction: .outgoing, text: AppLocalization.text(LocalizedStringResource("Listening…")), tail: true).opacity(hearing)
                }
            }
            .animation(PlanMotion.enter, value: voice.lines.count)
        }
    }
}

/// The mention list the message field hands up, with where its bottom-leading corner goes (global).
struct MentionFloat: Equatable {
    var ids: [String]
    var origin: CGPoint
    var reduceMotion: Bool
    var view: AnyView
    static func == (a: MentionFloat, b: MentionFloat) -> Bool { a.ids == b.ids && a.origin == b.origin && a.reduceMotion == b.reduceMotion }
}

struct MentionFloatKey: PreferenceKey {
    static let defaultValue: MentionFloat? = nil
    static func reduce(value: inout MentionFloat?, nextValue: () -> MentionFloat?) { value = value ?? nextValue() }
}

/// Draws the mention list over the page, just above the message field, so opening it moves nothing.
struct MentionFloatLayer: View {
    let float: MentionFloat?

    var body: some View {
        GeometryReader { proxy in
            let frame = proxy.frame(in: .global)
            ZStack(alignment: .bottomLeading) {
                Color.clear.allowsHitTesting(false)
                if let float {
                    float.view
                        .fixedSize()
                        .padding(.leading, max(0, float.origin.x - frame.minX))
                        .padding(.bottom, max(0, frame.maxY - float.origin.y))
                        .transition(float.reduceMotion ? .opacity : .asymmetric(
                            insertion: .opacity.combined(with: .scale(scale: 0.9, anchor: .bottomLeading)).combined(with: .offset(y: 10)),
                            removal: .opacity.combined(with: .scale(scale: 0.96, anchor: .bottomLeading))))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            .animation(float?.reduceMotion == true ? .easeOut(duration: 0.15) : .spring(duration: 0.34, bounce: 0.2), value: float == nil)
            .animation(.snappy(duration: 0.2), value: float?.ids)
        }
        .ignoresSafeArea()
    }
}
