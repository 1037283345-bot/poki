import PokiCore
import SwiftUI

// Settings (ESP-469; before it Poki's profile, ESP-326 board "09 Poki") opens from the bottom of the
// conversations. It replaced the earlier details screen and its "More Settings" layer. Every part of Poki a
// person looks for by name is a row of its own on this page (Connection, Models, Voice Interaction,
// Approvals, Screen History, Activity Log, Face ID & Passcode, Automatic Unlock, Agents, Senses, Memory, Archived Conversations, Signing & Updates, Notifications, Appearance, Language), and
// what only a few need is on one page, Advanced, by where it came from. Nothing has two ways in: the
// approval method is changed on Poki's card in the chat only. The rows are PokiSettingsKit's.

/// Settings: Poki on top, as a group of rows like the groups under it (the owner, 2026-11-13: not a
/// card of its own): the bear and its name, where Poki stands, Senses and Memory. Then any problem
/// that keeps Poki from working, and the parts of Poki in three groups of rows.
struct PokiDetailsView: View {
    @Environment(AppModel.self) private var model
    @Environment(ChatModel.self) private var chat
    @Environment(\.dismiss) private var dismiss
    var openSetup: () -> Void
    /// Opens a run in the chat (from the Activity Log).
    var openSession: (String, UUID?) -> Void = { _, _ in }
    var searchJump: ConversationSearchJump? = nil
    var onSearchJumpApplied: (UUID) -> Void = { _ in }
    var sessionStore: SessionStore = .shared
    @Binding var path: NavigationPath
    @ObservedObject private var capture = HistoryCapture.shared
    @ObservedObject private var lock = HistoryLock.shared
    /// Bumped when the chosen model changes, so the Models row's value redraws (ModelKeys is not observable).
    @State private var modelVersion = 0

    private var isSample: Bool { UserDefaults.standard.bool(forKey: "pokiDetailsSample") }
    private static let lastRow = "details.lastRow"

