import Foundation

public struct CoreConfig: Sendable {
    /// Host application version advertised in the relay hello. Hosts supply their installed build.
    public var relayAppVersion = "1.0"

    public var runnerURL: URL
    public var sensitive: SensitivityRules
    /// The owner's way of asking (the app's Approvals page), which `sensitive` is narrowed by
    /// (`SensitivityRules.asked`). Read at each step, so a change counts from the next one.
    public var approvalMode: @Sendable () -> ApprovalMode = { .confirm }
    /// The owner's word on a computer running Poki MCP (Agents › Computers), read at each call: true
    /// allowed, false turned off, nil not seen before (refused until allowed). Nil here lets every
    /// computer in, as before there was a list.
    public var computerAccess: (@Sendable (ClientComputer) -> Bool?)? = nil
    /// The rules a step is judged by now: `sensitive` as the way of asking narrows it.
    var rules: SensitivityRules { sensitive.asked(approvalMode()) }
    /// How long `do` holds for an approval before answering approval_required. Owners took 42 to 47 s
    /// to approve on the phone, so this is as long as a request lives (`Approvals.lifetime`, 120 s)
    /// less a margin; a relay that gives up sooner shortens it for the call (`RelayRequest.answerBy`).
    public var approvalWait: Double
    /// The hard cap for one tool call, everything included.
    public var toolDeadline: Double
    /// The device time one `do` may spend on its actions.
    public var actionCap: Double
    /// The cap for one screen read (tree and screenshot together).
    public var readTimeout: Double
    /// How long a second tool call waits for the first before answering busy.
    public var busyWait: Double
    /// How long a call waits for a runner that is starting (the app wakes it when a call comes in).
    public var runnerWait: Double
    /// The form the element tree is asked for: "xml" (the default) or "json". WDA's JSON tree fetches
    /// each element's custom actions from the accessibility server, one round trip per element,
    /// whatever is excluded; its XML tree leaves them out unless asked. On the CI simulator the XML
    /// read of Settings took 0.2 to 0.4 s against 0.6 to 0.7 s, and 0.3 s against 2.0 s with the
    /// keyboard up.
    public var treeFormat: String
    /// WDA's `accessibilityDeadline`: how long the app's main loop may take to answer before a tree
    /// read is refused (0 turns the check off). 2 s on the phone; the gym compares both.
    public var accessibilityDeadline: Double
    /// Poki's own bundle ids (and the ids under them, like a development build's). The approval card is
    /// in Poki, so `do` and a voice tap refuse to tap there when they can tell Poki is in front. A tap
    /// that lands on its Live Activity (the Dynamic Island) brings Poki to the front; `do` brings the app
    /// it was working in back and says so, rather than act inside Poki.
    public var ownApps: [String]
    /// How long without a look or do ends a task that was never finished, so the next call starts
    /// a new one. Well beyond an agent's thinking; the app's idle stop usually ends the task first.
    public var taskGap: Double
    /// Whether touches and typing are shaped after a person's (`Humanize`): varied press times, a
    /// point or two of scatter inside the element, minimum-jerk drags, typing in bursts. nil reads
    /// `POKI_HUMANIZE` (on unless off); false sends the exact legacy schedules.
    public var humanize: Bool?
    /// The agent's memory library (skills and notes); nil uses `SkillStore.shared`, the app's file.
    public var memory: SkillStore?
    /// The owner's decision model, when they turned one on (see Decider.swift): a skill or a path
    /// asks it how to go on where it would otherwise stop. Read at each run, so a change in the app's
    /// settings counts from the next one. nil (the default): runs stop as they always did.
    public var decider: @Sendable () -> Decider? = { nil }
    /// How far the decider is trusted.
    public var deciderPolicy = DeciderPolicy()
    /// An app's bundle id from its name as people write it ("Clock", "时钟"); nil when the host does not
    /// know it. A bundle id given to it answers itself when the host knows that app.
    public var resolveApp: @Sendable (String) -> String? = { _ in nil }
    /// Resolves a shorthand launch or session app against the host's installed apps. An exact bundle
    /// ID takes precedence over a name. Returns nil when neither matches an installed app.
    public var resolveInstalledApp: @Sendable (String) -> String? = { _ in nil }
    /// Apps by name: `launch` takes a name, and `do` takes `app`, kept as the session's app until it
    /// is let go. Read at each call. On unless the host turns it off (the app's Testing Options).
    public var appNames: @Sendable () -> Bool = { true }
    /// After a launch, a swipe, a pinch or a hardware button, the screen is read as soon as it has
    /// changed and holds still, in place of the whole fixed pause. Read at each call. On unless the
    /// host turns it off (the app's Testing Options).
    public var quickRead: @Sendable () -> Bool = { true }
    /// Device's real top safe-area geometry for Dynamic Island cutout avoidance on portrait phones.
    /// `nil` on headless hosts falls back to conservative listing geometry without blocking taps.
    public var topSafeArea: @Sendable () -> TopSafeAreaGeometry? = { nil }
    public var screenHistory: ScreenHistorySource?

    public init(runnerURL: URL = URL(string: "http://127.0.0.1:8100")!, sensitive: SensitivityRules = SensitivityRules(), approvalWait: Double = 115, toolDeadline: Double = 25, actionCap: Double = 6, readTimeout: Double = 4, busyWait: Double = 2, runnerWait: Double = 15, treeFormat: String = "xml", ownApps: [String] = ["nz.zheha.poki"], accessibilityDeadline: Double = 2, taskGap: Double = 300, humanize: Bool? = nil, screenHistory: ScreenHistorySource? = nil) {
        self.accessibilityDeadline = accessibilityDeadline
        self.humanize = humanize
        self.runnerURL = runnerURL
        self.sensitive = sensitive
        self.approvalWait = approvalWait
        self.toolDeadline = toolDeadline
        self.actionCap = actionCap
        self.readTimeout = readTimeout
        self.busyWait = busyWait
        self.runnerWait = runnerWait
        self.treeFormat = treeFormat
        self.ownApps = ownApps
        self.taskGap = taskGap
        self.screenHistory = screenHistory
    }

    /// Whether `app` is Poki itself: one of `ownApps`, or its Live Activity widget or tunnel
    /// extension. Not every app under Poki's id prefix: the gym (nz.zheha.poki.gym) is an app
    /// under test, and a prefix rule refused every tap in it. An app known only by name counts
    /// when it is named Poki.
    func isPoki(_ app: Foreground?) -> Bool {
        guard let app else { return false }
        guard let bundle = app.bundleID, !bundle.isEmpty else { return app.name?.caseInsensitiveCompare("Poki") == .orderedSame }
        return ownApps.contains { bundle == $0 || bundle == $0 + ".widgets" || bundle == $0 + ".tunnel" }
    }

    /// What `do` and a voice tap answer when the tap would land in Poki.
    static let ownAppRefusal = "only the phone's owner can approve, by tapping it on the phone themselves; Poki takes no taps or typing inside the Poki app"
}

/// The launcher's view of the runner, as the app shell reports it (from PokiLauncher's events).
public enum RunnerState: Sendable, Equatable {
    case running
    case automationReady(revision: UInt64)
    case starting(String)
    case openingAutomationSession(String)
    case awaitingAutomationAuthorization(String)
    case automationAuthorizationDeclined(String, fix: String?)
    case failed(String, fix: String?)

    public var isRunning: Bool {
        switch self {
        case .running, .automationReady: true
        default: false
        }
    }

    var isStarting: Bool {
        switch self {
        case .starting, .openingAutomationSession, .awaitingAutomationAuthorization: true
        case .running, .automationReady, .automationAuthorizationDeclined, .failed: false
        }
    }

    var automationRevision: UInt64? {
        if case .automationReady(let revision) = self { return revision }
        return nil
    }

    var isWaitingForAutomation: Bool {
        switch self {
        case .openingAutomationSession, .awaitingAutomationAuthorization: true
        default: false
        }
    }

    public var describe: String {
        switch self {
        case .running, .automationReady: return "running"
        case .starting(let detail), .openingAutomationSession(let detail), .awaitingAutomationAuthorization(let detail): return "starting (\(detail))"
        case .failed(let detail, let fix), .automationAuthorizationDeclined(let detail, let fix): return "failed: \(detail)" + (fix.map { ". Fix on the phone: \($0)" } ?? "")
        }
    }
}

/// How the phone reaches its own developer services at 10.7.0.1.
public enum LocalConnection: Sendable, Equatable {
    /// Poki's own packet tunnel, in the local-VPN build. It does not reconnect by itself.
    case builtIn
    /// The owner's proxy app (or a loopback app) reflects 10.7.0.1.
    case external
}

extension RunnerState {
    /// The runner is waiting for the loopback: what the agent reads, with when it stopped answering
    /// (`since`, a clock time) and how the owner brings it back on this connection. `tunnelWithoutAnswer`:
    /// a 10.7.0.x interface is up, but nothing answers through it.
    public static func waitingForLoopback(since: String?, tunnelWithoutAnswer: Bool, connection: LocalConnection) -> RunnerState {
        let since = since.map { " since \($0)" } ?? ""
        let why: String, fix: String
        switch connection {
        case .builtIn:
            why = tunnelWithoutAnswer ? "Poki's local connection is on, but this iPhone's developer services do not answer at 10.7.0.1" : "Poki's local connection is off, or another VPN app replaced it"
            fix = "The owner opens Poki and taps Enable local connection in Setup, or turns Poki's VPN back on in iOS Settings > VPN"
        case .external:
            why = tunnelWithoutAnswer ? "the proxy app's tunnel is on but does not reflect 10.7.0.1" : "the loopback at 10.7.0.1 is not answering"
            fix = "The owner turns the proxy app's tunnel (Surge, Loon, Shadowrocket or sing-box) back on"
        }
        return .starting("waiting for the loopback\(since): \(why). \(fix); the runner starts again by itself within seconds of that. Nothing on the phone changes meanwhile")
    }
}

