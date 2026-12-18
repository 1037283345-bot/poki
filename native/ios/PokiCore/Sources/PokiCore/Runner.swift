import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// How a request to the runner ended, as far as the phone is concerned.
public enum Delivery: String, Sendable {
    case sent
    /// Refused before anything reached the phone.
    case notSent = "not_sent"
    /// It may or may not have reached the phone.
    case unknown
}

public struct RunnerError: Error, CustomStringConvertible, Sendable {
    public var message: String
    public var delivery: Delivery
    public var status: Int? = nil
    /// WebDriver's error code when the runner answered with one ("unknown command", "invalid session id").
    public var code: String? = nil
    /// No answer at all (refused or timed out), as opposed to an answer that says no.
    public var silent = false
    /// A tree read that failed: the app the runner says is in front all the same.
    public var foreground: Foreground? = nil
    public var description: String { message }

    public init(message: String, delivery: Delivery, status: Int? = nil, code: String? = nil, silent: Bool = false, foreground: Foreground? = nil) {
        self.message = message
        self.delivery = delivery
        self.status = status
        self.code = code
        self.silent = silent
        self.foreground = foreground
    }
}

/// Carries cancellation across tool tasks and queued phone requests.
public final class PhoneOperationCancellation: Sendable {
    @TaskLocal public static var current: PhoneOperationCancellation?
    @TaskLocal public static var automation: PhoneOperationCancellation?

    public static var stopped: Bool {
        Task.isCancelled || current?.isCancelled == true || automation?.isCancelled == true
    }

    /// Dispatch queues do not inherit task-local values.
    public static func stopCheck() -> @Sendable () -> Bool {
        let operation = current
        let epoch = automation
        return { operation?.isCancelled == true || epoch?.isCancelled == true }
    }

    private let cancelled = LockedBox(false)
    public init() {}
    public var isCancelled: Bool { cancelled.value }
    public func cancel() { cancelled.value = true }
}

/// Structured tree snapshot delivered directly in-process without XML/JSON serialization.
public struct DirectTreeResult: Sendable {
    public var elements: [Element]
    public var foreground: Foreground
    public var screenSize: ScreenSize?
    public init(elements: [Element], foreground: Foreground, screenSize: ScreenSize? = nil) {
        self.elements = elements
        self.foreground = foreground
        self.screenSize = screenSize
    }
}

/// Raw screenshot bytes delivered directly in-process without Base64/JSON serialization.
public struct DirectScreenCapture: Sendable {
    public var data: Data
    public var companionIdentity: String?
    public var companionBundleID: String?
    public var companionPokiPane: String?
    public init(data: Data, companionIdentity: String? = nil, companionBundleID: String? = nil, companionPokiPane: String? = nil) {
        self.data = data
        self.companionIdentity = companionIdentity
        self.companionBundleID = companionBundleID
        self.companionPokiPane = companionPokiPane
    }
}

/// Lightweight single-point accessibility hit-check result used before follow-up streamed taps.
public struct DirectHitCheckResult: Equatable, Sendable {
    public var bundleID: String
    public var element: Element
    public init(bundleID: String, element: Element) {
        self.bundleID = bundleID
        self.element = element
    }
}

/// Optional fast path for in-process transports (such as `InProcessWDA`) to avoid XML/JSON/Base64
/// round-tripping while keeping `HTTPTransport` and `Runner` watchdog semantics intact.
public protocol DirectAutomationTransport: HTTPTransport {
    var holdsARequest: Bool { get }
    func fetchDirectTree(timeout: Double) async throws -> DirectTreeResult
    func fetchDirectScreenshot(timeout: Double) async throws -> DirectScreenCapture
    func fetchDirectScreenSize(timeout: Double) async throws -> ScreenSize
    func fetchDirectLocked(timeout: Double) async throws -> Bool
    func fetchDirectHitCheck(at point: (x: Double, y: Double), timeout: Double) async throws -> DirectHitCheckResult?
}

public extension DirectAutomationTransport {
    func fetchDirectHitCheck(at point: (x: Double, y: Double), timeout: Double) async throws -> DirectHitCheckResult? {
        nil
    }
}

/// One HTTP exchange. URLSession on the phone; a fake in tests.
public protocol HTTPTransport: Sendable {
    /// In-process reads may change their coordinate space as the owner moves or resizes a window.
    var usesDynamicScreenSize: Bool { get }
    var supportsPaneSelection: Bool { get }
    /// The lock-state request can run without opening an automation session.
    var reportsLockBeforeSession: Bool { get }
    /// True when `/wda/apps/activate` and `/wda/apps/launch` already confirm the target app
    /// reached the foreground before returning 200 OK (e.g. `InProcessWDA` / `PKInProcess`).
    var confirmsLaunchInFront: Bool { get }
    func send(method: String, url: URL, body: Data?, timeout: Double) async throws -> (status: Int, body: Data)
}

public extension HTTPTransport {
    var usesDynamicScreenSize: Bool { false }
    var supportsPaneSelection: Bool { false }
    var reportsLockBeforeSession: Bool { false }
    var confirmsLaunchInFront: Bool { false }
}