    var body: some View {
        let power = isSample ? PowerTile.pause : PowerTile.card(model: model)
        let status = isSample ? PokiStatus(.ready) : PokiStatusCopy.card(PokiStatus.current(model: model, chat: chat), power: power)
        NavigationStack(path: $path) {
            ScrollViewReader { scroll in
            List {
                Section {
                    // Poki's row only shows, its status right after its name (the owner, Nov 20 2026: no
                    // Status row of its own). Connection's Automation switch turns Poki on and pauses it.
                    PokiNameRow(mood: status.mood, status: PokiStatusCopy.word(status))
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("details.status")
                    // Senses and Memory, one plain row each (the owner, Nov 20 2026: each showed twice
                    // while f1a436ae's cards sat under these rows). Senses holds every sense, its
                    // history and its ask bar; Memory holds the library and its ask bar.
                    // With Screen History on, the system prompt comes first and Senses opens after it.
                    UnlockLink(whenOff: true, go: { path.append(DetailsRoute.screenHistory) }) {
                        SettingsRow(title: "Senses", symbol: "clock.arrow.circlepath", value: screenHistoryValue)
                    }
                    .accessibilityIdentifier("details.senses")
                    NavigationLink(value: SettingsRoute.memory) {
                        SettingsRow(title: "Memory", symbol: "bookmark", value: "\(isSample ? 10 : RoutineStore.shared.notes.count + RoutineStore.shared.usableSkills.count)")
                    }
                    .accessibilityIdentifier("moreSettings.memory")
                }

                if !isSample {
                    let issues = Issue.current(model)
                    if !issues.isEmpty {
                        Section {
                            ForEach(issues) { issue in
                                DetailsIssueRow(issue: issue, openSetup: { path.append(DetailsRoute.connection) })
                            }
                        }
                        .accessibilityIdentifier("details.issues")
                    }
                }

                // What Poki works with.
                Section {
                    NavigationLink(value: DetailsRoute.connection) {
                        SettingsRow(title: "Setup", symbol: "checklist", value: connectionValue,
                                    valueIsAction: !isSample && !model.setupReadyForUse)
                    }
                    .accessibilityIdentifier("details.hands")
                    NavigationLink(value: DetailsRoute.model) {
                        SettingsRow(title: "Models", symbol: "sparkles", value: brainValue, valueIsAction: !hasModel)
                            .id(modelVersion)
                    }
                    .accessibilityIdentifier("details.accountsAndModels")
                    // Services the chat's model reaches directly (remote MCP servers), each with its accounts.
                    NavigationLink(value: DetailsRoute.connectors) {
                        SettingsRow(title: "Connectors", symbol: "puzzlepiece.extension", value: connectorsValue)
                    }
                    .accessibilityIdentifier("details.connectors")
                    NavigationLink(value: DetailsRoute.mac) {
                        SettingsRow(title: "Mac", symbol: "laptopcomputer", value: macRowState.value,
                                    warns: macRowState.warns, dot: macRowState.dot)
                    }
                    .accessibilityIdentifier("details.mac")
                    // Named for what is on it: the dictation button and Poki's voice. Live voice starts in the chat.
                    NavigationLink(value: DetailsRoute.voice) {
                        SettingsRow(title: "Voice Interaction", symbol: "mic")
                    }
                    .accessibilityIdentifier("details.voice")
                } header: {
                    Group {
                        SettingsHeader("How Poki Works")
                    }
                    .settingsHeader()
                }

                // What Poki may do and read, and who else may use it.
                Section {
                    // Approvals, Screen History, the Activity Log and Face ID & Passcode, a page each, right
                    // here rather than under a Security row (the owner, Nov 21 2026). A row that leads
                    // behind the lock asks the system prompt before it opens its page.
                    NavigationLink(value: DetailsRoute.approvals) {
                        SettingsRow(title: "Approvals", symbol: "checkmark.shield", value: model.approvalMode.title)
                    }
                    .accessibilityIdentifier("moreSettings.approvals")
                    UnlockLink(whenOff: true, go: { path.append(DetailsRoute.screenHistorySettings) }) {
                        SettingsRow(title: "Screen History", symbol: "rectangle.stack",
                                    value: AppLocalization.text(capture.enabled ? LocalizedStringResource("On") : LocalizedStringResource("Off")))
                    }
                    .accessibilityIdentifier("security.screenHistory")
                    NavigationLink(value: DetailsRoute.history) {
                        SettingsRow(title: "Activity Log", symbol: "list.bullet.rectangle")
                    }
                    .accessibilityIdentifier("details.activity")
                    UnlockLink(go: { path.append(DetailsRoute.lockSettings) }) {
                        SettingsRow(title: LocalizedStringKey(lock.biometricsName == "Touch ID" ? "Touch ID & Passcode" : "Face ID & Passcode"),
                                    symbol: lock.biometricsSymbol, warns: !lock.biometricsReady)
                    }
                    .accessibilityIdentifier("security.lock")
                    if model.supportsAutoUnlock || model.autoUnlock.enabled {
                        NavigationLink(value: DetailsRoute.autoUnlock) {
                            SettingsRow(title: "Automatic Unlock", symbol: "lock.open",
                                        value: autoUnlockValue, warns: autoUnlockWarns)
                        }
                        .accessibilityIdentifier("security.autoUnlock")
                    }
                    NavigationLink(value: DetailsRoute.agents) {
                        SettingsRow(title: "External Connections", symbol: "chevron.left.forwardslash.chevron.right", value: agentsValue)
                    }
                    .accessibilityIdentifier("moreSettings.agentsAndRelay")
                } header: {
                    Group {
                        SettingsHeader("Safety and Access")
                    }
                    .settingsHeader()
                }

                // The app itself.
                Section {
                    NavigationLink(value: DetailsRoute.conversations) {
                        SettingsRow(title: "Archived Conversations", symbol: "archivebox", value: isSample ? "3" : archivedValue)
                    }
                    .accessibilityIdentifier("details.searchConversations")
                    NavigationLink(value: DetailsRoute.updates) {
                        SettingsRow(title: "Signing & Updates", symbol: "signature", value: updatesValue, warns: updateWaits)
                    }
                    .accessibilityIdentifier("moreSettings.updates")
                    SettingsNotificationsRow()
                        .accessibilityIdentifier("moreSettings.notifications")
                    NavigationLink(value: DetailsRoute.appearance) {
                        SettingsRow(title: "Appearance", symbol: "circle.lefthalf.filled", value: AppLocalization.text(appearance.title))
                    }
                    .accessibilityIdentifier("details.appearance")
                    NavigationLink(value: DetailsRoute.interfaceSize) {
                        SettingsRow(title: "Interface Size", symbol: "textformat.size")
                    }
                    .accessibilityIdentifier("general.interfaceSize")
                    NavigationLink(value: DetailsRoute.composer) {
                        SettingsRow(title: "Input Field", symbol: "text.cursor")
                    }
                    .accessibilityIdentifier("general.composer")
                    NavigationLink(value: DetailsRoute.language) {
                        SettingsRow(title: "Language", symbol: "globe", value: LanguageSettingsView.selectionTitle)
                    }
                    .accessibilityIdentifier("details.language")
                    NavigationLink(value: DetailsRoute.advanced) {
                        SettingsRow(title: "Advanced", symbol: "slider.horizontal.3")
                    }
                    .accessibilityIdentifier("details.health")
                    NavigationLink(value: DetailsRoute.about) {
                        SettingsRow(title: "About", symbol: "info.circle")
                    }
                    .accessibilityIdentifier("details.about")
                    .id(Self.lastRow)
                } header: {
                    Group {
                        SettingsHeader("This App")
                    }
                    .settingsHeader()
                } footer: {
                    Group {
                        Text(verbatim: "Poki \(model.signer.installedVersion) (\(model.signer.installedBuild))")
                            .monospacedDigit()
                            .frame(maxWidth: .infinity)
                            .padding(.top, 12)
                    }
                    .settingsFooter()
                }
            }
            .settingsPage()
            // `-pokiSettingsEnd YES` opens the page at its end, for the build's screenshot of the rows
            // below the first screen.
            .task {
                guard UserDefaults.standard.bool(forKey: "pokiSettingsEnd") else { return }
                try? await Task.sleep(for: .seconds(0.6))
                scroll.scrollTo(Self.lastRow, anchor: .center)
            }
            }
            .navigationTitle(AppLocalization.text("Settings"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                        .accessibilityIdentifier("details.done")
                }
            }
            // Every page under Settings takes the same ground and the same round icons.
            .navigationDestination(for: DetailsRoute.self) { route in
                Group { switch route {
                case .model:
                    ModelSettingsView()
                case .voiceKey:
                    ModelSettingsView(opensVoiceKey: true)
                case .connectors:
                    ConnectorsView()
                case .mac:
                    MacPairingSettingsView()
                case .history:
                    ActionLogView(openSession: { id in openSession(id, nil) })
                case .conversations:
                    ConversationsSettingsView(openSession: { id, entryID in openSession(id, entryID) })
                case .screenHistory:
                    // Senses opens on the history itself; its settings are a button on it.
                    HistoryPage(asSenses: true)
                case .voice:
                    VoiceView(embedded: true)
                case .connection:
                    SetupSettingsPage(path: $path)
                case .advanced:
                    AdvancedSettingsView()
                case .agents:
                    AgentsAndRelayView(path: $path)
                case .updates:
                    SigningUpdatesPage()
                case .approvals:
                    ApprovalsSettingsView()
                case .screenHistorySettings:
                    HistoryGate(whenOff: true) { ScreenHistorySettingsView() }
                case .lockSettings:
                    HistoryLockSettings()
                case .autoUnlock:
                    AutoUnlockSettingsView()
                case .appearance:
                    AppearanceView()
                case .sessionPreview(let id, let entryID):
                    SessionView(id: id,
                                back: { if !path.isEmpty { path.removeLast() } },
                                searchJump: searchJump?.sessionID == id ? searchJump : nil,
                                onSearchJumpApplied: onSearchJumpApplied,
                                sessionStore: sessionStore,
                                readOnly: true,
                                revealedSearchEntryID: entryID)
                case .interfaceSize:
                    InterfaceSizeSettingsView()
                case .composer:
                    ComposerSettingsView()
                case .language:
                    LanguageSettingsView()
                case .about:
                    AboutSettingsView()
                } }
                .settingsPage()
            }
            .navigationDestination(for: SetupStep.self) { SetupStepPage(step: $0).settingsPage() }
            .navigationDestination(for: SettingsRoute.self) { route in
                SettingsDestination(route: route, push: { path.append($0) }, pop: { if !path.isEmpty { path.removeLast() } })
                    .settingsPage()
            }
            .onReceive(NotificationCenter.default.publisher(for: ModelKeys.changed)) { _ in modelVersion += 1 }
            .task(id: model.voice.macForward.configRevision) {
                guard !isSample else { return }
                await model.voice.probeMacForwardConnectionIfNeeded()
            }
            .sheet(isPresented: Bindable(model.signer).needsCodeSheet) { VerificationCodeSheet() }
        }
        .modifier(MacPairingStatusBanner())
    }

    private var macRowState: MacSettingsHomeRowState {
        if isSample { return .unpaired }
        return MacSettingsHomeRowState.resolve(
            config: model.voice.observedMacForwardConfig,
            probeState: model.voice.macForward.probeState
        )
    }

    private var hasModel: Bool { isSample || ModelKeys.hasUsableKey(in: model.storage) }
    private var brainValue: String {
        if isSample { return "6.1 Terra" }
        return hasModel ? ModelKeys.selectedShortModelName(in: model.storage) : AppLocalization.text(LocalizedStringResource("Add Model"))
    }

    private var connectorsValue: String? {
        let count = isSample ? 2 : MCPConnectors.shared.connected.count
        return count == 0 ? nil : "\(count)"
    }

    /// Setup first, then whether Poki is on.
    private var connectionValue: String {
        if isSample { return AppLocalization.text(LocalizedStringResource("On")) }
        if model.computerPrepared { return AppLocalization.text(LocalizedStringResource("Computer Preparation")) }
        if !model.setupReadyForUse {
            return AppLocalization.text(LocalizedStringResource("Finish Setup"))
        }
        if !model.sessionOn { return AppLocalization.text(LocalizedStringResource("Off")) }
        return model.ownerPaused ? AppLocalization.text(LocalizedStringResource("Paused")) : AppLocalization.text(LocalizedStringResource("On"))
    }