/// The relay's signing key: Ed25519, kept in the keychain on the phone.
public protocol RelayKey: Sendable {
    /// The raw 32-byte public key.
    var publicKey: Data { get }
    func sign(_ message: Data) throws -> Data
}

/// Main screen JPEG paired with its small Live Activity thumbnail, encoded in one pass.
public struct EncodedPicturePair: Sendable {
    public var jpeg: Data
    public var thumbnail: Data?
    public init(jpeg: Data, thumbnail: Data? = nil) {
        self.jpeg = jpeg
        self.thumbnail = thumbnail
    }
}

/// Result of asking the host to unlock the iPhone for an owner-started task.
public enum AutoUnlockOutcome: Sendable, Equatable {
    /// Automatic Unlock is off or does not apply to this call; keep standard locked-screen behavior.
    case skipped
    /// iOS confirmed the iPhone is unlocked.
    case unlocked
    /// Automatic Unlock was enabled for this task, but unlock could not be confirmed; ask the owner to unlock manually.
    case failed
}

public protocol CoreHost: AnyObject, Sendable {
    func signingKey() throws -> RelayKey
    /// sha256 (hex) of each connector secret.
    func accessHashes() -> [String]
    /// A JPEG of the PNG screenshot, `width` pixels wide.
    func jpeg(fromPNG png: Data, width: Int, quality: Double) throws -> Data
    /// Encodes the screen JPEG and optional activity thumbnail in one image decode when supported.
    func jpegPair(fromPNG png: Data, width: Int, quality: Double, thumbnailWidth: Int, thumbnailQuality: Double) throws -> EncodedPicturePair
    /// The last known state, without waking or retrying phone automation.
    var currentRunner: RunnerState { get }
    /// A new value after Stop. In-flight work retains the stopped value.
    var automationCancellation: PhoneOperationCancellation? { get }
    func runnerState() -> RunnerState
    func restartRunner()
    /// An agent connected (MCP initialize): get ready for its first look now, not during it.
    func warmUp()
    /// An outside agent completed its phone task. Called before another phone step can start.
    func externalTaskReturning(session: String) async
    func externalTaskFinished(session: String) async
    /// The app may unlock for an owner-started task. No passcode crosses into the core.
    func unlockForLocalTask(timeout: Double) async -> AutoUnlockOutcome
    /// Unlocks for an isolated Fast Voice session without consulting normal-task approval state.
    func unlockForFastVoice(timeout: Double) async -> AutoUnlockOutcome
    /// Text read from a PNG screenshot, used for elements an app collapsed. PokiCore answers it with
    /// Vision by default, so a host need not implement it.
    func recognizeText(inPNG png: Data) async -> [RecognizedText]?
    /// A screenshot (PNG, one pixel per screen point is not required) that does not go through the
    /// runner: the launcher's own path to the device (the DVT screenshot service over its tunnel, or
    /// simctl on the simulator). Asked for only when the runner gives none (wedged, or restarting),
    /// so a hung app never blinds the model. Nil (the default) means there is no such path.
    func screenshotWithoutRunner() async -> Data?
    /// The relay asks whether a client outside its known list may sign in through a connector: its
    /// registered name, the host its sign-in returns to, and the connector's secret hash. Only the
    /// owner answers (on the phone). The default says no.
    func approveConnection(client: String, callback: String, connector: String) async -> Bool
}

extension CoreHost {
    public func jpegPair(fromPNG png: Data, width: Int, quality: Double, thumbnailWidth: Int, thumbnailQuality: Double) throws -> EncodedPicturePair {
        let main = try jpeg(fromPNG: png, width: width, quality: quality)
        let thumb = try? jpeg(fromPNG: png, width: thumbnailWidth, quality: thumbnailQuality)
        return EncodedPicturePair(jpeg: main, thumbnail: thumb)
    }
    public var currentRunner: RunnerState { runnerState() }
    public var automationCancellation: PhoneOperationCancellation? { nil }
    public func externalTaskReturning(session: String) async {}
    public func externalTaskFinished(session: String) async {}
    public func unlockForLocalTask(timeout: Double) async -> AutoUnlockOutcome { .skipped }
    public func unlockForFastVoice(timeout: Double) async -> AutoUnlockOutcome { await unlockForLocalTask(timeout: timeout) }
    public func screenshotWithoutRunner() async -> Data? { nil }
    public func approveConnection(client: String, callback: String, connector: String) async -> Bool { false }
}

public enum RelayState: Sendable, Equatable {
    case connecting
    case ready(url: String)
    case offline(String)
}

public struct ToolActivity: Sendable, Equatable {
    public var id: String
    public var name: String
    public var summary: String
    public var started: Date
    /// The MCP session that made the call (its `mcp-session-id`), nil for a caller inside the app.
    public var session: String? = nil
    /// The agent's own words on what this call is for (`do`'s `intent`), shown to the owner beside the
    /// step in the session and the Activity Log. Never used to decide a rule: only the classifier reads it.
    public var intent: String? = nil
}

/// A computer running Poki MCP (bundled in Poki Setup) that a session comes from, as its hello says
/// (issue #609): `params._meta["poki/client"]` on initialize, `kind: "computer"`. A session without it
/// is an agent through the relay. Until the signed hello lands the `id` is as the computer states it;
/// the connector secret stays what lets anyone in.
public struct ClientComputer: Sendable, Equatable, Codable {
    /// The computer's key fingerprint (base32), the same across its sessions.
    public var id: String
    public var name: String
    /// "usb", "wifi" or "relay".
    public var transport: String?
    /// The MCP client on the computer (Claude Code, Codex), its `clientInfo.name`.
    public var agent: String?
    public var version: String?

    public init(id: String, name: String, transport: String? = nil, agent: String? = nil, version: String? = nil) {
        self.id = id; self.name = name; self.transport = transport; self.agent = agent; self.version = version
    }

    init?(_ json: JSON?) {
        guard let json, json["kind"]?.string == "computer", let id = json["id"]?.string, !id.isEmpty, id.count <= 128 else { return nil }
        self.id = id
        name = String((json["name"]?.string ?? "Computer").prefix(60))
        transport = json["transport"]?.string.map { String($0.prefix(12)) }
        agent = json["agent"]?.string.map { String($0.prefix(40)) }
        version = json["version"]?.string.map { String($0.prefix(20)) }
    }
}

/// An MCP client's session: begun by `initialize`, ended by its DELETE (or never, when the client just
/// goes away). The app lists them next to its own chats.
public enum SessionSignal: Sendable, Equatable {
    /// `client` and `version` are the client's own `clientInfo` from initialize.
    /// `connector` is the sha256 of the connector secret the session came through, when the relay says.
    case started(id: String, client: String, version: String?, connector: String? = nil, computer: ClientComputer? = nil)
    case ended(id: String)
}

/// A tool the app adds to the MCP catalog (`ask_poki`, the in-app agent). It is listed after the core's
/// own tools and runs in `call()` outside the one-call-at-a-time gate, since it makes its own look and do
/// calls. `schemaJSON` is the inputSchema as a JSON object. A name the core already uses (look, do,
/// routines, status) is not taken.
///
/// `timeLeft` is how many seconds the caller still waits for the answer (the relay's deadline less a
/// margin), nil when nobody said; a tool that may take longer answers before then and lets the caller
/// come back for the result. The catalog says `listChanged: false`: a client that read tools/list before
/// the app added its tools sees them only after it initializes again.
public struct HostTool: Sendable {
    public var name: String
    public var description: String
    public var schemaJSON: String
    /// A presentation tool for the current MCP task, serialized with look/do and owner decisions.
    let requiresCurrentTask: Bool
    public var run: @Sendable (_ arguments: String, _ session: String?, _ timeLeft: Double?) async -> PokiCore.ToolAnswer
    public init(name: String, description: String, schemaJSON: String, requiresCurrentTask: Bool = false, run: @escaping @Sendable (_ arguments: String, _ session: String?, _ timeLeft: Double?) async -> PokiCore.ToolAnswer) {
        self.name = name; self.description = description; self.schemaJSON = schemaJSON
        self.requiresCurrentTask = requiresCurrentTask
        self.run = run
    }
}

public enum ToolOutcome: Sendable, Equatable {
    case done(String)
    case failed(String)
}

/// What the Live Activity shows after a call: the app in front and a small JPEG of the screen
/// (about 96 pixels wide, a few kB; store it in the app group, since ActivityKit's state is 4 kB).
public struct ToolFacts: Sendable, Equatable {
    public var app: String?
    public var thumbnail: Data?
    /// The answer's `error:` line when the call failed, with the text it typed taken out. For the log.
    public var error: String? = nil
}

public enum CoreEvent: Sendable, Equatable {
    case relay(RelayState)
    case toolStarted(ToolActivity)
    case toolFinished(ToolActivity, ToolOutcome, ToolFacts)
    case approvalRequested(Approval)
    case approvalEnded(id: String, approved: Bool?)
    /// The model handed a step to the owner (`{handoff: {kind, text}}`: a passcode, a password, a
    /// verification, a payment it will not make). `kind` is one of passcode, password, verification,
    /// payment, other (the app adds runnerPasscode itself). The Live Activity shows it with a Done
    /// button; no input is sent until `handoffDone(id:)` (Done) or the model takes it back
    /// (`{handoff: false}`), while every look is served and the model keeps polling.
    case handoffRequested(id: String, kind: String, text: String?, app: String?)
    /// `how` is "done" (the owner tapped Done) or "takenBack" (the model sent `{handoff: false}`).
    case handoffEnded(id: String, how: String)
    /// A line an outside agent added to its session's record (`do {note}`), for the owner to read later.
    case sessionNote(session: String?, text: String)
}