public enum TransportError: Error, Sendable {
    /// Nothing listens there (the runner is down).
    case refused
    case timedOut
    case other(String)
}

public final class URLSessionTransport: HTTPTransport {
    let localSession: URLSession
    let publicSession: URLSession

    public init() {
        // Local phone services (loopback and the 10.7.0.1 phone tunnel) must bypass system
        // HTTP/SOCKS proxies so a proxy app on the phone cannot intercept or stall local
        // WebDriverAgent traffic. Public internet endpoints (such as downloading the developer
        // disk image from GitHub) must keep the system proxy intact so users behind a proxy
        // can reach them.
        let local = Self.baseConfiguration()
        local.connectionProxyDictionary = [:]
        localSession = URLSession(configuration: local)

        publicSession = URLSession(configuration: Self.baseConfiguration())
    }

    deinit {
        localSession.finishTasksAndInvalidate()
        publicSession.finishTasksAndInvalidate()
    }

    private static func baseConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return configuration
    }

    /// Whether `url` targets a local phone service rather than the public internet.
    /// Loopback addresses (`127.0.0.0/8`, `localhost`, `::1`), the phone's loopback tunnel
    /// (`10.7.0.1`), IPv6 ULA tunnels (`fc00::/7`), link-local IPv6 (`fe80::/10`, with or
    /// without a zone ID), IPv4-mapped IPv6 addresses targeting those IPv4 ranges, and
    /// `.local` hostnames stay direct; everything else keeps the system proxy configuration.
    static func isLocalPhoneService(_ url: URL) -> Bool {
        #if canImport(FoundationNetworking)
        guard let rawHost = url.host, !rawHost.isEmpty else { return false }
        #else
        guard let rawHost = url.host(percentEncoded: false), !rawHost.isEmpty else { return false }
        #endif
        var host = rawHost.lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        while host.hasSuffix(".") {
            host.removeLast()
        }
        guard !host.isEmpty else { return false }

        if host.contains(":") {
            return isLocalPhoneIPv6(host)
        }

        var four = in_addr()
        if inet_pton(AF_INET, host, &four) == 1 {
            return withUnsafeBytes(of: four.s_addr) { bytes in
                let b = bytes.bindMemory(to: UInt8.self)
                return isLocalPhoneIPv4(b[0], b[1], b[2], b[3])
            }
        }

        return host == "localhost"
            || (host.count > ".localhost".count && host.hasSuffix(".localhost"))
            || (host.count > ".local".count && host.hasSuffix(".local"))
    }

    private static func isLocalPhoneIPv6(_ rawHost: String) -> Bool {
        var host = rawHost
        if let zone = host.firstIndex(of: "%") {
            let zoneID = host[host.index(after: zone)...]
            guard !zoneID.isEmpty else { return false }
            host = String(host[..<zone])
        }
        var six = in6_addr()
        guard inet_pton(AF_INET6, host, &six) == 1 else { return false }
        return withUnsafeBytes(of: six) { bytes in
            let b = bytes.bindMemory(to: UInt8.self)
            // ::1 (loopback)
            if (0..<15).allSatisfy({ b[$0] == 0 }) && b[15] == 1 { return true }
            // fc00::/7 (unique local addresses, including fd00::/8 tunnels)
            if b[0] & 0xfe == 0xfc { return true }
            // fe80::/10 (link-local, including zoned addresses such as fe80::1%utun3)
            if b[0] == 0xfe && b[1] & 0xc0 == 0x80 { return true }
            // ::ffff:0:0/96 (IPv4-mapped IPv6, e.g. ::ffff:127.0.0.1)
            if (0..<10).allSatisfy({ b[$0] == 0 }) && b[10] == 0xff && b[11] == 0xff {
                return isLocalPhoneIPv4(b[12], b[13], b[14], b[15])
            }
            return false
        }
    }

    private static func isLocalPhoneIPv4(_ b0: UInt8, _ b1: UInt8, _ b2: UInt8, _ b3: UInt8) -> Bool {
        b0 == 127 || (b0, b1, b2, b3) == (10, 7, 0, 1)
    }

    func session(for url: URL) -> URLSession {
        Self.isLocalPhoneService(url) ? localSession : publicSession
    }

    func request(method: String, url: URL, body: Data?, timeout: Double) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        // One connection per request to the phone runner. The runner drops a kept-alive connection
        // when it fails to write an answer to it (a request we gave up on), and a request sent on
        // that connection in the same moment is lost with "the network connection was lost" after no
        // time at all.
        if Self.isLocalPhoneService(url) {
            request.setValue("close", forHTTPHeaderField: "Connection")
        }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "content-type")
        }
        return request
    }

    public func send(method: String, url: URL, body: Data?, timeout: Double) async throws -> (status: Int, body: Data) {
        let request = self.request(method: method, url: url, body: body, timeout: timeout)
        do {
            let (data, response) = try await session(for: url).data(for: request)
            return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
        } catch let error as URLError {
            switch error.code {
            case .cannotConnectToHost, .cannotFindHost: throw TransportError.refused
            case .timedOut: throw TransportError.timedOut
            default: throw TransportError.other(error.localizedDescription)
            }
        }
    }
}