    private var agentsValue: String {
        if isSample { return AppLocalization.text(LocalizedStringResource("\(2) Connected")) }
        if model.relayAddress == nil || !model.relayEnabled { return AppLocalization.text(LocalizedStringResource("Off")) }
        if model.relayStatus.isOffline { return Health.relay(model).word }
        let count = model.identity.secrets.count
        return count == 0 ? AppLocalization.text(LocalizedStringResource("None yet")) : AppLocalization.text(LocalizedStringResource("\(count) Connected"))
    }

    private var archivedValue: String? {
        let count = SessionStore.shared.archivedSessions.count
        return count == 0 ? nil : "\(count)"
    }

    private var screenHistoryValue: String {
        let on = !isSample && HistoryCapture.isEnabled
        return AppLocalization.text(LocalizedStringResource(on ? "On" : "Off"))
    }

    private var autoUnlockWarns: Bool {
        model.autoUnlock.deletionFailed || (model.autoUnlock.enabled && model.autoUnlock.needsPasscode)
    }

    private var autoUnlockValue: String {
        if model.autoUnlock.deletionFailed {
            return AppLocalization.text(LocalizedStringResource("Try Again"))
        }
        if model.autoUnlock.enabled && model.autoUnlock.needsPasscode {
            return AppLocalization.text(LocalizedStringResource("Update Passcode"))
        }
        return AppLocalization.text(model.autoUnlock.enabled ? LocalizedStringResource("On") : LocalizedStringResource("Off"))
    }

    private var updateWaits: Bool { !isSample && (model.signer.sessionExpired || model.signer.updateNotReady || model.signer.next?.kind == "update") }
    /// The version is the page's last line, so the row only speaks up when an update waits, or when
    /// Apple's sign-in ran out and nothing renews until the owner signs in again.
    private var updatesValue: String? {
        if !isSample, model.signer.sessionExpired { return AppLocalization.text(LocalizedStringResource("Sign In Again")) }
        return updateWaits ? AppLocalization.text(LocalizedStringResource("Update Available")) : nil
    }

    @AppStorage(Appearance.key) private var appearanceChoice = Appearance.automatic.rawValue
    private var appearance: Appearance { Appearance(rawValue: appearanceChoice) ?? .automatic }
}

enum DetailsRoute: Hashable {
    case model, connectors, mac, history, conversations, screenHistory, voice, connection, advanced, agents, updates, approvals, appearance, language, interfaceSize, composer, about
    // Keep the selected message with this read-only destination after its one-shot scroll.
    case sessionPreview(String, entryID: UUID?)
    /// Screen History's settings (the page the Senses gear opens too), Face ID & Passcode, and Automatic Unlock.
    case screenHistorySettings, lockSettings, autoUnlock
    /// Models, with the OpenAI key's form open (or Live Voice, when the key is there but turned off):
    /// where Talk with Poki without a key leads.
    case voiceKey
}

/// Settings > Archived Conversations: the archived conversations, each one line as in the drawer, to open, bring
/// back or delete; and a search through every conversation, archived or not.
/// Results are computed only from saved local session records. No message leaves the device.
struct ConversationSearchHit: Identifiable {
    let session: SavedSession
    let entryID: UUID?
    let detail: String
    enum Author: Equatable, Sendable {
        case you, task, poki, browser, agent(String)
    }
    let author: Author?
    let at: Date?
    var id: String { session.id + ":" + (entryID?.uuidString ?? "title") }
}

/// Search every saved message body, not just each conversation's name and last line.
/// The cap bounds the list shown while still searching from the newest conversations first.
enum ConversationSearchIndex {
    static let displayLimit = 150

    /// Immutable, Sendable search data: sessions and SwiftUI view state never cross actor boundaries.
    struct IndexedMessage: Sendable {
        let id: UUID
        let text: String
        let author: ConversationSearchHit.Author?
        let at: Date
    }

    struct IndexedSession: Sendable {
        let sessionID: String
        let metadata: [String]
        let lastLine: String
        let messages: [IndexedMessage]
    }

    struct Match: Sendable {
        let sessionID: String
        let entryID: UUID?
        let detail: String
        let author: ConversationSearchHit.Author?
        let at: Date?
    }

    /// Build only when session data changes, not on each character or body evaluation.
    static func snapshot(in sessions: [SavedSession]) -> [IndexedSession] {
        sessions.map { session in
            IndexedSession(
                sessionID: session.id,
                metadata: [session.name, session.title, session.client ?? "",
                           session.customName ?? "", session.autoName ?? ""],
                lastLine: session.lastLine,
                messages: session.entries.reversed().compactMap { entry in
                    guard let text = searchableText(entry) else { return nil }
                    return IndexedMessage(id: entry.id, text: text, author: author(entry), at: entry.at)
                }
            )
        }
    }

    /// The actual full-text filtering runs from a cancellable detached task in the UI.
    static func search(_ snapshot: [IndexedSession], query: String,
                       limit: Int = displayLimit) -> [Match] {
        guard limit > 0 else { return [] }
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if needle.isEmpty {
            return Array(snapshot.prefix(limit)).map { session in
                Match(sessionID: session.sessionID, entryID: nil,
                      detail: session.lastLine, author: nil, at: nil)
            }
        }

        var found: [Match] = []
        for session in snapshot {
            if Task.isCancelled { return [] }
            let metadataMatches = session.metadata.contains { $0.localizedStandardContains(needle) }
            if metadataMatches {
                found.append(Match(sessionID: session.sessionID, entryID: nil,
                                   detail: session.lastLine, author: nil, at: nil))
                if found.count == limit { break }
            }

            var messageMatches = false
            for entry in session.messages {
                if Task.isCancelled { return [] }
                guard entry.text.localizedStandardContains(needle) else { continue }
                messageMatches = true
                found.append(Match(sessionID: session.sessionID, entryID: entry.id,
                                   detail: excerpt(entry.text, around: needle),
                                   author: entry.author, at: entry.at))
                if found.count == limit { break }
            }
            if found.count == limit { break }

            // A metadata result already uses the same sessionID:title identity.
            if !metadataMatches && !messageMatches && session.lastLine.localizedStandardContains(needle) {
                found.append(Match(sessionID: session.sessionID, entryID: nil,
                                   detail: session.lastLine, author: nil, at: nil))
                if found.count == limit { break }
            }
        }
        return found
    }