/// A step handed to the owner by the model, shown in the Live Activity until the owner taps Done
/// or the model takes it back.
public struct Handoff: Sendable, Equatable {
    public var id: String
    public var kind: String
    public var text: String
    public var requested: Date
    public var done: Date?
    public init(id: String, kind: String, text: String, requested: Date, done: Date? = nil) {
        self.id = id
        self.kind = kind
        self.text = text
        self.requested = requested
        self.done = done
    }
}

public struct RelayRequest: Sendable {
    public var id: String
    public var method: String
    public var headers: [String: String]
    public var body: String
    /// When the relay stops waiting for this request and answers the caller itself (`now()`, monotonic
    /// seconds): its `req_timeout_ms` after the request arrived. nil for a call that does not come
    /// through a relay, or from a relay that did not say.
    public var answerBy: Double?
    public init(id: String, method: String, headers: [String: String], body: String, answerBy: Double? = nil) {
        self.id = id
        self.method = method
        self.headers = headers
        self.body = body
        self.answerBy = answerBy
    }
}

public struct RelayResponse: Sendable, Equatable {
    public var id: String
    public var status: Int
    public var headers: [String: String]
    public var body: String
}

/// Poki on the phone: the MCP server behind the relay.
public final class PokiCore: @unchecked Sendable {
    /// The original do action, its replay step if any, and its saved skill, after a successful driver receipt.
    public typealias ActionSucceeded = @MainActor @Sendable (Int, Int?, String?) -> Void

    public let config: CoreConfig
    weak var host: CoreHost?
    let runner: Runner
    let computer: Computer
    let approvals: Approvals
    private let continuation: AsyncStream<CoreEvent>.Continuation
    public let events: AsyncStream<CoreEvent>
    private let gate = Gate()
    private var itemPictureSources = ItemPictureSources()
    private let taskScreenshots = TaskScreenshotStore()
    private let sessions = LockedBox<Set<String>>([])
    /// Each MCP session's client, by the name it gave at initialize (skills and notes say who saved them).
    let clientNames = LockedBox<[String: String]>([:])
    /// The computer each session came from (its hello), for the owner's list of computers.
    let sessionComputers = LockedBox<[String: ClientComputer]>([:])

    /// Why a computer may not work on the iPhone now, nil when it may.
    func computerRefusal(_ computer: ClientComputer?) -> String? {
        guard let computer, let access = config.computerAccess else { return nil }
        switch access(computer) {
        case true?: return nil
        case false?: return "This computer's access is turned off on the iPhone (Poki › Settings › External Connections › Computers). Ask the owner to turn it on."
        case nil: return "This computer is new to the iPhone. Ask the owner to allow \(computer.name) in Poki › Settings › External Connections › Computers, then try again."
        }
    }
    var relay: RelayClient?
    /// The app's tools, after look, do, skills and status in tools/list.
    private let hostTools = LockedBox<[HostTool]>([])
    private let sessionSignal = LockedBox<(@Sendable (SessionSignal) -> Void)?>(nil)

    /// Replaces the app's tools (none: only look, do, skills and status are listed).
    public func setHostTools(_ tools: [HostTool]) {
        let own: Set<String> = ["look", "do", "skills", "routines", "status", "screen_history"]
        hostTools.value = tools.filter { !own.contains($0.name) }
    }
    /// Told when an MCP client's session starts or ends.
    public func onSession(_ handler: @escaping @Sendable (SessionSignal) -> Void) { sessionSignal.value = handler }

    public init(config: CoreConfig, host: CoreHost, transport: HTTPTransport = URLSessionTransport()) {
        self.config = config
        self.host = host
        var c: AsyncStream<CoreEvent>.Continuation!
        events = AsyncStream(bufferingPolicy: .bufferingNewest(64)) { c = $0 }
        continuation = c
        runner = Runner(url: config.runnerURL, transport: transport)
        runner.accessibilityDeadline = config.accessibilityDeadline
        runner.screenshotFallback = { [weak host] in await host?.screenshotWithoutRunner() }
        let emit: @Sendable (CoreEvent) -> Void = { [c] event in c!.yield(event) }
        approvals = Approvals(emit: emit)
        computer = Computer(runner: runner, host: host, config: config, approvals: approvals, emit: emit)
        // Two silent runner requests in a row: the runner is gone or stuck, so the launcher starts it again.
        runner.onUnhealthy = { [weak host, weak runner] in
            runner?.forgetRunner()
            host?.restartRunner()
        }
    }

    func emit(_ event: CoreEvent) { continuation.yield(event) }

    /// Connects to the person's own relay and keeps it connected. There is no default relay: the app
    /// passes the address the person entered.
    public func start(relay address: RelayAddress, socketFactory: WebSocketFactory = URLSessionWebSocketFactory()) {
        guard relay == nil, let host else { return }
        let client = RelayClient(baseURL: address.phoneURL, host: host, factory: socketFactory, handler: { [weak self] request in
            await self?.handle(request) ?? RelayResponse(id: request.id, status: 503, headers: [:], body: "")
        }, emit: { [weak self] in self?.emit(.relay($0)) })
        client.appVersion = config.relayAppVersion
        client.undelivered = { [weak self] request, response in self?.keepLost(request, response) }
        relay = client
        client.start()
    }

    public func stop() {
        relay?.stop()
        relay = nil
    }