/// The WebDriverAgent runner on the phone (W3C WebDriver plus WDA's extensions). Every request has its
/// own timeout, and one session is kept and made again when WDA says it is gone.
/// How much of the tree WDA snapshots: `depth` (WDA default 50) bounds nesting, `children` bounds
/// the children of one element (a feed with hundreds of sibling cells is cut, not nesting). After a
/// read that timed out the next read asks for less; a fast read asks for more again.
struct SnapshotLimits: Equatable, Sendable {
    var depth: Int
    var children: Int
    static let full = SnapshotLimits(depth: 50, children: 2_147_483_647)
    static let light = SnapshotLimits(depth: 50, children: 300)
    /// Shallow visible-area limits used by Fast Voice when callers pass `light: true`.
    static let fastVoice = SnapshotLimits(depth: 16, children: 150)
    static let fewestChildren = 60
    /// Dense list/feed apps whose full AX tree can stall the app's main thread for 7+ seconds.
    static let heavyListBundles: Set<String> = [
        "com.tencent.xin",           // WeChat
        "com.xingin.discover",       // Xiaohongshu
        "com.taobao.taobao4iphone",  // Taobao
        "com.ss.iphone.ugc.aweme",   // Douyin
        "com.xunmeng.pinduoduo",     // Pinduoduo
        "com.360buy.jdmobile",       // JD
        "com.meituan.imeituan",      // Meituan
        "tv.danmaku.bilianime",      // Bilibili
        "com.sina.weibo",            // Weibo
        "com.alipay.iphoneclient",   // Alipay
    ]
    static func isHeavyListApp(_ bundleID: String?) -> Bool {
        guard let bundleID, !bundleID.isEmpty else { return false }
        return heavyListBundles.contains(bundleID.lowercased())
    }
    func capped(for bundleID: String?) -> SnapshotLimits {
        guard Self.isHeavyListApp(bundleID), children > Self.light.children else { return self }
        return SnapshotLimits(depth: depth, children: Self.light.children)
    }
    var isFull: Bool { self == .full }
    /// The next step down: the children first (siblings are what a dense screen has), then the depth.
    var smaller: SnapshotLimits {
        if children > 150 { return SnapshotLimits(depth: depth, children: 150) }
        if depth > 12 { return SnapshotLimits(depth: max(12, depth / 2), children: max(Self.fewestChildren, children / 2)) }
        return SnapshotLimits(depth: depth, children: max(Self.fewestChildren, children / 2))
    }
    /// The next step back up.
    var larger: SnapshotLimits {
        let d = min(50, depth * 2)
        let c = children >= 600 ? Self.full.children : children * 2
        return SnapshotLimits(depth: d, children: c)
    }
    var described: String {
        var parts: [String] = []
        if depth < 50 { parts.append("depth \(depth)") }
        if children != Self.full.children { parts.append("at most \(children) children per element") }
        return parts.joined(separator: ", ")
    }
    var caveat: String {
        var parts: [String] = []
        if depth < 50 { parts.append("deeper parts of nested elements may be missing") }
        if children != Self.full.children { parts.append("only the first \(children) children of each element are listed (the end of a long list, and anything an app put after it, is not; scroll_to finds what is further down)") }
        return parts.joined(separator: "; ")
    }
}

public final class Runner: @unchecked Sendable {
    public let url: URL
    let transport: HTTPTransport
    private let state = LockedBox<(session: String?, misses: Int)>((nil, 0))
    /// Called after `unhealthyAfter` silent requests in a row: at once when the runner refused or
    /// broke the connection, and only after a `GET /status` probe also went unanswered for
    /// `probeTimeout` when the requests merely timed out. WDA serves every request on its main
    /// thread, so one slow read (a big tree, a keyboard coming up) holds back all the others; that
    /// runner is busy, not gone, and restarting it would cost the owner far more than waiting.
    var onUnhealthy: (@Sendable () -> Void)?
    var unhealthyAfter = 2
    var probeTimeout: Double = 15
    private let probing = LockedBox(false)
    /// The request this side gave up on while the runner was still serving it, until a later request
    /// on the runner's queue is answered. WDA serves every request but a few (status, screenshot,
    /// ending a session) one after another on its main thread, so until that one is done the runner
    /// is busy, whatever is sent to it.
    private let stall = LockedBox<(path: String, since: Double)?>(nil)
    /// How many actions this side has given up on (sent, and not answered in time). A call compares
    /// it before and after an action to tell a timeout that reached the runner from one that did not.
    let actionsGivenUp = LockedBox(0)
    /// Queued requests this side is still waiting on. A cancelled one is counted until it has marked
    /// the stall, so `settle` never looks before that.
    private let waitingOn = LockedBox(0)
    private final class SettleWaiter: @unchecked Sendable {
        let id: UInt64
        var continuation: CheckedContinuation<Void, Never>?
        var resolved = false
        init(id: UInt64) { self.id = id }
    }
    private struct SettleState: Sendable {
        var nextID: UInt64 = 0
        var waiters: [SettleWaiter] = []
    }
    private let settleState = LockedBox(SettleState())