    /// Reattach result IDs to current saved records after background search completes.
    /// Both the live search view and tests use this resolver: a deleted session or replaced
    /// message must not leave a result that cannot be opened.
    static func resolve(_ matches: [Match], in sessions: [SavedSession]) -> [ConversationSearchHit] {
        let saved = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { current, _ in current })
        return matches.compactMap { match in
            guard let session = saved[match.sessionID], hasTarget(match.entryID, in: session) else { return nil }
            return ConversationSearchHit(session: session, entryID: match.entryID,
                                         detail: match.detail, author: match.author, at: match.at)
        }
    }

    static func hasTarget(_ entryID: UUID?, in session: SavedSession) -> Bool {
        guard let entryID else { return true }
        return session.entries.contains { $0.id == entryID }
    }

    static func searchableText(_ entry: ChatEntry) -> String? {
        switch entry.kind {
        case .you(let text, _), .poki(let text), .answer(let text), .step(let text, _), .request(let text, _):
            return text
        case .question(let question):
            return question.text
        case .plan(let steps):
            return ([entry.title ?? ""] + steps.map(\.text)).joined(separator: " ")
        case .note(.problem(let text)), .note(.modelApproved(let text)), .note(.modelDeclined(let text)):
            return text
        case .note(.approval(let approval)):
            return [approval.summary, approval.app, approval.why, approval.reason]
                .filter { !$0.isEmpty }.joined(separator: " ")
        case .browser(let visit):
            return [visit.title, visit.host].filter { !$0.isEmpty }.joined(separator: " ")
        case .card(let card):
            // Index the user-visible app and item titles, not action templates or opaque fields.
            return ([card.app] + card.items.map(\.title)).joined(separator: " ")
        case .time, .note:
            return nil
        }
    }

    private static func author(_ entry: ChatEntry) -> ConversationSearchHit.Author? {
        switch entry.kind {
        case .you, .answer: return .you
        case .request(_, let from): return .agent(from)
        case .poki, .question: return .poki
        case .plan, .step, .note, .card: return .task
        case .browser: return .browser
        case .time: return nil
        }
    }

    static func excerpt(_ raw: String, around needle: String) -> String {
        let text = raw.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        guard let match = text.localizedStandardRange(of: needle) else { return String(text.prefix(130)) }
        let start = text.index(match.lowerBound, offsetBy: -46, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(match.upperBound, offsetBy: 75, limitedBy: text.endIndex) ?? text.endIndex
        return (start == text.startIndex ? "" : "…") + String(text[start..<end])
            + (end == text.endIndex ? "" : "…")
    }
}

private struct ConversationsSettingsView: View {
    var openSession: (String, UUID?) -> Void
    @State private var query = ""
    @Environment(\.locale) private var viewLocale
    private var store: SessionStore { SessionStore.shared }

    @State private var matches: [ConversationSearchHit] = []
    @State private var cachedSnapshot: [ConversationSearchIndex.IndexedSession] = []
    @State private var cachedRevision: UInt64?
    @State private var cachedLocale: String?
    @State private var publishedKey: SearchKey?

    private struct SearchKey: Equatable {
        let query: String
        let revision: UInt64
        let locale: String
    }

    private var searchKey: SearchKey {
        SearchKey(query: query.trimmingCharacters(in: .whitespacesAndNewlines),
                  revision: store.searchRevision, locale: viewLocale.identifier)
    }

    @MainActor private func refreshMatches(for key: SearchKey) async {
        guard !Task.isCancelled, key == searchKey else { return }
        guard !key.query.isEmpty else {
            matches = []
            publishedKey = key
            return
        }
        // Debounce before rebuilding the snapshot: a live task can save several
        // updates in quick succession, and a typed query need not rebuild the index.
        do { try await Task.sleep(for: .milliseconds(180)) }
        catch { return }
        guard !Task.isCancelled, key == searchKey else { return }

        if cachedRevision != key.revision || cachedLocale != key.locale {
            var updated: [ConversationSearchIndex.IndexedSession] = []
            for (index, session) in store.ordered.enumerated() {
                guard !Task.isCancelled, key == searchKey else { return }
                updated.append(contentsOf: ConversationSearchIndex.snapshot(in: [session]))
                if index % 8 == 7 { await Task.yield() }
            }
            guard !Task.isCancelled, key == searchKey else { return }
            cachedSnapshot = updated
            cachedRevision = key.revision
            cachedLocale = key.locale
        }
        let source = cachedSnapshot
        let text = key.query
        let work = Task.detached(priority: .userInitiated) {
            ConversationSearchIndex.search(source, query: text)
        }
        let hits = await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
        // A key change can precede SwiftUI cancelling the previous task.
        guard !Task.isCancelled, key == searchKey else { return }
        matches = ConversationSearchIndex.resolve(hits, in: store.ordered)
        publishedKey = key
    }

    /// A static resource key lets SwiftUI resolve the current environment locale at render time.
    /// Do not translate an external agent's arbitrary name or resolve speakers at search time.
    private func authorText(_ author: ConversationSearchHit.Author) -> Text {
        switch author {
        case .you: return Text("You", tableName: "ConversationSearch")
        case .task: return Text("Task", tableName: "ConversationSearch")
        case .poki: return Text(verbatim: "Poki")
        case .browser: return Text("Browser", tableName: "ConversationSearch")
        case .agent(let name): return Text(verbatim: name)
        }
    }