    /// Answers whose connection dropped before they could be sent; the next call carries them.
    let lost = LockedBox<[String]>([])
    func keepLost(_ request: RelayRequest, _ response: RelayResponse) {
        guard let body = try? JSON.parse(response.body), let text = body["result"]?["content"]?[0]?["text"]?.string else { return }
        let name = (try? JSON.parse(request.body))?["params"]?["name"]?.string ?? "call"
        let stamp = clock.string(from: Date())
        lost.update { $0 = Array(($0 + ["the \(name) call whose connection dropped (finished at \(stamp)): " + text]).suffix(3)) }
    }
    private let clock: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f }()

    /// The connector secrets changed: tell the relay the new list.
    public func accessChanged() { relay?.sendAccess() }

    public func resolveApproval(id: String, approved: Bool) { approvals.resolve(id: id, approved: approved) }

    /// The owner tapped Done on a step the model handed to them (the Live Activity).
    public func handoffDone(id: String) { computer.handoffDone(id: id) }
    /// The step the model handed to the owner that is still waiting, if any.
    public var handoff: Handoff? { computer.handoff.active }

    public var pendingApproval: Approval? { approvals.pending }
    /// True while a normal task has a pending approval, unexpired unused grant, or active/unread handoff.
    public var hasActiveDecision: Bool { approvals.hasActiveDecision || computer.handoff.hasActiveState }

    /// A tap another part of the app sends without `do` (the Voice tab taps through the Mac's Poki MCP),
    /// on the element that reads `text` in the app in front. It is checked with the rules `do` uses and,
    /// when they say so, waits for the owner's OK on the phone, with the same approval (card, Live
    /// Activity, notification). A request still open after `seconds` is withdrawn. A tap in Poki itself
    /// is refused.
    public func clearTap(on text: String, inApp bundleID: String?, named name: String?, waiting seconds: Double) async -> TapClearance {
        guard !computer.hasLocalWorkspace else { return .refused("Another task is using Split View.") }
        let app = Foreground(bundleID: bundleID, name: name)
        // The approval card is in Poki: a tap there is refused, and the request waiting stays for the owner.
        if config.isPoki(app) { return .refused(CoreConfig.ownAppRefusal) }
        // Like `do`: a tap withdraws the request still waiting, so two taps never wait side by side. A
        // granted approval the agent has not used yet stays for the agent's own `do`.
        approvals.withdrawPending()
        let element = Element(type: "Other", label: text, value: nil, identifier: nil, frame: Rect(x: 0, y: 0, width: 0, height: 0), depth: 0)
        // No readable text: the rules cannot tell what it does, so the owner is asked.
        // Bridged voice taps carry only a label with no accessibility tree, so pass `in: nil`.
        let unreadable = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard let reason = unreadable && config.sensitive.enabled ? "a tap on something with no readable text" : config.rules.reason(touching: element, typing: false, app: app, secureOnScreen: false, in: nil) else { return .clear }
        // Never Ask would not stop a tap the rules cannot read, nor one they hold back whatever the way of asking.
        let stopsWhenOff = !unreadable && config.sensitive.asked(.off).reason(touching: element, typing: false, app: app, secureOnScreen: false, in: nil) == nil
        let approval = approvals.request(app: app.describe, summary: unreadable ? "Tap something with no text" : "Tap “\(text)”", reason: reason, scope: ApprovalScope(actions: "tap:\(UUID().uuidString)"), stopsWhenOff: stopsWhenOff)
        switch await approvals.wait(id: approval.id, seconds: seconds) {
        case .approved?:
            _ = approvals.consumeGrant(scope: approval.scope)
            return .approved(reason)
        case .declined?:
            return .declined(reason)
        case .expired?:
            return .unanswered(reason)
        case nil:
            approvals.withdraw(id: approval.id)
            return .unanswered(reason)
        }
    }

    /// A step the chat's model takes through a connector (a remote MCP server) rather than on the phone:
    /// it asks the owner with the same approval (card, Live Activity, notification, and the chat's
    /// sensitivity check) as a sensitive `do`. Never Ask lets it through unless `always`, the
    /// connector's own Always Ask.
    public func clearConnectorStep(connector: String, summary: String, always: Bool, waiting seconds: Double) async -> TapClearance {
        let reason = "a change through the \(connector) connector"
        if !always, config.approvalMode() == .off { return .clear }
        let approval = approvals.request(app: connector, summary: summary, reason: reason,
                                         scope: ApprovalScope(actions: "connector:\(UUID().uuidString)"), stopsWhenOff: always)
        switch await approvals.wait(id: approval.id, seconds: seconds) {
        case .approved?:
            _ = approvals.consumeGrant(scope: approval.scope)
            return .approved(reason)
        case .declined?:
            return .declined(reason)
        case .expired?:
            return .unanswered(reason)
        case nil:
            approvals.withdraw(id: approval.id)
            return .unanswered(reason)
        }
    }

    private static let voiceTask = "owner-voice"

    /// An explicit stop leaves the current app in front. A tool already running may still be
    /// recording its origin, so discard it before the next tool or idle cleanup takes the gate.
    public func discardVoiceOrigin(startedAt: TimeInterval) {
        gate.afterCurrentCall { [computer] in
            guard computer.recordingTask == Self.voiceTask, !computer.hasLocalWorkspace,
                  let origin = computer.origin, origin.session == nil, origin.lastCall >= startedAt else { return }
            computer.origin = nil
        }
    }

    /// look, do or status for live voice on this phone, with the same queue and approval rules as chat.
    /// The local task identity also lets voice use the owner's automatic unlock setting.
    /// The Voice tab acts for the owner, so a step handed to the owner does not hold its input back.
    public func tool(_ name: String, arguments: String) async -> ToolResult {
        guard let args = try? JSON.parse(arguments.isEmpty ? "{}" : arguments) else {
            return ToolResult(text: "error: the arguments are not JSON; nothing was sent", jpeg: nil, isError: true)
        }
        return await call(name, args, local: true, byOwnersVoice: true, localTask: Self.voiceTask)
    }

    /// Trusted local-only entry point for user-initiated Fast Voice.
    /// Runs direct phone operations without reading, creating, consuming, clearing, or withdrawing
    /// Poki Approvals or normal-task handoffs, while preserving system automation authorization,
    /// lock checks, own-app refusal, cancellation, and action generations.
    /// Never reachable from MCP JSON or normal tool arguments.
    public func fastVoiceTool(_ name: String, arguments: String) async -> ToolResult {
        guard let args = try? JSON.parse(arguments.isEmpty ? "{}" : arguments) else {
            return ToolResult(text: "error: the arguments are not JSON; nothing was sent", jpeg: nil, isError: true)
        }
        var result = await call(name, args, local: true, byOwnersVoice: true, localTask: "owner-fast-voice", fastVoiceDirect: true)
        if result.runnerStarting { result.isError = true }
        return result
    }

    /// The task is over (the app stops an idle runner, or its chat's turn ended): the phone goes back
    /// to the app the task began in. Nothing happens while a tool call runs or when no task is open.
    /// `switching: false` only forgets the task, for a runner the owner stopped: nothing is sent to it.
    public func finishTask(switching: Bool = true, localSession: String? = nil, ifNoLocalWorkspace: Bool = false, localTask: String? = nil) async -> String? {
        await endTask(session: localSession, switching: switching, ifNoLocalWorkspace: ifNoLocalWorkspace, localTask: localTask)
    }

    public func bringBackTargetApp(why: String, shouldRun: (@Sendable () async -> Bool)? = nil) async -> String? {
        if let shouldRun {
            guard await gate.enter(while: { [computer] in
                guard !computer.handoffWaiting, computer.approvals.pending == nil else { return false }
                return await shouldRun()
            }) else { return nil }
        } else {
            guard await gate.enter(waiting: config.busyWait) else { return nil }
        }
        defer { gate.leave() }
        guard !computer.handoffWaiting, computer.approvals.pending == nil else { return nil }
        if let shouldRun, await !shouldRun() { return nil }
        return await computer.bringBackTargetApp(why: why, check: shouldRun == nil)
    }

    public func clearTaskScreenshots(localTask: String) {
        taskScreenshots.clear(task: localTask)
    }

    /// The task of one session is over (its client ended the session): nothing happens when another
    /// session began the task that is open.
    public func finishTask(session: String) async -> String? { await endTask(session: session) }

    /// Only the session that began the task ends it; nil ends any.
    func endTask(session: String?, switching: Bool = true, ifNoLocalWorkspace: Bool = false, localTask: String? = nil) async -> String? {
        if let localTask { taskScreenshots.clear(task: localTask) }
        if session == nil, localTask == "owner-fast-voice", !switching {
            return nil
        }
        guard await gate.enter(waiting: config.busyWait) else { return nil }
        defer { gate.leave() }
        if ifNoLocalWorkspace, computer.hasLocalWorkspace { return nil }
        if ifNoLocalWorkspace, session == nil, localTask == nil,
           approvals.hasActiveDecision || computer.handoff.hasActiveState {
            return nil
        }
        if let session, !computer.ownsTask(session: session) { return nil }
        let isVoiceSilentClear = session == nil && localTask == "owner-voice" && !switching
        if session == nil, let localTask, !switching {
            guard computer.ownsLocalTask(localTask) else { return nil }
            if isVoiceSilentClear, computer.approvals.pending != nil || computer.handoffWaiting {
                return nil
            }
        }
        if let activeTask = computer.recordingTask { taskScreenshots.clear(task: activeTask) }
        let externalSession = computer.origin?.session
        let line: String?
        if switching || (session != nil && computer.hasLocalWorkspace) {
            // Returning can activate Poki before the queued session-end event is consumed.
            if let externalSession { await host?.externalTaskReturning(session: externalSession) }
            line = await computer.returnToOrigin()
        } else {
            computer.forgetTask(preservingActiveDecisions: isVoiceSilentClear)
            line = nil
        }
        if let externalSession { await host?.externalTaskFinished(session: externalSession) }
        return line
    }

    // MARK: MCP over HTTP (Streamable HTTP, JSON answers only)

    static let protocolVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]

    /// The header Relay sets to the connector's secret hash, from the relay's own frame field.
    public static let connectorHeader = "x-poki-connector"

    public func handle(_ request: RelayRequest) async -> RelayResponse {
        func answer(_ status: Int, _ body: JSON?, session: String? = nil) -> RelayResponse {
            var headers = ["content-type": "application/json"]
            if let session { headers["mcp-session-id"] = session }
            return RelayResponse(id: request.id, status: status, headers: headers, body: body?.serialized() ?? "")
        }
        switch request.method {
        case "GET": return RelayResponse(id: request.id, status: 405, headers: ["allow": "POST, DELETE"], body: "")
        case "DELETE":
            // The client ended its session: when it began the task, the task is over too.
            if let s = request.headers["mcp-session-id"] {
                _ = sessions.update { $0.remove(s) }
                clientNames.update { $0[s] = nil }
                sessionSignal.value?(.ended(id: s))
                _ = await endTask(session: s)
            }
            return RelayResponse(id: request.id, status: 200, headers: [:], body: "")
        case "POST": break
        default: return RelayResponse(id: request.id, status: 405, headers: ["allow": "POST, DELETE"], body: "")
        }
        guard let message = try? JSON.parse(request.body) else {
            return answer(400, rpcError(nil, -32700, "Parse error"))
        }
        let session = request.headers["mcp-session-id"]
        if let batch = message.array {
            var replies: [JSON] = []
            for item in batch { if let r = await rpc(item, session: session, answerBy: request.answerBy, connector: request.headers[Self.connectorHeader]).reply { replies.append(r) } }
            return replies.isEmpty ? RelayResponse(id: request.id, status: 202, headers: [:], body: "") : answer(200, .array(replies), session: session)
        }
        let (reply, newSession) = await rpc(message, session: session, answerBy: request.answerBy, connector: request.headers[Self.connectorHeader])
        guard let reply else { return RelayResponse(id: request.id, status: 202, headers: [:], body: "") }
        return answer(200, reply, session: newSession ?? session)
    }

    func rpcError(_ id: JSON?, _ code: Int, _ message: String) -> JSON {
        ["jsonrpc": "2.0", "id": id ?? .null, "error": ["code": .number(Double(code)), "message": .string(message)]]
    }

    func rpc(_ message: JSON, session: String?, answerBy: Double? = nil, connector: String? = nil) async -> (reply: JSON?, session: String?) {
        let id = message["id"]
        guard let method = message["method"]?.string else { return (id == nil ? nil : rpcError(id, -32600, "Invalid Request"), nil) }
        let isNotification = id == nil
        func result(_ value: JSON) -> JSON { ["jsonrpc": "2.0", "id": id ?? .null, "result": value] }
        switch method {
        case "initialize":
            host?.warmUp()
            let asked = message["params"]?["protocolVersion"]?.string ?? Self.protocolVersions[0]
            let version = Self.protocolVersions.contains(asked) ? asked : Self.protocolVersions[0]
            let newSession = UUID().uuidString.lowercased()
            sessions.update { _ = $0.insert(newSession) }
            let info = message["params"]?["clientInfo"]
            let computer = ClientComputer(message["params"]?["_meta"]?["poki/client"])
            if let computer { sessionComputers.update { $0[newSession] = computer } }
            sessionSignal.value?(.started(id: newSession, client: info?["name"]?.string ?? "An agent", version: info?["version"]?.string, connector: connector, computer: computer))
            if let client = message["params"]?["clientInfo"]?["name"]?.string, !client.isEmpty { clientNames.update { $0[newSession] = String(client.prefix(40)) } }
            return (result([
                "protocolVersion": .string(version),
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "poki", "version": "1.0"],
                "instructions": .string(Self.toolInstructions(includeScreenHistory: isScreenHistoryEnabled)),
            ]), newSession)
        case "notifications/initialized", "notifications/cancelled": return (nil, nil)
        case "ping": return (isNotification ? nil : result(.object([:])), nil)
        case "tools/list": return (result(["tools": .array(listedTools + hostTools.value.map(\.listing))]), nil)
        case "tools/call":
            let name = message["params"]?["name"]?.string ?? ""
            let args = message["params"]?["arguments"] ?? .object([:])
            // A session Poki never saw begin (it began before Poki last started): the app is told,
            // so it can name the client from what it kept (the connector's agent, the last client).
            if let session, clientNames.value[session] == nil {
                clientNames.update { $0[session] = "" }
                sessionSignal.value?(.started(id: session, client: "", version: nil, connector: connector))
            }
            if let session, let refusal = computerRefusal(sessionComputers.value[session]) {
                return (result(["content": .array([["type": "text", "text": .string("error: \(refusal) Nothing was sent.")]]), "isError": true]), nil)
            }
            let output = await call(name, args, session: session, answerBy: answerBy)
            var content: [JSON] = [["type": "text", "text": .string(output.text)]]
            if let png = output.png { content.append(["type": "image", "data": .string(png.base64EncodedString()), "mimeType": "image/png"]) }
            else if let jpeg = output.jpeg { content.append(["type": "image", "data": .string(jpeg.base64EncodedString()), "mimeType": "image/jpeg"]) }
            return (result(["content": .array(content), "isError": .bool(output.isError)]), nil)
        default:
            if isNotification { return (nil, nil) }
            return (rpcError(id, -32601, "Method not found: \(method)"), nil)
        }
    }

    // MARK: Tools

    static let instructions = "look reads the iPhone's screen; do runs actions and then reads it. Both return the app in front, numbered elements and a screenshot whose pixels are screen points. Use the numbers from the latest answer; an element that stays on screen keeps its number, and do lists only what changed. Decide what happened from the elements, the screen_changed line and the picture. To reach something further down a list, use scroll_to with its text before trying swipes. Some actions (payments, deleting, sending messages, calls, passwords) need the owner's approval on the phone; do says so instead of sending them. Only the owner approves, by hand: do takes no input inside the Poki app. When the tree is late the elements come from the picture and a tap on a point of the picture always works: there is always a way on. A step that is the owner's to do (a password, a verification, a checkout you will not make) is handed to them with {handoff: {kind, text}}; keep polling look while they do it, then go on. When the owner's task is done, put finish: true on the last do (its actions may be empty): the phone then goes back to the app the owner asked from, where they read your reply. Saved skills repeat a whole path in one call: do {run: \"name\"} (skills {action: \"list\"} names them); after a task that worked, skills {action: \"save\"} keeps its steps for next time, and remember keeps a fact about the owner. When you already know the way through several screens, send it as one do {path: {goal, steps}} with each target named by its text instead of one call per screen. Give every do with actions an intent, one short sentence on what it is for, and keep the owner's record of the session with do {note: \"...\"} when you find or decide something: the owner reads both afterwards, and a sensitive step that the intent does not cover goes to them."

    static let tools: [JSON] = [
        ["name": "look", "description": "Read the screen now: the app in front, the numbered elements (role, \"label = value\", [x,y,w,h] in screen points; + marks elements new since the last read, ~ moved ones) and a screenshot that is one pixel per screen point, so a point on the picture is a point to tap. Repeated text, scroll bars and empty containers are left out and long labels are cut; full=true lists every element as the tree has it and adds the text read from the picture inside [collapsed] elements (an app showed a whole cell, buttons and all, as one element). Full mode skips Poki’s label shortening, but the app or iOS accessibility snapshot can supply partial text without a marker. Numbers stay the same while an element stays on screen.",
         "inputSchema": ["type": "object", "properties": ["full": ["type": "boolean"], "picture": ["description": "true (default): the screenshot at screen points. false: no picture, the elements only. \"full\": the phone's own PNG at full pixels, to save or to read small text.", "anyOf": [["type": "boolean"], ["type": "string", "enum": ["full"]]]], "pane": ["type": "string", "enum": ["left", "right", "auto"], "description": "On a supported Duo in landscape Split View with Poki in the background, select the visible left or right app. Subsequent look and do use that pane and pane-relative points. Select the other pane with a fresh look. Auto clears the selection."]], "additionalProperties": false],
         "annotations": ["readOnlyHint": true]],
        ["name": "do", "description": "Run actions in order, then read the screen once. The answer says what each action did, screen_changed (true or false: whether the elements or the picture differ from the read before), and only the elements that are new (+) or moved (~); the others keep their numbers (full=true lists all and skips Poki’s label shortening; source text can still be partial without a marker). Actions: {run: \"skill name\"} or {run: {name, with: {text_1: \"…\"}}} (replays a saved skill in this one call: each step waits for its target and acts only on a single match, the end check is read, and it stops at the first screen that differs with the reason and the screen, from where you go on by hand; steps that need the owner's approval are handed back to you); {path: {goal: \"what this is for\", steps: [{tap: \"General\"}, {tap: {contains: \"Alex\", with: \"Acme\"}}, {choose: [{when: \"C\", tap: \"C\"}, {tap: \"AC\"}], optional: true}, {type: \"text\", into: \"Search\"}, {key: \"return\"}]}} (up to 20 steps written ahead when you know the way: a target is text, {label, type?, with?}, or {contains, with?} (row qualifier for duplicate items), never a number. {choose: [...]} picks the first matching visible branch once (up to 6 branches, 4 plain steps each, no nesting) and stops on ambiguity. Each step waits for its target and stops on the first mismatch; a step may carry expect: \"text\" or optional: true. On the path: dismiss: [\"Not Now\", \"Later\"] closes listed blockers; expect: [\"text\"] checks the last screen; read: [\"label\"] waits (wait_ms up to 10000) and returns label = value, or hands back the fresh screen with missing fields without guessing or repeating sent steps. None of this needs a model. With a fast decision model: target {find: \"what it is\"} and step check: \"what should be true\"); {tap: n} or {tap: [x, y]} (a numbered element is tapped at its centre, or at the nearest free point when the tree puts something over its centre, and the answer says so; only an element with no part on the screen is refused as not_hittable); {type: \"text\", ref?: n, clear?: true, via?: \"paste\"} (taps n first, then types the text as key presses and says what the field holds afterwards; via paste is the backup when typing comes out wrong: it pastes through the field's menu and puts the owner's clipboard back); {key: \"return\"|\"delete\"|\"tab\"|\"space\"|\"escape\"}; {scroll_to: \"text\"} or {scroll_to: {text or ref, in?: n, direction?: \"down\", max_swipes?: 12}} (the best way to bring something into view: it scrolls until the text is fully on screen and says where, up to 12 s; when it stops short it says so and a second call goes on from there); {swipe: \"up\"|\"down\"|\"left\"|\"right\"} or {swipe: {direction, in?: n, distance?: \"short\"|\"long\"|\"scroll\"}} (inside the biggest list or n, clear of bars; for page-by-page reading, use distance: \"scroll\" one step at a time and check overlap before continuing; other distances flick; direction is where the finger moves, so up shows what is further down); {drag: {from: n or [x, y], to: n or [x, y], ms?: 400, hold_ms?: 0}} or {drag: [x1, y1, x2, y2]} (the content follows the finger and stops where it stops; hold_ms first to pick something up. For a Split View drop, look at the destination, then select the source with look. Use {drag: {from: ref or [x,y], to: [x,y], to_pane: \"left\" or \"right\"}}, with destination-local points. Look at the destination again to verify); {long_press: n or [x, y] or {ref, ms?}}; {adjust: {ref, value, min?, max?, from?: [x, y]}} (sets a slider or other adjustable control: value from 0 to 1, a percentage such as \"40%\", or a number with the control's min and max; the thumb is dragged from where the control's value puts it, or from `from`, the answer says the value it landed on, and one correction is made when that is more than 3 % off); {pinch: {ref or x, y, scale}}; {button: \"home\"|\"lock\"|\"volume_up\"|\"volume_down\"}; {launch: \"bundle id or app name\"} or {launch: {bundle or name, fresh: true}} (with Apps by Name on, a launch string first matches an installed bundle ID exactly, then an installed app by name. If neither matches, no actions are sent. Use the bundle field to pass an ID directly to the runner); {wait_until: \"text\"} or {wait_until: {text, gone?: true, ms?: 3000}} or {wait_until: {settled: true, ms?}} (reads the screen until the text appears or goes, or the screen holds still; use it instead of fixed waits); {wait: ms} (nonnegative milliseconds, capped at 3000 ms and the remaining call time); {back: true} (the top-left back button if one is listed, else an edge swipe from the left); {handoff: {kind: \"passcode\"|\"password\"|\"verification\"|\"payment\"|\"other\", text: \"what the owner must do\"}} (when a step is the owner's to do, by your own judgement: it is shown on the phone with a Done button, no input is sent until they tap Done or you send {handoff: false}, and you keep polling with look or {wait_until: {handoff_done: true, ms?: 10000}} rather than ending your work). Any action may carry intent: \"why\" (a few words on what the step is for): it is kept with the step when the task is saved as a skill. When the owner has picked a fast decision model, a skill or a path that meets something unexpected (a prompt in the way, a button renamed or moved) is fixed on the way from the step's target and intent, and the answer says what was fixed; a fix is only made when it is clearly right and never where the owner's approval is needed. Points are screen points, like the frames and the screenshot's pixels. Chain in one do the steps you can foresee: after an action that could change the screen, each later press is checked on a fresh read of the screen it lands on, and it is held (not_sent, with the screen) only when what lies there now needs the owner's approval or the screen could not be read. For a task started by the owner in Poki, the phone checks Automatic Unlock before returning screen: locked. If it remains locked, only button actions can be sent and the owner can unlock it. Each action is reported as sent, not_sent or unknown; it stops at the first action that fails. A type that fails or times out is checked against the focused field first: the text already there counts as typed, an empty field (its placeholder counts as empty) gets one more try, and a field holding anything else, half the text or other text, is not typed into again unless clear is set; no other action that may have been delivered is ever re-sent. Payments, deleting, sending messages and passwords need the owner's approval on the phone: the plain actions before the first such action are sent, the rest are not. do holds for the owner's answer (up to about two minutes, less behind a relay that gives up sooner) and goes on in the same call once they approve; when that time runs out the answer says approval_required and which actions to send again, on their own, after they approve. A runner still finishing an earlier request answers not_sent and busy; call look again then. finish: true on the do that completes the owner's task (actions may be empty): after the actions and the read, the phone goes back to the app the task began in, where the owner asked, so they see your reply there; leave it off while more steps follow. app: \"name or bundle id\" beside actions names the app this work is in: it is brought to the front first when it is not there, and it stays the session's app for the calls after, so it is given once; when another app is in front later the answer says so, app again brings it back, and app: false or finish lets go of it. The screen still changes under a kept app: use the numbers of the latest read.",
         "inputSchema": ["type": "object", "properties": ["actions": ["type": "array", "items": ["type": "object"], "minItems": 0, "maxItems": 20], "full": ["type": "boolean"], "picture": ["description": "true (default): the screenshot at screen points. false: no picture, the elements only. \"full\": the phone's own PNG at full pixels, to save or to read small text.", "anyOf": [["type": "boolean"], ["type": "string", "enum": ["full"]]]], "finish": ["type": "boolean"], "app": ["description": "The app to work in, by name or bundle id; kept for the session. false lets go of it."], "intent": ["type": "string", "description": "Required on every do with actions: one short sentence, in the owner's language, on what these actions are for (\"Open the Wi-Fi settings to check the network\"). The owner reads it beside the steps afterwards, and a sensitive step is judged against it: a step it does not cover, or a do without it, goes to the owner."], "note": ["type": "string", "description": "A line for the owner's record of this session: what you found, decided or are about to do (\"The booking needs a passport number, asking the user\"). With no actions, nothing is sent and the screen is not read."]], "required": ["actions"], "additionalProperties": false]],
        skillsTool,
        ["name": "status", "description": "Poki's state without touching the phone: the runner, the relay, and any approval waiting on the phone.",
         "inputSchema": ["type": "object", "properties": .object([:]), "additionalProperties": false],
         "annotations": ["readOnlyHint": true]],
    ]

    public struct SplitViewRead: Sendable {
        public let side: String
        public let app: String
        public let otherApp: String
        public let layout: String
    }

    /// The elements shown to the model in a full screen read, keyed by their displayed references.
    public struct NumberedScreen: Sendable {
        public let bundleID: String
        public let elements: [Int: Element]
    }

    /// A tool's answer for a caller in the app itself (the chat's model loop), without MCP framing.
    public struct ToolAnswer: Sendable {
        public let text: String
        public let jpeg: Data?
        public let isError: Bool
        public let splitView: SplitViewRead?
        public let splitViewNeedsRead: Bool
        /// The app in front and its element tree as the read behind this answer saw them, free of the
        /// read's time and of what changed since the read before; nil for an answer with no tree.
        public let screen: String?
        public let waitingForOwner: Bool
        /// The runner was still starting. No input was sent.
        public let runnerStarting: Bool
        public let automationAuthorizationDeclined: Bool
        public let manualUnlockRequired: Bool
        public let replayedSkills: [String]
        public let numberedScreen: NumberedScreen?
        public let offeredMemories: [MemoryNote]
        public let readApp: String?
        public let actionFinishedAt: Date?
        public let actionFinishedUptime: Double?
        public let pictureQuality: Double?
        public init(text: String, jpeg: Data?, isError: Bool, splitView: SplitViewRead? = nil, splitViewNeedsRead: Bool = false, screen: String? = nil, waitingForOwner: Bool = false, runnerStarting: Bool = false, automationAuthorizationDeclined: Bool = false, manualUnlockRequired: Bool = false, replayedSkills: [String] = [], numberedScreen: NumberedScreen? = nil, offeredMemories: [MemoryNote] = [], readApp: String? = nil, actionFinishedAt: Date? = nil, actionFinishedUptime: Double? = nil, pictureQuality: Double? = nil) {
            self.text = text; self.jpeg = jpeg; self.isError = isError; self.splitView = splitView
            self.splitViewNeedsRead = splitViewNeedsRead; self.screen = screen; self.waitingForOwner = waitingForOwner
            self.runnerStarting = runnerStarting
            self.automationAuthorizationDeclined = automationAuthorizationDeclined
            self.manualUnlockRequired = manualUnlockRequired
            self.replayedSkills = replayedSkills
            self.numberedScreen = numberedScreen
            self.offeredMemories = offeredMemories
            self.readApp = readApp
            self.actionFinishedAt = actionFinishedAt
            self.actionFinishedUptime = actionFinishedUptime
            self.pictureQuality = pictureQuality
        }
    }

    /// Calls `look`, `do` or `status` from inside the app, the same way an MCP client's `tools/call`
    /// does: one call at a time, the same approval rules, the same events. `arguments` is the JSON
    /// object the model sent.
    /// `conversation`: the app's saved conversation a `routines` call comes from, kept with a note as
    /// where it was heard.
    public func callTool(_ name: String, arguments: String, localSession: String? = nil, expectedApps: Set<String>? = nil, conversation: String? = nil, localTask: String? = nil, offeredMemoryIDs: Set<String> = [], onActionSucceeded: ActionSucceeded? = nil) async -> ToolAnswer {
        let args = (try? JSON.parse(arguments)) ?? .object([:])
        let output = await call(name, args, session: localSession, local: true, expectedApps: expectedApps, conversation: conversation, localTask: localTask ?? localSession, offeredMemoryIDs: offeredMemoryIDs, onActionSucceeded: onActionSucceeded)
        return ToolAnswer(text: output.text, jpeg: output.jpeg, isError: output.isError, splitView: output.splitView,
                          splitViewNeedsRead: output.splitViewNeedsRead, screen: output.screen, waitingForOwner: output.waitingForOwner, runnerStarting: output.runnerStarting,
                          automationAuthorizationDeclined: output.automationAuthorizationDeclined,
                          manualUnlockRequired: output.manualUnlockRequired, replayedSkills: output.replayedSkills,
                          numberedScreen: output.numberedScreen, offeredMemories: output.offeredMemories, readApp: output.readApp,
                          actionFinishedAt: output.actionFinishedAt, actionFinishedUptime: output.actionFinishedUptime,
                          pictureQuality: output.pictureQuality)
    }

    /// Returns the indices of writes that were not saved. A required failure discards the whole batch.
    public func saveTaskMemories(_ writes: [TaskMemoryWrite], conversation: String, task: String) -> [Int] {
        guard !writes.isEmpty, let store = computer.memory, gate.tryEnter() else { return Array(writes.indices) }
        defer { gate.leave() }
        return store.saveTaskMemories(writes) { staged, write in
            guard let args = try? JSON.parse(write.arguments),
                  let action = args["action"]?.string, ["save", "remember"].contains(action) else { return false }
            return !skillsCall(args, session: nil, conversation: conversation, recordingTask: task, store: staged).isError
        }
    }

    /// The tools as MCP lists them (name, description, inputSchema), as a JSON array, and the
    /// instructions MCP clients get, for a model loop inside the app.
    public static var toolCatalogJSON: String { toolCatalogJSON(includeScreenHistory: false) }
    public static func toolCatalogJSON(includeScreenHistory: Bool) -> String {
        JSON.array(includeScreenHistory ? tools + [screenHistoryTool] : tools).serialized()
    }
    public static var toolInstructions: String { toolInstructions(includeScreenHistory: false) }
    public static func toolInstructions(includeScreenHistory: Bool) -> String {
        includeScreenHistory ? instructions + " " + screenHistoryInstructions : instructions
    }
    var isScreenHistoryEnabled: Bool { config.screenHistory?.isEnabled() == true }
    var listedTools: [JSON] { isScreenHistoryEnabled ? Self.tools + [Self.screenHistoryTool] : Self.tools }

    /// A cancelled call answers at once, while the action it had sent may still be running on the
    /// phone. True once the runner is through with it, false if it is not within `timeout`.
    public func settle(timeout: Double) async -> Bool {
        await computer.runner.settle(timeout: timeout)
    }

    /// The finished task's pictures grouped by the screenshots that supplied their coordinates.
    public func itemPictures(_ requests: [String: ItemPictureRequest], localTask: String) async -> [ItemPictures] {
        guard !requests.isEmpty, await gate.enter(waiting: 2) else { return [] }
        defer { gate.leave() }
        return itemPictureSources.pictures(requests, task: localTask)
    }

    /// The chat can set up an iPhone workspace while it owns the same queue its pane tools use.
    /// Launcher steps are device-local and are never listed as model or connector tools.
    public func prepareWorkspace(session: String) async -> Bool {
        guard runner.transport.supportsPaneSelection, await gate.enter(waiting: config.busyWait) else { return false }
        defer { gate.leave() }
        guard !PhoneOperationCancellation.stopped else { return false }
        return computer.reserveWorkspace(session: session)
    }

    /// Release the local workspace after iOS declined automation, without calling the runner.
    public func discardWorkspace(session: String) async {
        guard await gate.enter(waiting: config.busyWait) else { return }
        defer { gate.leave() }
        guard computer.ownsTask(session: session) else { return }
        computer.forgetTask(discardingPane: true)
    }

    public func clearWorkspacePaneForSetup(session: String) async -> Bool {
        guard await gate.enter(waiting: config.busyWait) else { return false }
        defer { gate.leave() }
        guard !PhoneOperationCancellation.stopped else { return false }
        return await computer.clearWorkspacePaneForSetup(session: session)
    }

    public func bindCompanionTarget() async -> Bool {
        guard runner.transport.supportsPaneSelection, await gate.enter(waiting: config.busyWait) else { return false }
        defer { gate.leave() }
        guard !computer.hasLocalWorkspace else { return false }
        return await computer.bindCompanionTarget()
    }

    public func workspaceLauncherStep(session: String, request: JSON) async throws -> JSON {
        guard runner.transport.supportsPaneSelection, await gate.enter(waiting: config.busyWait) else { throw CancellationError() }
        defer { gate.leave() }
        guard !PhoneOperationCancellation.stopped else { throw CancellationError() }
        guard computer.hasLocalWorkspace, !computer.heldByLocalTask(otherThan: session), !computer.handoffWaiting else { throw CancellationError() }
        return try await runner.call("POST", "/poki/workspace-launcher", request, timeout: 12, countsAsMiss: false)
    }

    /// A short line of an agent's own words, trimmed, or nil.
    static func words(_ value: JSON?, limit: Int) -> String? {
        guard let text = value?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        let line = text.components(separatedBy: .newlines).joined(separator: " ")
        return String(line.prefix(limit))
    }

    func call(_ name: String, _ args: JSON, session: String? = nil, answerBy: Double? = nil, local: Bool = false, expectedApps: Set<String>? = nil, conversation: String? = nil, byOwnersVoice: Bool = false, localTask: String? = nil, offeredMemoryIDs: Set<String> = [], fastVoiceDirect: Bool = false, onActionSucceeded: ActionSucceeded? = nil) async -> ToolResult {
        let cancellation = PhoneOperationCancellation.automation ?? host?.automationCancellation
        return await PhoneOperationCancellation.$automation.withValue(cancellation) {
            await callInAutomationScope(name, args, session: session, answerBy: answerBy, local: local,
                                        expectedApps: expectedApps, conversation: conversation, byOwnersVoice: byOwnersVoice,
                                        localTask: localTask, offeredMemoryIDs: offeredMemoryIDs,
                                        fastVoiceDirect: fastVoiceDirect, onActionSucceeded: onActionSucceeded)
        }
    }

    private func callInAutomationScope(_ name: String, _ args: JSON, session: String?, answerBy: Double?, local: Bool, expectedApps: Set<String>?, conversation: String?, byOwnersVoice: Bool, localTask: String?, offeredMemoryIDs: Set<String>, fastVoiceDirect: Bool, onActionSucceeded: ActionSucceeded?) async -> ToolResult {
        if name == "status" { return status(includeOwnerDecisions: !fastVoiceDirect) }
        guard !PhoneOperationCancellation.stopped else { return Computer.stoppedResult }
        if fastVoiceDirect, name != "look", name != "do" {
            return ToolResult(text: "unknown tool \(name); fast voice supports look, do, and status", jpeg: nil, isError: true)
        }
        if name == "screen_history" { return await screenHistoryCall(args, answerBy: answerBy) }
        if name == "get_screenshot", local, !byOwnersVoice {
            guard let id = args["screenshot_id"]?.string, !id.isEmpty, let localTask else {
                return ToolResult(text: "Use a screenshot_id from this task.", jpeg: nil, isError: true)
            }
            guard await gate.enter(waiting: 2) else {
                return ToolResult(text: "Poki is busy. Try retrieving the screenshot again.", jpeg: nil, isError: true)
            }
            defer { gate.leave() }
            guard !PhoneOperationCancellation.stopped, let jpeg = taskScreenshots.screenshot(id, task: localTask) else {
                return ToolResult(text: "This screenshot is no longer available in this task.", jpeg: nil, isError: true)
            }
            return ToolResult(text: "Earlier screenshot \(id). Use a current screen read for taps.", jpeg: jpeg, isError: false)
        }
        if let tool = hostTools.value.first(where: { $0.name == name }) {
            return await callHostTool(tool, args, session: session, answerBy: answerBy)
        }
        if name == "skills" || name == "routines" {
            // Memory only: no phone input, so it does not wait for a look or do in progress.
            let received = now()
            computer.lastCallTook = nil
            let result = skillsCall(args, session: session, conversation: conversation)
            computer.lastCallTook = now() - received
            return result
        }
        guard name == "look" || name == "do" else { return ToolResult(text: "unknown tool \(name); the tools are \((listedTools.compactMap { $0["name"]?.string } + hostTools.value.map(\.name)).joined(separator: ", "))", jpeg: nil, isError: true) }
        let actions = args["actions"]?.array ?? []
        if name == "do", args["actions"]?.array == nil || actions.count > 20 || actions.contains(where: { $0.object == nil }) {
            return ToolResult(text: "error: actions must be an array of 0 to 20 action objects; nothing was sent.", jpeg: nil, isError: true)
        }
        let intent = name == "do" ? Self.words(args["intent"], limit: 160) : nil
        if name == "do", let note = Self.words(args["note"], limit: 500) {
            if !fastVoiceDirect {
                emit(.sessionNote(session: local ? nil : session, text: note))
            }
            // A note alone is only kept: nothing is sent and the screen is not read.
            if actions.isEmpty, args["finish"]?.bool != true, args["app"] == nil {
                return ToolResult(text: "noted: the line is in the owner's record of this session. Nothing was sent.", jpeg: nil)
            }
        }
        let received = now()
        computer.lastCallTook = nil
        let activity = ToolActivity(id: UUID().uuidString, name: name, summary: name == "do" ? computer.labels(actions) : "Look at the screen", started: Date(), session: local ? nil : session, intent: intent)
        // One tool call at a time per phone; a second waits briefly, then says what the first is doing.
        guard await gate.enter(waiting: config.busyWait) else {
            guard !PhoneOperationCancellation.stopped else { return Computer.stoppedResult }
            if host?.currentRunner.isWaitingForAutomation == true {
                return ToolResult(text: "Poki is waiting for automation to be ready. Nothing was sent.", jpeg: nil, waitingForOwner: true)
            }
            if computer.hasLocalWorkspace {
                return ToolResult(text: "busy: Poki is still working in Split View; nothing was sent.", jpeg: nil, isError: true)
            }
            if fastVoiceDirect { return ToolResult(text: "busy: another call is still running; nothing was sent.", jpeg: nil, isError: true) }
            // The screenshot is served apart from the runner's queue, so a busy answer still shows
            // the screen (the owner's rule: every answer carries the picture while the runner is up).
            return await computer.withPicture("busy: another call is still running (\(gate.current ?? "a tool")); nothing was sent. Call again in a moment.", timeout: 3, remember: false, isErrorWithoutPicture: false)
        }
        if PhoneOperationCancellation.stopped {
            gate.leave()
            return Computer.stoppedResult
        }
        if computer.heldByLocalTask(otherThan: session) {
            gate.leave()
            return ToolResult(text: "another task is using Split View; wait for it to finish", jpeg: nil, isError: true)
        }
        let gateWaited = now() - received
        let previousOwner = computer.origin?.session
        let previousTaskWasIdle = computer.beginsTask()
        gate.current = "\(name): \(activity.summary)"
        if !fastVoiceDirect {
            emit(.toolStarted(activity))
        }
        // The owner's time on an approval, and the runner's start, come on top of the tool's own time.
        let deadline = config.toolDeadline + (name == "do" && !fastVoiceDirect ? config.approvalWait : 0) + config.runnerWait + 1
            + (local ? Computer.authorizationWait : 0)
        var output: ToolResult
        computer.failureLog.value = nil
        let pictureChoice = args["picture"]
        let wantPicture = pictureChoice != .bool(false)
        let fullPicture = pictureChoice == .string("full")
        let lightRead = args["light"]?.bool ?? false
        let lightLimits: SnapshotLimits = lightRead ? .fastVoice : .light
        let verifyLaunchOnly = local && (args["verify_launch"]?.bool ?? false)
        let streamContinue = local && (args["stream_continue"]?.bool ?? false)
        do {
            output = try await withDeadline(deadline, name) { [computer] in
                if name == "look" {
                    if let pane = args["pane"], pane.string == nil {
                        return ToolResult(text: "pane must be left, right, or auto", jpeg: nil, isError: true)
                    }
                    return await computer.look(full: args["full"]?.bool ?? false, pane: args["pane"]?.string, session: session, local: local, expectedApps: expectedApps, localTask: localTask, wantPicture: wantPicture, fullPicture: fullPicture, preferLightTree: lightRead, lightLimits: lightLimits, fastVoiceDirect: fastVoiceDirect)
                }
                return await computer.act(actions: actions, full: args["full"]?.bool ?? false, finish: fastVoiceDirect ? false : (args["finish"]?.bool ?? false), session: session, answerBy: answerBy, app: fastVoiceDirect ? nil : args["app"], byOwnersVoice: byOwnersVoice, local: local, localTask: localTask, intent: intent, wantPicture: wantPicture, fullPicture: fullPicture, preferLightTree: lightRead, lightLimits: lightLimits, verifyLaunchOnly: verifyLaunchOnly, streamContinue: streamContinue, fastVoiceDirect: fastVoiceDirect, dispatchOnly: fastVoiceDirect && args["fast_voice_dispatch_only"]?.bool == true, priorTapRefs: fastVoiceDirect && args["fast_voice_prior_tap"]?.bool == true, onActionSucceeded: onActionSucceeded)
            }
        } catch {
            // Never reached in practice (every step has its own deadline), but a call always answers.
            output = ToolResult(text: "error: \(error); what was sent is unknown. Call look to see the screen.", jpeg: nil, isError: true)
        }
        if !fastVoiceDirect, let previousOwner, previousTaskWasIdle || computer.origin?.session != previousOwner {
            await host?.externalTaskFinished(session: previousOwner)
        }
        if !fastVoiceDirect, let finished = output.finishedExternalSession, finished != previousOwner {
            await host?.externalTaskFinished(session: finished)
        }
        if PhoneOperationCancellation.stopped { output = Computer.stoppedResult }
        if local, !fastVoiceDirect, session == nil, let localTask, localTask == computer.recordingTask,
           !output.isError, let app = output.readApp?.lowercased(), app != "com.apple.springboard",
           let memory = computer.memory, computer.memoryAppsOffered.insert(app).inserted {
            let brief = memory.appMemoryBrief(for: app, excluding: offeredMemoryIDs)
            if !brief.notes.isEmpty {
                output.text += "\n" + brief.text
                output.offeredMemories = brief.notes
            }
        }
        if local, !fastVoiceDirect, let localTask, let source = output.itemPictureSource {
            let id = itemPictureSources.record(source, task: localTask)
            if let jpeg = output.jpeg {
                taskScreenshots.record(jpeg, id: id, task: localTask)
            }
            output.text += "\nscreenshot_id: \(id)"
        }
        gate.current = nil
        gate.leave()
        // The MCP's own time around the tool (gym: a call measured 25.5 s outside against 9.2 s
        // inside): the wait for the call before, and the answer's making after.
        if let inside = computer.lastCallTook, now() - received - inside > 2 {
            let after = now() - received - inside - gateWaited
            do {
                output.text += "\nat the MCP: \(Computer.seconds(now() - received)) s from the request to this answer, \(Computer.seconds(inside)) s of it the tool's own\(gateWaited > 0.5 ? ", \(Computer.seconds(gateWaited)) s waiting for the call before to finish" : "")\(after > 0.5 ? ", \(Computer.seconds(after)) s making the answer" : "")"
            }
        }
        let earlier = fastVoiceDirect ? [] : lost.update { l -> [String] in defer { l = [] }; return l }
        if !earlier.isEmpty {
            output.text = "earlier, never delivered to you: " + earlier.joined(separator: "\n\n") + "\n\nnow:\n" + output.text
        }
        let line = output.text.split(separator: "\n").first.map(String.init) ?? ""
        let thumbnail = fastVoiceDirect ? nil : (output.thumbnail ?? output.freshPNG.flatMap { try? host?.jpeg(fromPNG: $0, width: 96, quality: 0.5) })
        // The log keeps the error line too: the step's own wording (it names what a field held by case
        // only), or the answer's first `error:` line. What the call typed is taken out of it either way
        // (a runner's error can echo it). A failed action with a read is not an isError answer (the
        // owner's rule: never an answer that halts the model), so the line is kept whenever there is one.
        var errorLine: String?
        if let found = computer.failureLog.value.map({ "error: \($0)" }) ?? output.text.split(separator: "\n").first(where: { $0.hasPrefix("error:") }).map(String.init) {
            var text = found
            for typed in (args["actions"]?.array ?? []).compactMap({ $0["type"]?.text }).filter({ $0.count >= 2 }).sorted(by: { $0.count > $1.count }) {
                text = text.replacingOccurrences(of: typed, with: "…")
            }
            errorLine = String(text.prefix(300))
        }
        if !fastVoiceDirect {
            emit(.toolFinished(activity, output.isError ? .failed(line) : .done(line), ToolFacts(app: output.observedApp, thumbnail: thumbnail, error: errorLine)))
        }
        return Self.applyPicture(args["picture"], to: output, png: fastVoiceDirect ? output.freshPNG : computer.lastPNG)
    }

    /// picture: true (the default) keeps the screenshot as it is; false leaves it out of the answer
    /// (the elements alone, for a step whose result the text already settles); "full" sends the read's
    /// own PNG at the phone's full pixels instead of the point-sized JPEG. Issue #609: the owner's rule
    /// is that the picture stays unless the caller says it is not needed.
    static func applyPicture(_ choice: JSON?, to output: ToolResult, png: Data?) -> ToolResult {
        var output = output
        switch choice {
        case .bool(false)?:
            if output.jpeg != nil { output.jpeg = nil; output.pictureQuality = nil; output.text += "\npicture: left out (picture: false)" }
        case .string("full")?:
            if output.jpeg != nil, let png { output.png = png; output.jpeg = nil; output.pictureQuality = nil }
            else if output.jpeg != nil { output.text += "\npicture: the full-size picture was not kept, so the screen-point one is sent" }
        default: break
        }
        return output
    }

    private func callHostTool(_ tool: HostTool, _ args: JSON, session: String?, answerBy: Double?) async -> ToolResult {
        func run() async -> ToolResult {
            let answer = await tool.run(args.serialized(), session, answerBy.map { max(0, $0 - now() - 3) })
            return ToolResult(text: answer.text, jpeg: answer.jpeg, isError: answer.isError)
        }
        // A delegating tool makes its own look/do calls.
        guard tool.requiresCurrentTask else { return await run() }
        let pending = "Wait for the owner to answer the pending approval or hand-off, then try again."
        guard pendingApproval == nil, handoff == nil else { return ToolResult(text: pending, isError: true) }
        guard await gate.enter(waiting: config.busyWait) else {
            return ToolResult(text: "Another phone step is still running. Retry after it finishes.", isError: true)
        }
        defer { gate.leave() }
        guard pendingApproval == nil, handoff == nil else { return ToolResult(text: pending, isError: true) }
        guard let session, computer.ownsTask(session: session), !computer.beginsTask() else {
            return ToolResult(text: "Start a phone task in this MCP session with look or do first.", isError: true)
        }
        return await run()
    }

    func status(includeOwnerDecisions: Bool = true) -> ToolResult {
        let state = host?.currentRunner
        var waitingForOwner = includeOwnerDecisions ? computer.handoffWaiting : false
        if state?.isStarting == true { waitingForOwner = true }
        var lines = ["runner: \(state?.describe ?? "unknown")"]
        if let relay { lines.append("relay: \(relay.stateDescription)") }
        if let decider = config.decider() { lines.append("fast decisions: on (\(decider.name)); \(computer.fixesMade) steps fixed on the way since Poki started") }
        if includeOwnerDecisions {
            if let p = approvals.pending { lines.append("approval waiting on the phone: \(p.summary) (\(p.reason), id \(p.id))") }
            if let line = computer.handoffLine(clear: false) { lines.append(line) }
        }
        if let current = gate.current { lines.append("running: \(current)") }
        return ToolResult(text: lines.joined(separator: "\n"), jpeg: nil, waitingForOwner: waitingForOwner)
    }
}