    private func wakeSettleWaiters() {
        let waiters: [CheckedContinuation<Void, Never>] = settleState.update { state in
            var ready: [CheckedContinuation<Void, Never>] = []
            ready.reserveCapacity(state.waiters.count)
            for w in state.waiters where !w.resolved {
                w.resolved = true
                if let c = w.continuation {
                    w.continuation = nil
                    ready.append(c)
                }
            }
            state.waiters.removeAll(keepingCapacity: true)
            return ready
        }
        for c in waiters { c.resume() }
    }

    private func cancelSettleWaiter(_ waiter: SettleWaiter) {
        let cont: CheckedContinuation<Void, Never>? = settleState.update { state in
            guard !waiter.resolved else { return nil }
            waiter.resolved = true
            if let idx = state.waiters.firstIndex(where: { $0.id == waiter.id }) {
                state.waiters.remove(at: idx)
            }
            let c = waiter.continuation
            waiter.continuation = nil
            return c
        }
        cont?.resume()
    }
    /// What the runner is still finishing, if anything: "GET /source from 7 s ago (restarted on its
    /// own if it is not through in 15 s)".
    public var busyWith: String? { stall.value.map { "\($0.path) from \(Int((now() - $0.since).rounded())) s ago (the runner is restarted on its own if it is not through in \(Int(wedgedAfter)) s)" } }
    /// A queued request this side gave up on that is still unanswered after this long, while a cheap
    /// queued probe is not answered either, is a wedged runner (seen in the gym: an app whose main
    /// loop hung held WDA's queue for over a minute, and every read, action and screenshot behind it;
    /// WDA's own status answered, so the health probe saw nothing wrong). Nothing sent to it would
    /// run, so it is restarted (`onUnhealthy`), and the next call says why.
    var wedgedAfter: Double = 15
    /// A runner busy with one request longer than this is wedged all the same (testmanagerd waits 60 s
    /// for one request's work to complete).
    var busyLimit: Double = 60
    /// Why the runner was last restarted by this side, for the next call to report (once).
    let lastRestart = LockedBox<String?>(nil)
    /// The host's own way to a screenshot (apart from the runner), used when the runner gives none.
    var screenshotFallback: (@Sendable () async -> Data?)?
    /// Requests WDA answers apart from its queue (FBRoute `.standalone`).
    static let standalone: Set<String> = ["GET /status", "GET /screenshot", "DELETE /session"]

    public init(url: URL, transport: HTTPTransport = URLSessionTransport()) {
        self.url = url
        self.transport = transport
    }

    public var consecutiveMisses: Int { state.value.misses }
    public var hasSession: Bool { state.value.session != nil }

    /// Settings for every session. WDA waits after each gesture until the app has been still for up
    /// to `animationCoolOffTimeout` (2 s) and before each event until it is idle for up to
    /// `waitForIdleTimeout` (10 s); an app that never stops animating (a feed with videos) used all of
    /// both on every drag. Poki pauses briefly itself and the model reads the screen after.
    ///
    /// `accessibilityDeadline` (WDA #1210, off by default): before reading an app's tree WDA checks
    /// that the app's event loop answers within this time, and fails the read if not. Without it a
    /// read of an app that never goes idle (a looping animation over the keyboard on the simulator)
    /// blocks WDA's main thread, and with it every request behind it, screenshots and Home included,
    /// for half a minute.
    /// WDA decides which app is "active" by the app that owns one screen point, by default 20 % in
    /// from the top left, where a notification banner lies (seen on the phone: a Bedtime banner made
    /// a read answer SpringBoard's tree with no app). The centre of the screen belongs to the app,
    /// and to a system alert (a paste or permission prompt) when one is up, so the tree shows it.
    /// `snapshotMaxDepth` (WDA default 50) bounds the tree; after a read that timed out the next
    /// read asks for half the depth (never under 12), and a fast read restores it.
    static func sessionSettings(deadline: Double, limits: SnapshotLimits) -> JSON {
        ["animationCoolOffTimeout": 0, "waitForIdleTimeout": 0.5, "accessibilityDeadline": .number(deadline), "activeAppDetectionPoint": "200,420", "snapshotMaxDepth": .number(Double(limits.depth)), "snapshotMaxChildren": .number(Double(limits.children))]
    }
    /// WDA's settings live in its process (FBConfiguration), not in the session: set once per runner
    /// life, by the first session, and again only to change the depth.
    public var accessibilityDeadline: Double = 2
    /// Hard timeout cap for an unbounded full-tree read before falling back to a lighter tree.
    public var fullTreeTimeout: Double = 2.0
    let limits = LockedBox(SnapshotLimits.full)
    let nextLimits = LockedBox(SnapshotLimits.full)
    let lastForegroundBundleID = LockedBox<String?>(nil)
    let settingsApplied = LockedBox(false)
    /// When the latest input request ended, whatever became of it: the screen may move from then on.
    let lastInputAt = LockedBox<Double?>(nil)