    var body: some View {
        let key = searchKey
        let searching = publishedKey != key
        let currentMatches = searching ? [] : matches
        List {
            if key.query.isEmpty {
                let archived = store.archivedSessions
                Section {
                    ForEach(archived) { session in
                        Button { openSession(session.id, nil) } label: {
                            ConversationTitle(session: session)
                                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                                .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button("Delete", systemImage: "trash", role: .destructive) { store.delete(session.id) }
                            Button("Unarchive", systemImage: "tray.and.arrow.up") { store.unarchive(session.id) }.tint(Tint.blue)
                        }
                        .contextMenu {
                            Button("Unarchive", systemImage: "tray.and.arrow.up") { store.unarchive(session.id) }
                            Button("Delete", systemImage: "trash", role: .destructive) { store.delete(session.id) }
                        }
                        .accessibilityIdentifier("archived.row")
                    }
                }
                if archived.isEmpty {
                    ContentUnavailableView("No Archived Conversations", systemImage: "archivebox",
                                           description: Text("Conversations you archive appear here."))
                        .listRowBackground(Color.clear)
                }
            } else {
                ForEach(currentMatches) { hit in
                    Button {
                        guard publishedKey == searchKey, let session = store.session(hit.session.id),
                              ConversationSearchIndex.hasTarget(hit.entryID, in: session) else { return }
                        openSession(hit.session.id, hit.entryID)
                    } label: {
                        HStack(alignment: .top, spacing: 12) {
                            SessionAvatar(session: hit.session, size: 36)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: hit.session.name).foregroundStyle(Color(.label))
                                if let author = hit.author, let at = hit.at {
                                    HStack(spacing: 6) {
                                        authorText(author)
                                        Text(at, style: .date)
                                    }
                                    .font(.allo(.caption2)).foregroundStyle(Color(.secondaryLabel))
                                }
                                if !hit.detail.isEmpty {
                                    Text(verbatim: hit.detail).font(.allo(.subheadline))
                                        .foregroundStyle(Color(.secondaryLabel)).lineLimit(3)
                                }
                            }
                            Spacer(minLength: 0)
                            if hit.entryID != nil {
                                Image(systemName: "arrow.turn.down.right").foregroundStyle(.tertiary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier(hit.entryID == nil ? "search.session" : "search.message")
                }
                if searching {
                    ProgressView {
                        Text("Searching messages…", tableName: "ConversationSearch")
                    }
                    .frame(maxWidth: .infinity, minHeight: 64)
                } else if currentMatches.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
                if !searching && currentMatches.count == ConversationSearchIndex.displayLimit {
                    Text("Showing the first 150 results. Refine the search to see more.",
                         tableName: "ConversationSearch")
                        .font(.allo(.footnote)).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle(AppLocalization.text("Archived Conversations"))
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: Text("Search all messages", tableName: "ConversationSearch"))
        .task(id: key) {
            await refreshMatches(for: key)
        }
    }
}

/// The first row of Settings: the bear's face where the rows under it have their icon, and Poki's name.
private struct PokiNameRow: View {
    var mood: PokiMood
    /// Where Poki stands, beside its name: the dot and its word.
    var status: String
    @ScaledMetric(relativeTo: .body) private var face = SettingsRowMetrics.iconSize
    @ScaledMetric(relativeTo: .body) private var iconSpacing = SettingsRowMetrics.iconSpacing

    var body: some View {
        HStack(spacing: min(18, iconSpacing)) {
            Group {
                if let image = PokiMood.cutout(mood, small: true) {
                    Image(uiImage: image).resizable().interpolation(.high).scaledToFit()
                }
            }
            .frame(width: min(SettingsRowMetrics.maximumIconSize, face), height: min(SettingsRowMetrics.maximumIconSize, face))
            .background(mood == .paused ? Tint.night : Tint.portrait, in: .circle)
            .clipShape(.circle)
            .overlay(Circle().strokeBorder(Tint.ring, lineWidth: 1))
            .padding(.vertical, SettingsRowMetrics.iconLineInset)
            .accessibilityHidden(true)
            Text(verbatim: "Poki").font(.allo(.body, .semibold)).foregroundStyle(Color(.label))
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 6) {
                Circle().fill(mood.dot).frame(width: 7, height: 7).accessibilityHidden(true)
                Text(verbatim: status).font(.allo(.subheadline)).foregroundStyle(Color(.secondaryLabel)).lineLimit(1)
            }
            .padding(.leading, 2)
            Spacer(minLength: 8)
        }
        .animation(.easeInOut(duration: 0.3), value: mood)
    }
}

/// A plain button that dims while pressed, for tiles that draw their own surface.
struct PressedDimStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.6 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

// MARK: Setup

/// Setup (Connection before Nov 21 2026): whether Poki may act on this iPhone, then the setup list the
/// guide's last page shows (the iPhone's steps in one card, the shortcut, Models, Features, Agents)
/// with Guide Me, and the Live Activity's Ready.
struct SetupSettingsPage: View {
    @Environment(AppModel.self) private var model
    @Environment(ChatModel.self) private var chat
    @Binding var path: NavigationPath

    /// Why Poki could not start. A local task can start it; an outside agent can connect only once it is on.
    private var failure: Text? {
        if let failure = model.developerToolsFailure { return Text(failure).foregroundStyle(.red) }
        guard !model.sessionOn, !model.sessionStarting else { return nil }
        if let problem = model.problem {
            return Text(verbatim: AppLocalization.bundle.localizedString(forKey: problem, value: problem, table: nil)).foregroundStyle(.red)
        }
        return nil
    }

    var body: some View {
        List {
            // The passcode note when a task's start is waiting on it (the system alert can be dismissed).
            if model.passcodeConfirmationPending {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Enter Your Passcode Next").font(.allo(.headline))
                        Text(AppModel.passcodeHeadsUpMessage).font(.allo(.subheadline))
                    }
                    Button("Continue") { model.continueAfterPasscodeHeadsUp() }
                    Button("Cancel", role: .cancel) { model.cancelPasscodeHeadsUp() }
                }
            } else if let failure {
                Section {
                    failure.font(.allo(.subheadline))
                }
                .accessibilityIdentifier("connection.problem")
            }

            // The setup list the guide's last page shows, with Guide Me (onboarding). Show Ready is gone
            // (Security, Nov 21 2026: no Show Ready switch).
            SetupSections(path: $path, guideMe: true)
        }
        .navigationTitle(AppLocalization.text("Setup"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if !model.computerPrepared { model.loopback.resume(); model.diskImage.notice() }
        }
    }
}

// MARK: Advanced

/// Advanced, the one page of it: what only a few need, by the page it came from. Connection's automation
/// banner or runner, Voice's bridge on a Mac, Memory's run log for the maintainers, and the tools under
/// the hood (diagnostics, the log, testing options).
struct AdvancedSettingsView: View {
    @Environment(AppModel.self) private var model
    @AppStorage(ActivityController.capturePermissionKey) private var allowAgentToHideLiveActivity = true

    var body: some View {
        @Bindable var model = model
        let voice = model.voice
        List {
            Section {
                Toggle("Let Poki Hide the Live Activity", isOn: $allowAgentToHideLiveActivity)
            } footer: {
                Text("Poki can hide its Live Activity for a screenshot or recording. It returns after the task ends and you reopen Poki. Approvals and hand-offs still appear in notifications.")
            }

            // Main's Runner section. The in-process path has no Poki Runner to start or stop (ESP-152).
            if model.automationPath == .runner {
                Section {
                    LabeledContent("Runner", value: Health.runner(model).word)
                    Picker("Stop When Idle For", selection: $model.idleStopSeconds) {
                        ForEach(SettingsHome.idleChoices, id: \.0) { Text($0.1).tag($0.0) }
                    }
                    if model.runnerPaused {
                        Button("Start Now") { model.wakeRunner() }
                    } else {
                        Button("Stop Runner", role: .destructive) { model.pauseRunner() }.disabled(!model.approvals.isEmpty)
                    }
                } header: {
                    Group {
                        SettingsHeader("Connection")
                    }
                    .settingsHeader()
                } footer: {
                    Group {
                        Text("iOS shows the automation banner only while the runner is active. Poki starts it when needed and stops it when idle. Don’t close Poki Runner while an agent is working.")
                    }
                    .settingsFooter()
                }
            }

            // Shown as Voice's own Advanced was: with a bridge set, an answer timed, or no OpenAI key.
            if voice.lastTurnMS != nil || voice.bridge != nil || VoiceDirect.apiKey == nil {
                Section {
                    VoiceAdvancedRows()
                } header: {
                    Group {
                        SettingsHeader("Voice")
                    }
                    .settingsHeader()
                }
            }

            Section {
                DebugBundleRow()
                NavigationLink(value: SettingsRoute.diagnostics) {
                    SettingsRow(title: "Diagnostics", symbol: "stethoscope")
                }
                .accessibilityIdentifier("moreSettings.diagnostics")

                NavigationLink(value: SettingsRoute.log) {
                    SettingsRow(title: "Log", symbol: "doc.text")
                }
                .accessibilityIdentifier("moreSettings.log")

                NavigationLink { TestingOptionsView().settingsPage() } label: {
                    SettingsRow(title: "Testing Options", symbol: "testtube.2")
                }
                .accessibilityIdentifier("moreSettings.testingOptions")
            } header: {
                Group {
                    SettingsHeader("Debugging")
                }
                .settingsHeader()
            } footer: {
                Group {
                    Text("The debug bundle holds logs and settings for Poki’s maintainers. It leaves out keys, passwords, chats, memory and screen text.")
                }
                .settingsFooter()
            }
        }
        .navigationTitle(AppLocalization.text("Advanced"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: Appearance

/// The app's light or dark look, or the iPhone's own (`PokiApp` applies it to every window).
enum Appearance: String, CaseIterable, Identifiable {
    case automatic = "", light, dark
    static let key = "appearance"

    var id: String { rawValue }
    var title: LocalizedStringResource {
        switch self {
        case .automatic: "Automatic"
        case .light: "Light"
        case .dark: "Dark"
        }
    }
    var style: UIUserInterfaceStyle {
        switch self {
        case .automatic: .unspecified
        case .light: .light
        case .dark: .dark
        }
    }

    @MainActor
    func select(reduceMotion: Bool, updatePreference: () -> Void) {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows)
            .filter { $0.isKeyWindow && !$0.isHidden }
        let transitions = reduceMotion ? [] : windows.compactMap { AppearanceFade(window: $0) }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction, updatePreference)
        UIView.performWithoutAnimation {
            for window in windows {
                window.overrideUserInterfaceStyle = style
                window.layoutIfNeeded()
            }
        }
        transitions.forEach { $0.start() }
    }
}

@MainActor
private final class AppearanceFade: UIView {
    // Keep the outgoing frame opaque until SwiftUI has rendered the new list selection and UIKit
    // has presented the new traits. Layout alone does not commit a frame to the display.
    private var framesUntilReveal = 3

    init?(window: UIWindow) {
        guard let snapshot = window.snapshotView(afterScreenUpdates: false) else { return nil }
        super.init(frame: window.bounds)
        for case let previous as AppearanceFade in window.subviews { previous.removeFromSuperview() }
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        snapshot.frame = bounds
        snapshot.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(snapshot)
        window.addSubview(self)
    }

    required init?(coder: NSCoder) { nil }

    func start() {
        CADisplayLink(target: self, selector: #selector(reveal(_:))).add(to: .main, forMode: .common)
    }

    @objc private func reveal(_ link: CADisplayLink) {
        guard superview != nil else { link.invalidate(); return }
        framesUntilReveal -= 1
        guard framesUntilReveal == 0 else { return }
        link.invalidate()
        UIView.animate(withDuration: 0.24, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
            self.alpha = 0
        } completion: { _ in
            self.removeFromSuperview()
        }
    }
}

/// Settings › Appearance: Automatic, Light or Dark.
struct AppearanceView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(Appearance.key) private var choice = Appearance.automatic.rawValue

    var body: some View {
        List {
            Section {
                ForEach(Appearance.allCases) { option in
                    Button {
                        guard choice != option.rawValue else { return }
                        option.select(reduceMotion: reduceMotion) { choice = option.rawValue }
                    } label: {
                        HStack {
                            Text(verbatim: AppLocalization.text(option.title)).foregroundStyle(Color(.label))
                            Spacer()
                            // Keep the same view and layout when the selection moves. A list row
                            // can animate an inserted symbol independently of the window's fade.
                            Image(systemName: "checkmark")
                                .font(.allo(.body, .semibold))
                                .foregroundStyle(option.rawValue == choice ? Tint.blueText : Color.clear)
                                .transaction {
                                    $0.animation = nil
                                    $0.disablesAnimations = true
                                }
                                .accessibilityHidden(true)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(option.rawValue == choice ? .isSelected : [])
                    .accessibilityIdentifier("appearance.\(option == .automatic ? "automatic" : option.rawValue)")
                }
            } footer: {
                Group {
                    Text("Automatic follows the iPhone’s appearance setting.")
                }
                .settingsFooter()
            }
        }
        .navigationTitle(AppLocalization.text("Appearance"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Settings › Language: the effective iOS app language or one of Poki’s bundled translations.
private struct LanguageSettingsView: View {
    @Bindable private var localization = AppLocalization.shared

    static var selectionTitle: String { title(for: AppLocalization.shared.preference) }

    private static func title(for language: String) -> String {
        if language == AppLocalization.system { return AppLocalization.text("Follow System") }
        return Locale(identifier: language).localizedString(forIdentifier: language) ?? language
    }

    var body: some View {
        List {
            Section {
                ForEach([AppLocalization.system] + AppLocalization.languages, id: \.self) { language in
                    let selected = localization.preference == language
                    Button { localization.preference = language } label: {
                        HStack {
                            Text(verbatim: Self.title(for: language)).foregroundStyle(Color(.label))
                            Spacer()
                            if selected {
                                Image(systemName: "checkmark").font(.allo(.body, .semibold)).foregroundStyle(Tint.blueText)
                            }
                        }
                        .contentShape(.rect)
                    }
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("language.\(language)")
                }
            }
        }
        .navigationTitle(AppLocalization.text("Language"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Settings › About: the installed version and the single re-entry point to What's New.
struct AboutSettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var showsWhatsNew = false
    @ScaledMetric(relativeTo: .body) private var iconSize = SettingsRowMetrics.iconSize
    @ScaledMetric(relativeTo: .body) private var iconSpacing = SettingsRowMetrics.iconSpacing

    private var compact: Bool { sizeClass != .regular }
    private var matchingRelease: WhatsNewRelease? {
        WhatsNewCatalog.release(for: model.signer.installedVersion)
    }

    var body: some View {
        List {
            Section {
                HStack(spacing: min(18, iconSpacing)) {
                    Group {
                        if let image = PokiMood.cutout(.ready, small: true) {
                            Image(uiImage: image).resizable().interpolation(.high).scaledToFit().scaleEffect(1.08)
                        }
                    }
                    .frame(
                        width: min(SettingsRowMetrics.maximumIconSize, iconSize),
                        height: min(SettingsRowMetrics.maximumIconSize, iconSize)
                    )
                    .background(Tint.portrait, in: .circle)
                    .clipShape(.circle)
                    .padding(.vertical, SettingsRowMetrics.iconLineInset)
                    .accessibilityHidden(true)

                    Text("Current Version")
                        .font(.allo(.body))
                        .foregroundStyle(Color(.label))
                    Spacer(minLength: 8)
                    Text(verbatim: model.signer.installedVersion)
                        .font(.allo(.subheadline))
                        .monospacedDigit()
                        .foregroundStyle(Color(.secondaryLabel))
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("about.currentVersion")

                if matchingRelease != nil {
                    Button { showsWhatsNew = true } label: {
                        HStack(spacing: 8) {
                            SettingsRow(title: "What’s New", symbol: "sparkles")
                            Image(systemName: "chevron.right")
                                .font(.allo(.footnote, .semibold))
                                .foregroundStyle(Color(.tertiaryLabel))
                                .accessibilityHidden(true)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("about.whatsNew")
                }
            } footer: {
                if matchingRelease != nil {
                    Text("Review what’s new in this version anytime.")
                        .settingsFooter()
                }
            }
        }
        .navigationTitle(AppLocalization.text("About"))
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(isPresented: Binding(get: { showsWhatsNew && compact && matchingRelease != nil }, set: { showsWhatsNew = $0 })) {
            if let release = matchingRelease {
                WhatsNewView(release: release) { showsWhatsNew = false }
            }
        }
        .sheet(isPresented: Binding(get: { showsWhatsNew && !compact && matchingRelease != nil }, set: { showsWhatsNew = $0 })) {
            if let release = matchingRelease {
                WhatsNewView(release: release) { showsWhatsNew = false }
                    .presentationSizing(.page)
                    .presentationDragIndicator(.visible)
            }
        }
    }
}

/// Approvals (ESP-469 board "03 审批"): what always needs you, how Poki asks before a sensitive step, and
/// how much your chat model may approve by itself. The way of asking is chosen here and on Poki's card (the
/// same setting); the chat's Approvals are off line links here to turn them back on. The sensitivity's
/// four levels are the stops of a slider, least asking on the left.
struct SecurityApprovalSections: View {
    @Environment(AppModel.self) private var model
    /// The way of asking says itself in one line; Learn More opens the whole of it.
    @State private var more = false

    var body: some View {
        @Bindable var model = model
        Group {
            Section {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: "lock.fill").foregroundStyle(Tint.amberInk).accessibilityHidden(true)
                    Text(ApprovalCopy.alwaysConfirm)
                        .font(.allo(.subheadline, .medium)).foregroundStyle(Tint.amberInk)
                }
                .padding(.vertical, 4)
                .listRowBackground(Tint.amberSoft)
            }

            Section {
                Picker("Approval Method", selection: $model.approvalMode) {
                    ForEach(ApprovalClassifier.Mode.allCases) { Text($0.title).tag($0) }
                }
                .accessibilityIdentifier("approvals.mode.picker")
            } footer: {
                Group {
                    VStack(alignment: .leading, spacing: 6) {
                        switch model.approvalMode {
                        case .reply: Text("Poki asks in the chat and proceeds after you reply.")
                        case .confirm: Text("Tap Allow or Don’t Allow in the Live Activity, a notification, or Poki.")
                        case .off: Text("Optional steps run automatically without asking.")
                        }
                        if more {
                            // Only what the line above and the banner do not already say.
                            if model.approvalMode == .reply {
                                Text("Away from Poki you can answer from the notification. Outside agents have no chat, so their steps ask with Allow and Don’t Allow.")
                            }
                            Text(ApprovalCopy.sensitiveSteps)
                        } else {
                            Button("Learn More") { withAnimation(.snappy) { more = true } }
                                .font(.allo(.footnote, .semibold))
                                .foregroundStyle(Tint.blueText)
                                .buttonStyle(.borderless)
                                .padding(.top, 2)
                                .accessibilityIdentifier("approvals.learnMore")
                        }
                    }
                }
                .settingsFooter()
            }
            .accessibilityIdentifier("approvals.mode")

            if model.approvalMode != .off {
                Section {
                    SensitivitySlider(level: $model.classifierLevel)
                } header: {
                    Group {
                        Text("Sensitivity").textCase(nil)
                    }
                    .settingsHeader()
                } footer: {
                    Group {
                        switch model.classifierLevel {
                        case .permissive: Text("Your chat model approves a step in Poki’s own chat unless it clearly has nothing to do with what you asked, or you said no.")
                        case .balanced: Text("Your chat model approves a step in Poki’s own chat when it directly serves what you asked for. You are asked about the rest.")
                        case .strict: Text("Your chat model approves a step in Poki’s own chat only when you asked for that exact action. You are asked about the rest.")
                        case .everything: Text("Nothing is approved automatically. Each request needs your answer.")
                        }
                    }
                    .settingsFooter()
                }
            }
        }
    }
}

/// Settings › Approvals: what Poki and agents may do without asking.
struct ApprovalsSettingsView: View {
    var body: some View {
        List {
            SecurityApprovalSections()
        }
        .navigationTitle(AppLocalization.text("Approvals"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Settings › Automatic Unlock: opt-in passcode storage for tasks the owner starts in Poki.
struct AutoUnlockSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var showsAutoUnlockPasscode = false

    var body: some View {
        List {
            AutoUnlockSection(setting: model.autoUnlock, canEnable: model.supportsAutoUnlock,
                              showsPasscode: $showsAutoUnlockPasscode)
        }
        .navigationTitle(AppLocalization.text("Automatic Unlock"))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showsAutoUnlockPasscode) {
            AutoUnlockPasscodeForm(setting: model.autoUnlock)
        }
    }
}

/// The sensitivity as a slider with one stop per level, least asking on the left (the owner's ask, Nov 20
/// 2026, in place of four segments). Each level's name sits under its stop, and tapping a name moves there.
struct SensitivitySlider: View {
    @Binding var level: ApprovalClassifier.Level

    private var levels: [ApprovalClassifier.Level] { ApprovalClassifier.Level.allCases }

    var body: some View {
        let stop = Binding<Double>(
            get: { Double(levels.firstIndex(of: level) ?? 1) },
            set: { level = levels[min(levels.count - 1, max(0, Int($0.rounded())))] })
        VStack(spacing: 6) {
            Slider(value: stop, in: 0...Double(levels.count - 1), step: 1) {
                Text("Sensitivity")
            }
            .sensoryFeedback(.selection, trigger: level)
            .accessibilityValue(Text(level.title))
            .accessibilityIdentifier("approvals.sensitivity")

            // The names under the stops: the first and last flush with the track's ends, the middle
            // ones centred on their stop.
            GeometryReader { geo in
                let inset: CGFloat = 14
                let track = max(0, geo.size.width - inset * 2)
                let last = levels.count - 1
                ZStack(alignment: .leading) {
                    ForEach(Array(levels.enumerated()), id: \.element) { index, each in
                        let x = inset + track * CGFloat(index) / CGFloat(max(1, last))
                        Button {
                            withAnimation(.snappy) { level = each }
                        } label: {
                            Text(each.title)
                                .font(each == level ? Font.footnote.weight(.semibold) : Font.footnote)
                                .foregroundStyle(each == level ? Color.primary : Color.secondary)
                                .lineLimit(1)
                                .fixedSize()
                        }
                        .buttonStyle(.borderless)
                        .alignmentGuide(.leading) { d -> CGFloat in
                            if index == 0 { return 0 }
                            if index == last { return d.width - geo.size.width }
                            return d[HorizontalAlignment.center] - x
                        }
                        .accessibilityHidden(true)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .leading)
            }
            .frame(height: 20)
        }
        .padding(.vertical, 6)
    }
}

/// Agents: the MCP relay outside agents come through (its switch and address), then the agents that control
/// this iPhone through Poki (list, add, revoke, each one's QR code and address).
struct AgentsAndRelayView: View {
    @Environment(AppModel.self) private var model
    @Binding var path: NavigationPath

    private var relayLine: String { Health.relaySummary(model) }

    var body: some View {
        @Bindable var model = model
        List {
            // Computers with Poki MCP (issue #609) first, each allowed or turned off on its own (the
            // owner, Nov 21 2026: computer access lives in External Connections).
            ComputersSection()

            Section {
                Toggle(isOn: Binding(get: { model.relayEnabled && model.relayAddress != nil }, set: { model.setRelayEnabled($0) })) {
                    SettingsLabel {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("MCP Relay")
                            Text(relayLine)
                                .font(.allo(.footnote, .regular)).foregroundStyle(Color(.secondaryLabel))
                        }
                    } icon: {
                        Image(systemName: "antenna.radiowaves.left.and.right")
                    }
                }
                .disabled(model.relayAddress == nil || !model.sessionOn)

                NavigationLink(value: SettingsRoute.relay) {
                    LabeledContent {
                        Text(model.relayAddress.map { $0.origin.host() ?? $0.origin.absoluteString } ?? AppLocalization.text(LocalizedStringResource("Not Set")))
                            .foregroundStyle(model.relayAddress == nil ? Color.orange : Color.secondary)
                    } label: {
                        SettingsLabel("Address", systemImage: "network")
                    }
                }
            // No "MCP Relay" header: the switch under it already says it (the owner, Nov 20 2026).
            } footer: {
                Group {
                    Text("The relay forwards agents’ requests to this iPhone while Poki is open or in the background. It stores nothing.")
                }
                .settingsFooter()
            }

            Section {
                ForEach(model.identity.secrets) { secret in
                    let last = SessionStore.shared.sessions(for: secret, among: model.identity.secrets).first
                    NavigationLink(value: SettingsRoute.connector(secret)) {
                        LabeledContent {
                            Text(last.map { ChatTime.row($0.updated) } ?? AppLocalization.text(LocalizedStringResource("Not Used Yet")))
                        } label: {
                            // An agent's own badge is its picture; only the generic symbol takes the round ground.
                            if let client = secret.agent ?? last?.client {
                                HStack(spacing: 12) {
                                    AgentBadge(name: client, size: 30)
                                    Text(verbatim: secret.name)
                                }
                            } else {
                                SettingsLabel { Text(verbatim: secret.name) } icon: { Image(systemName: "point.3.connected.trianglepath.dotted") }
                            }
                        }
                    }
                    .swipeActions { Button("Revoke", role: .destructive) { model.revoke(secret) } }
                    // 752's Agents and Relay had it too: a long press revokes.
                    .contextMenu { Button("Revoke Access", systemImage: "xmark.circle", role: .destructive) { model.revoke(secret) } }
                }
                Button(action: add) {
                    SettingsLabel { Text("Add Agent") } icon: { Image(systemName: "plus") }
                }
                .disabled(model.relayAddress == nil)
            } header: {
                Group {
                    SettingsHeader("Agents")
                }
                .settingsHeader()
            } footer: {
                Group {
                    Text(model.relayAddress == nil
                         ? "Set your relay first. Each agent gets its own MCP address on it."
                         : "Add each agent as a remote MCP server in Claude, Codex or any MCP client.")
                }
                .settingsFooter()
            }
        }
        .navigationTitle(AppLocalization.text("External Connections"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func add() {
        guard model.relayAddress != nil else { return }
        let secret = model.addConnector(name: "")
        path.append(SettingsRoute.connector(secret))
    }
}

extension SetupStep {
    /// Short row title on the Setup page's list of what this iPhone needs.
    var rowTitle: LocalizedStringKey {
        switch self {
        case .developerMode: "Developer Mode"
        case .loopback: "Local Connection"
        case .pairing: "Pair This iPhone"
        case .automation: "UI Automation"
        case .background: "Stay On in Background"
        case .runner: "Poki Runner"
        }
    }
}

// MARK: Rows

/// A white group with 12 pt corners on the grouped grey (the boards' rows).
struct GroupCard: ViewModifier {
    func body(content: Content) -> some View {
        content.frame(maxWidth: .infinity).background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 12, style: .continuous))
    }
}

extension View {
    func groupCard() -> some View { modifier(GroupCard()) }
    /// The 0.5 pt separator under a row, from the leading edge of the text.
    func rowDivider(_ show: Bool = true, leading: CGFloat = 16) -> some View {
        overlay(alignment: .bottom) {
            if show { ChatColor.separator.frame(height: 0.5).padding(.leading, leading) }
        }
    }
}

struct GroupedSection<Content: View>: View {
    var title: LocalizedStringKey
    var footer: LocalizedStringKey?
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.allo(.footnote)).foregroundStyle(Color(.secondaryLabel)).padding(.horizontal, 16)
            VStack(spacing: 0) { content }.groupCard()
            if let footer {
                Text(footer).font(.allo(.footnote)).foregroundStyle(Color(.secondaryLabel)).padding(.horizontal, 16)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct Chevron: View {
    var body: some View { Text(verbatim: "›").font(.allo(.body, .semibold)).foregroundStyle(Color(.tertiaryLabel)) }
}

private struct DetailsIssueRow: View {
    @Environment(AppModel.self) private var model
    var issue: Issue
    var openSetup: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(issue.title, systemImage: "exclamationmark.triangle.fill")
                .font(.allo(.subheadline, .semibold))
                .symbolRenderingMode(.multicolor)
            Text(issue.text)
                .font(.allo(.subheadline))
                .foregroundStyle(Color(.secondaryLabel))
            if let button = issue.button {
                Button(button) { issue.act(model, openSetup: openSetup) }
                    .font(.allo(.subheadline, .semibold))
                    .foregroundStyle(Site.blue)
                    .buttonStyle(.borderless)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The first tile on Poki's details: main's Pause and Resume pair, and Turn On while Poki is off.
/// Standing by (right after Turn On, or after the idle minute) is Resume, as on main.
enum PowerTile: Equatable {
    case pause, resume, turnOn

    @MainActor init(model: AppModel, running: Bool) {
        if model.sessionOn && !model.runnerPaused || running { self = .pause }
        else if model.sessionOn { self = .resume }
        else { self = .turnOn }
    }
}

/// The provider's letter on its coloured tile.
struct ProviderTile: View {
    var provider: ModelProvider
    @ScaledMetric(relativeTo: .body) private var scaledSize: CGFloat = 29
    private let baseSize: CGFloat

    init(provider: ModelProvider, size: CGFloat = 29) {
        self.provider = provider
        baseSize = size
        _scaledSize = ScaledMetric(wrappedValue: size, relativeTo: .body)
    }

    private var size: CGFloat { min(baseSize * 1.5, max(baseSize * 0.9, scaledSize)) }

    var body: some View {
        Group {
            if let logo = provider.logo {
                Image(logo).renderingMode(.template).resizable().scaledToFit().padding(size * 0.2)
            } else {
                Image(systemName: "server.rack").font(.system(size: size * 0.45, weight: .semibold))
            }
        }
        .foregroundStyle(.white)
        .frame(width: size, height: size)
        .background(Color(hex: provider.tile), in: .circle)
        .accessibilityHidden(true)
    }
}

extension ModelProvider {
    /// The provider's own logo in the asset catalog (Poki/ProviderIcons).
    var logo: String? {
        switch self {
        case .anthropic: "Provider-anthropic"
        case .openai, .chatgpt: "Provider-openai"
        case .gemini: "Provider-googlegemini"
        case .deepseek: "Provider-deepseek"
        case .openrouter: "Provider-openrouter"
        case .custom: nil
        }
    }
}

struct ComposerSettingsView: View {
    static let modelKey = "composer.showModelShortcut"

    @AppStorage(Self.modelKey) private var showsModel = true

    var body: some View {
        List {
            Section("Quick Access") {
                Toggle("Model", isOn: $showsModel)
                    .accessibilityIdentifier("composer.preference.model")
            }

            Section("Preview") {
                ComposerInputView(input: .constant(""), focused: .constant(false), adding: .constant(false),
                                  settingsPresented: .constant(false), running: false, isSettingsPreview: true,
                                  send: { _, _ in }, stop: {}, openVoice: {})
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
            }
        }
        .navigationTitle(AppLocalization.text("Input Field"))
        .navigationBarTitleDisplayMode(.inline)
    }
}