/// One holder at a time, with a bounded wait to get in. Wakes waiting callers immediately on `leave()`.
final class Gate: @unchecked Sendable {
    private final class Waiter: @unchecked Sendable {
        let id: UInt64
        var continuation: CheckedContinuation<Bool, Never>?
        var resolved = false
        init(id: UInt64) { self.id = id }
    }

    private let lock = NSLock()
    private var held = false
    private var _current: String?
    private var nextID: UInt64 = 0
    private var waiters: [Waiter] = []
    private var cleanup: [@Sendable () -> Void] = []

    /// Serialize a short synchronous state change with the current holder, ahead of queued calls.
    /// The change runs under the gate lock and must not call back into the gate.
    func afterCurrentCall(_ change: @escaping @Sendable () -> Void) {
        lock.withLock {
            if held { cleanup.append(change) } else { change() }
        }
    }

    var current: String? {
        get { lock.lock(); defer { lock.unlock() }; return _current }
        set { lock.lock(); _current = newValue; lock.unlock() }
    }

    func tryEnter() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if held { return false }
        held = true
        return true
    }

    func enter(waiting seconds: Double) async -> Bool {
        if tryEnter() { return true }
        guard seconds > 0 else { return false }
        let waiter: Waiter = lock.withLock {
            nextID &+= 1
            return Waiter(id: nextID)
        }
        let timer = Task { [weak self, waiter] in
            let ns = UInt64(max(0, seconds) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: ns)
            self?.cancelWaiter(waiter)
        }
        defer { timer.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                var granted = false
                var alreadyResolved = false
                lock.lock()
                if waiter.resolved {
                    alreadyResolved = true
                } else if !held && waiters.isEmpty {
                    held = true
                    waiter.resolved = true
                    granted = true
                } else {
                    waiter.continuation = c
                    waiters.append(waiter)
                }
                lock.unlock()
                if granted { c.resume(returning: true) }
                else if alreadyResolved { c.resume(returning: false) }
            }
        } onCancel: {
            self.cancelWaiter(waiter)
        }
    }

    private func cancelWaiter(_ waiter: Waiter) {
        let cont: CheckedContinuation<Bool, Never>? = lock.withLock {
            guard !waiter.resolved else { return nil }
            waiter.resolved = true
            if let idx = waiters.firstIndex(where: { $0.id == waiter.id }) {
                waiters.remove(at: idx)
            }
            let c = waiter.continuation
            waiter.continuation = nil
            return c
        }
        cont?.resume(returning: false)
    }

    func enter(while stillNeeded: @Sendable () async -> Bool) async -> Bool {
        while !Task.isCancelled {
            if await !stillNeeded() { return false }
            if await enter(waiting: 0.05) {
                if !Task.isCancelled, await stillNeeded() { return true }
                leave()
                return false
            }
        }
        return false
    }

    func leave() {
        let next: CheckedContinuation<Bool, Never>? = lock.withLock {
            if !cleanup.isEmpty {
                for change in cleanup { change() }
                cleanup.removeAll()
            }
            while !waiters.isEmpty {
                let w = waiters.removeFirst()
                if !w.resolved, let c = w.continuation {
                    w.resolved = true
                    w.continuation = nil
                    // Keep `held = true` to hand ownership directly to `w`.
                    return c
                }
            }
            held = false
            return nil
        }
        next?.resume(returning: true)
    }
}


extension HostTool {
    /// The tool as tools/list shows it.
    var listing: JSON {
        let schema = (try? JSON.parse(schemaJSON)) ?? ["type": "object"]
        return ["name": .string(name), "description": .string(description), "inputSchema": schema]
    }
}