    /// The snapshot limits for the next read, applied through the session's settings when they differ
    /// from what the runner has (a queued request, bounded at 2 s). Without a session they are noted
    /// for the open to apply (every open sends the settings): a read never waits on a session open
    /// for them (the soak: an open that hung held a look 3 s past its read, up to the backstop).
    func useLimits(_ wanted: SnapshotLimits) async {
        guard wanted != limits.value else { return }
        guard hasSession else { limits.value = wanted; return }  // the open sends them
        guard busyWith == nil, let id = try? await session(timeout: 2) else { return }  // a busy runner keeps what it has
        if (try? await raw("POST", "/session/\(id)/appium/settings", ["settings": ["snapshotMaxDepth": .number(Double(wanted.depth)), "snapshotMaxChildren": .number(Double(wanted.children))]], timeout: 2, countsAsMiss: false)) != nil {
            limits.value = wanted
        }
    }

    enum HitCheckOutcome: Sendable {
        case hit(DirectHitCheckResult)
        case unsupported
        case unavailable
    }

    /// Lightweight single-point target check at `(x, y)` before follow-up `stream_continue` taps.
    /// Uses `DirectAutomationTransport.fetchDirectHitCheck` in-process (~10-15 ms) or optional
    /// `POST /poki/hit-check` on HTTP runners, returning `.unsupported` when the runner lacks it.
    func hitCheck(at point: (x: Double, y: Double), timeout: Double) async -> HitCheckOutcome {
        let clamped = max(0.15, min(timeout, 0.8))
        if let direct = transport as? DirectAutomationTransport {
            do {
                let observed = try await withDeadline(clamped + 0.2, "hit check at [\(Int(point.x.rounded())), \(Int(point.y.rounded()))]") {
                    try await direct.fetchDirectHitCheck(at: point, timeout: clamped)
                }
                return observed.map(HitCheckOutcome.hit) ?? .unavailable
            } catch {
                return .unavailable
            }
        }
        do {
            let value = try await raw(
                "POST",
                "/poki/hit-check",
                ["x": .number(point.x), "y": .number(point.y)],
                timeout: clamped,
                countsAsMiss: false
            )
            guard let bundleID = value["bundleId"]?.string, !bundleID.isEmpty,
                  let type = value["type"]?.string, !type.isEmpty else {
                return .unavailable
            }
            let frame = Rect(
                x: value["x"]?.double ?? 0,
                y: value["y"]?.double ?? 0,
                width: value["width"]?.double ?? 0,
                height: value["height"]?.double ?? 0
            )
            let element = Element(
                type: type,
                label: value["label"]?.text,
                value: value["value"]?.text,
                identifier: value["identifier"]?.text,
                frame: frame,
                depth: 1,
                enabled: value["enabled"]?.bool ?? true
            )
            return .hit(DirectHitCheckResult(bundleID: bundleID, element: element))
        } catch let error as RunnerError where error.status == 404 || error.code == "unknown command" || error.code == "unknown method" {
            return .unsupported
        } catch {
            return .unavailable
        }
    }

    /// The runner's settings are in place (a session was opened in this runner's life).
    func ensureSettings(timeout: Double) async {
        guard !settingsApplied.value else { return }
        _ = try? await session(timeout: timeout)
    }

    struct ReplayStep: Sendable {
        let index: Int
        let skill: String?
        let deadline: Double
    }
    typealias AfterInput = @MainActor @Sendable (ReplayStep?) -> Void
    @TaskLocal static var fastVoiceDirect = false
    @TaskLocal static var afterInput: AfterInput?
    @TaskLocal static var replayStep: ReplayStep?

    /// A step whose effect is confirmed can report its sources through the current action.
    func confirmInput() async {
        guard !PhoneOperationCancellation.stopped, let afterInput = Self.afterInput else { return }
        await afterInput(Self.replayStep)
    }

    /// Send checked device input. Session setup and screen reads use call/raw directly.
    func input(_ path: String, _ body: JSON, timeout: Double = 4, countsAsMiss: Bool = true,
               inSession: Bool = true) async throws -> JSON {
        if inSession {
            return try await callInSession("POST", path, body, timeout: timeout, countsAsMiss: countsAsMiss, sendsInput: true)
        }
        return try await request("POST", path, body, timeout: timeout, countsAsMiss: countsAsMiss, sendsInput: true)
    }

    /// One request outside the session. `countsAsMiss: false` for a request that may rightly take long
    /// (a gesture): its timeout is not taken as a sign that the runner is gone.
    public func raw(_ method: String, _ path: String, _ body: JSON? = nil, timeout: Double = 4, countsAsMiss: Bool = true) async throws -> JSON {
        try await request(method, path, body, timeout: timeout, countsAsMiss: countsAsMiss)
    }

    private func request(_ method: String, _ path: String, _ body: JSON?, timeout: Double, countsAsMiss: Bool,
                         sendsInput: Bool = false) async throws -> JSON {
        let target = URL(string: url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + path)!
        let queued = !Self.standalone.contains("\(method) \(Self.short(path))")
        let busyBefore = queued ? busyWith : nil
        if queued { waitingOn.update { $0 += 1 } }
        defer {
            if sendsInput { lastInputAt.value = now() }
            if queued {
                let drained: Bool = waitingOn.update { n in
                    n -= 1
                    return n == 0
                }
                if drained { wakeSettleWaiters() }
            }
        }
        func busyNote() -> String { busyBefore.map { "; the runner is still finishing an earlier \($0)" } ?? "" }
        let result: (status: Int, body: Data)
        let receiptDeadline = now() + timeout + 0.5
        do {
            result = try await withDeadline(timeout + 0.5, "the runner's answer to \(method) \(Self.short(path))") { [transport] in
                guard !PhoneOperationCancellation.stopped else {
                    throw RunnerError(message: "The user cancelled the task. This request was not sent.", delivery: .notSent)
                }
                let payload = body?.data()
                return try await transport.send(method: method, url: target, body: payload, timeout: timeout)
            }
        } catch let error as RunnerError {
            throw error
        } catch TransportError.refused {
            // A refused connection is a runner process that is gone: what it was finishing went with it.
            stall.value = nil
            miss()
            throw RunnerError(message: "the runner is not running (connection refused at \(url.absoluteString)); it is being restarted: call look again in about 10 s", delivery: .notSent, silent: true)
        } catch let error as DeadlineExceeded {
            if countsAsMiss { miss(timedOut: true) }
            if queued { abandon(method, path, endSession: method != "GET") }
            throw RunnerError(message: error.description + busyNote(), delivery: .unknown, silent: true)
        } catch TransportError.timedOut {
            if countsAsMiss { miss(timedOut: true) }
            if queued { abandon(method, path, endSession: method != "GET") }
            throw RunnerError(message: "the runner did not answer \(method) \(Self.short(path)) within \(DeadlineExceeded.format(timeout))" + busyNote(), delivery: .unknown, silent: true)
        } catch is CancellationError {
            // The call's own time ran out around this request (an action's cap): this side gave up on
            // it just as on a timeout, so what is queued behind it must not run late.
            if queued { abandon(method, path, endSession: method != "GET") }
            throw CancellationError()
        } catch {
            miss()
            throw RunnerError(message: "the runner did not answer \(method) \(Self.short(path)): \(error)", delivery: .unknown, silent: true)
        }
        state.update { $0.misses = 0 }
        let parsed = (try? JSON.parse(result.body)) ?? (result.body.isEmpty ? .object([:]) : ["value": .string(String(decoding: result.body, as: UTF8.self))])
        let value = parsed["value"] ?? parsed
        // An answer is the runner through with what it was finishing, unless Poki's own process still
        // holds that request (it answers others beside it).
        let holdsRequest = (transport as? LocalRunner)?.holdsARequest == true
            || (transport as? DirectAutomationTransport)?.holdsARequest == true
        if queued, !holdsRequest { stall.value = nil }
        if let code = value["error"]?.string {
            let message = (value["message"]?.string ?? code).split(separator: "\n").first.map(String.init) ?? code
            let delivery: Delivery = value["delivery"]?.string == Delivery.unknown.rawValue ? .unknown : .notSent
            throw RunnerError(message: "the runner refused \(method) \(Self.short(path)): \(message)", delivery: delivery, status: result.status, code: code)
        }
        if !(200..<300).contains(result.status) {
            throw RunnerError(message: "the runner answered HTTP \(result.status) to \(method) \(Self.short(path))", delivery: .notSent, status: result.status)
        }
        // Only the response that won the deadline race can attribute an input.
        if sendsInput, now() <= receiptDeadline {
            await confirmInput()
        }
        return value
    }

    /// This side gave up on a queued request. The runner still serves it, and everything sent after
    /// it waits its turn behind it, so the next action would run late, after the model had moved on
    /// (seen on the phone: a feed's tree took longer than a read, and the swipes and taps sent after
    /// it landed well after the agent had reported them failed). So the session is ended at once
    /// (`DELETE /session`, answered apart from the queue): WDA answers every request still queued for
    /// it with "session does not exist" and does not run them, and the request it is serving is the
    /// last thing it does for that session. The next call opens a new session, which waits its turn
    /// behind that request and is answered as busy when its turn does not come in time.
    /// A read (GET) that times out keeps the session: nothing queued behind it can act, and ending
    /// the session would only put the next session open behind the same slow read (seen on the
    /// phone: every look in WeChat opened a session that queued behind the read before it). An
    /// action or a session open that times out ends the session, so nothing runs late.
    private func abandon(_ method: String, _ path: String, endSession: Bool = true) {
        let stalled: (path: String, since: Double) = ("\(method) \(Self.short(path))", now())
        if stall.update({ s -> Bool in if s == nil { s = stalled; return true }; return false }) { watch(stalled) }
        guard endSession, let id = state.value.session, path.hasPrefix("/session/\(id)") else { return }
        actionsGivenUp.update { $0 += 1 }
        forgetSession()
        Task { [transport, url] in
            _ = try? await withDeadline(2.5, "ending the session") {
                try await transport.send(method: "DELETE", url: URL(string: url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/session/\(id)")!, body: nil, timeout: 2)
            }
        }
    }

    /// The watchdog for one stall: after `wedgedAfter`, when the same request is still unanswered, a
    /// cheap queued probe (3 s) tells whether the queue moves at all; when it does not, the runner is
    /// wedged and restarted. A runner that is through by then has cleared the stall on its own.
    private func watch(_ stalled: (path: String, since: Double)) {
        Task { [weak self] in
            guard let wedgedAfter = self?.wedgedAfter else { return }
            try? await Task.sleep(nanoseconds: UInt64(max(0, wedgedAfter) * 1_000_000_000))
            guard let self, let s = self.stall.value, s.since == stalled.since else { return }
            // Poki's own process says in its status what its queue is serving (WDA's status does not):
            // a request within the time testmanagerd itself gives one is busy, not wedged, and a
            // restart would bring nothing back (ESP-464: a chat app that did not answer for 38 s). It
            // is watched again. A status that says nothing of it (WDA's) leads to the probe of the queue
            // as before; one that does not answer at all is a runner gone or hung whole, restarted with
            // no second wait, so a dead runner is restarted no later than before.
            let status = try? await self.raw("GET", "/status", timeout: 3, countsAsMiss: false)
            if let busy = status?["busy"]?["seconds"]?.double, busy < self.busyLimit {
                if self.stall.value?.since == stalled.since { self.watch(stalled) }
                return
            }
            guard self.stall.value?.since == stalled.since else { return }
            if status != nil, (try? await self.raw("GET", "/wda/activeAppInfo", timeout: 3, countsAsMiss: false)) != nil { return }
            guard let still = self.stall.value, still.since == stalled.since else { return }
            let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
            self.lastRestart.value = "the runner wedged on \(still.path) (unanswered for \(Int((now() - still.since).rounded())) s), so it was restarted at \(f.string(from: Date()))"
            self.forgetRunner()
            self.onUnhealthy?()
        }
    }

    private func miss(timedOut: Bool = false) {
        let misses = state.update { s -> Int in s.misses += 1; return s.misses }
        guard misses == unhealthyAfter else { return }
        if !timedOut { onUnhealthy?(); return }
        // Slow, not refused: ask whether it is still there before giving up on it. One probe at a time;
        // it runs apart from the calls, which have already answered with what they had.
        guard probing.update({ p -> Bool in defer { p = true }; return !p }) else { return }
        Task { [weak self, transport, url, probeTimeout] in
            let alive = (try? await withDeadline(probeTimeout + 0.5, "the runner's status") {
                try await transport.send(method: "GET", url: url.appendingPathComponent("status"), body: nil, timeout: probeTimeout)
            }).map { (200..<300).contains($0.status) } ?? false
            guard let self else { return }
            self.probing.value = false
            if alive { self.state.update { $0.misses = 0 } } else { self.onUnhealthy?() }
        }
    }

    func forgetSession() { state.update { $0.session = nil } }
    /// The runner was restarted: its settings are the defaults again.
    func forgetRunner() { forgetSession(); settingsApplied.value = false; limits.value = .full; stall.value = nil }

    /// Whether the runner is through with the request this side gave up on: a cheap queued request
    /// (opening the session, or the active app) answered within `timeout` means the queue has
    /// drained past it. Nothing is sent to a runner that is still busy.
    func waitUntilFree(timeout: Double) async -> Bool {
        guard busyWith != nil else { return true }
        let t = max(0.3, timeout)
        if hasSession {
            _ = try? await call("GET", "/wda/activeAppInfo", timeout: t, countsAsMiss: false)
        } else {
            _ = try? await session(timeout: t)
        }
        return busyWith == nil
    }

    /// Direct in-process request helper that preserves `Runner`'s deadline, stall, watchdog and
    /// cancellation semantics without JSON/XML/Base64 encoding.
    func runDirect<T: Sendable>(
        method: String,
        path: String,
        timeout: Double,
        countsAsMiss: Bool = true,
        work: @escaping @Sendable (DirectAutomationTransport) async throws -> T
    ) async throws -> T? {
        guard let direct = transport as? DirectAutomationTransport else { return nil }
        let queued = !Self.standalone.contains("\(method) \(path)")
        let busyBefore = queued ? busyWith : nil
        if queued { waitingOn.update { $0 += 1 } }
        defer {
            if queued {
                let drained: Bool = waitingOn.update { n in
                    n -= 1
                    return n == 0
                }
                if drained { wakeSettleWaiters() }
            }
        }
        func busyNote() -> String { busyBefore.map { "; the runner is still finishing an earlier \($0)" } ?? "" }
        do {
            let value = try await withDeadline(timeout + 0.5, "the runner's answer to \(method) \(path)") {
                guard !PhoneOperationCancellation.stopped else {
                    throw RunnerError(message: "The user cancelled the task. This request was not sent.", delivery: .notSent)
                }
                return try await work(direct)
            }
            state.update { $0.misses = 0 }
            if queued, !direct.holdsARequest { stall.value = nil }
            return value
        } catch let error as RunnerError {
            state.update { $0.misses = 0 }
            if queued, !direct.holdsARequest { stall.value = nil }
            throw error
        } catch TransportError.refused {
            stall.value = nil
            miss()
            throw RunnerError(message: "the runner is not running (connection refused at \(url.absoluteString)); it is being restarted: call look again in about 10 s", delivery: .notSent, silent: true)
        } catch let error as DeadlineExceeded {
            if countsAsMiss { miss(timedOut: true) }
            if queued { abandon(method, path, endSession: method != "GET") }
            throw RunnerError(message: error.description + busyNote(), delivery: .unknown, silent: true)
        } catch TransportError.timedOut {
            if countsAsMiss { miss(timedOut: true) }
            if queued { abandon(method, path, endSession: method != "GET") }
            throw RunnerError(message: "the runner did not answer \(method) \(path) within \(DeadlineExceeded.format(timeout))" + busyNote(), delivery: .unknown, silent: true)
        } catch is CancellationError {
            if queued { abandon(method, path, endSession: method != "GET") }
            throw CancellationError()
        } catch {
            miss()
            throw RunnerError(message: "the runner did not answer \(method) \(path): \(error)", delivery: .unknown, silent: true)
        }
    }

    /// After a cancelled call: true once the runner is through with what that call had sent (its
    /// request has given up and the queue has drained past it), false if not within `timeout`.
    func settle(timeout: Double) async -> Bool {
        let until = now() + timeout
        while waitingOn.value > 0 {
            let left = until - now()
            guard left > 0, !Task.isCancelled else { break }
            let waiter: SettleWaiter = settleState.update { state in
                state.nextID &+= 1
                return SettleWaiter(id: state.nextID)
            }
            let timer = Task { [weak self, waiter] in
                let ns = UInt64(max(0, left) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: ns)
                self?.cancelSettleWaiter(waiter)
            }
            await withTaskCancellationHandler {
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    var resumeNow = false
                    settleState.update { state in
                        if waiter.resolved || self.waitingOn.value == 0 {
                            waiter.resolved = true
                            resumeNow = true
                        } else {
                            waiter.continuation = c
                            state.waiters.append(waiter)
                        }
                    }
                    if resumeNow { c.resume() }
                }
            } onCancel: {
                self.cancelSettleWaiter(waiter)
            }
            timer.cancel()
        }
        return await waitUntilFree(timeout: max(0, until - now()))
    }

    private let opening = LockedBox<Task<String, Error>?>(nil)

    /// The session, opened once when there is none. Concurrent callers share one open, and each waits
    /// at most its own `timeout` (and 8 s): a slow open never holds a call past its deadline, and the
    /// open goes on for the next caller.
    func session(timeout: Double = 8) async throws -> String {
        if let id = state.value.session { return id }
        let task = opening.update { current -> Task<String, Error> in
            if let current { return current }
            let made = Task { [self] () throws -> String in
                defer { opening.value = nil }
                let value = try await raw("POST", "/session", ["capabilities": ["alwaysMatch": .object([:])]], timeout: 8)
                guard let id = value["sessionId"]?.string ?? value["capabilities"]?["sessionId"]?.string else {
                    throw RunnerError(message: "the runner opened no session", delivery: .notSent)
                }
                // Best effort: a runner that refuses the settings still works, only slower.
                if (try? await raw("POST", "/session/\(id)/appium/settings", ["settings": Self.sessionSettings(deadline: accessibilityDeadline, limits: limits.value)], timeout: 2, countsAsMiss: false)) != nil {
                    settingsApplied.value = true
                }
                state.update { $0.session = id }
                return id
            }
            current = made
            return made
        }
        do {
            return try await withDeadline(max(0.2, min(8, timeout)), "opening a session with the runner") { try await task.value }
        } catch let error as DeadlineExceeded {
            throw RunnerError(message: error.description + (busyWith.map { "; the runner is still finishing an earlier \($0)" } ?? ""), delivery: .notSent, silent: true)
        }
    }

    /// A request inside the session, made again once on a new session when WDA no longer knows it.
    public func call(_ method: String, _ path: String, _ body: JSON? = nil, timeout: Double = 4, countsAsMiss: Bool = true) async throws -> JSON {
        try await callInSession(method, path, body, timeout: timeout, countsAsMiss: countsAsMiss)
    }

    private func callInSession(_ method: String, _ path: String, _ body: JSON?, timeout: Double, countsAsMiss: Bool,
                               sendsInput: Bool = false) async throws -> JSON {
        let id = try await session(timeout: timeout)
        do {
            return try await request(method, "/session/\(id)\(path)", body, timeout: timeout, countsAsMiss: countsAsMiss, sendsInput: sendsInput)
        } catch let error as RunnerError where error.code == "invalid session id" || error.message.lowercased().contains("invalid session id") || (error.status == 404 && error.code == nil) {
            state.update { if $0.session == id { $0.session = nil } }
            if sendsInput && Self.fastVoiceDirect { throw error }
            return try await request(method, "/session/\(try await session(timeout: timeout))\(path)", body, timeout: timeout, countsAsMiss: countsAsMiss, sendsInput: sendsInput)
        }
    }

    static func short(_ path: String) -> String {
        let end = path.firstIndex(of: "?") ?? path.endIndex
        let slice = path[..<end]
        if slice.hasPrefix("/session/") {
            let afterPrefix = slice.index(slice.startIndex, offsetBy: 9)
            if let nextSlash = slice[afterPrefix...].firstIndex(of: "/") {
                return String(slice[nextSlash...])
            }
            return ""
        }
        return String(slice)
    }
}
