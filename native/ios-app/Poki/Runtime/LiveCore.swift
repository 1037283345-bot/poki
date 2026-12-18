import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import PokiCore
import UniformTypeIdentifiers

/// PokiCore, linked: the on-phone MCP server behind the relay. This maps its events onto the shell's,
/// and answers its host questions (signing key, connector hashes, JPEG encoding, the runner's state).
final class LiveCore: CoreSession {
    private let host: AppCoreHost
    private let core: PokiCore
    let events: AsyncStream<ShellEvent>
    private let continuation: AsyncStream<ShellEvent>.Continuation
    private var pump: Task<Void, Never>?

    init(host: AppCoreHost, transport: HTTPTransport, storage: PokiStorage = .live) {
        self.host = host
        var config = CoreConfig()
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        config.relayAppVersion = "\(version) (\(build))"
        // Signing tools may rename the app; its own id is Poki too.
        if let own = Bundle.main.bundleIdentifier { config.ownApps.append(own) }
        // Read at each step, from the saved choice the Approvals page shows: Never Ask lets optional
        // steps go; payments, deletions and guarded apps still wait.
        config.approvalMode = { ApprovalClassifier.mode(in: storage) }
        // Agents › Computers: a computer the owner turned off, or has not answered yet, is refused.
        config.computerAccess = { ComputerAccess.decision($0.id) }
        // Read at each run, from Settings › Models › Fast Decisions: nil until a model is picked, and
        // a routine then stops where the screen differs, as it always did.
        config.decider = { QuickFixes.decider }
        // Apps by name, from the apps Poki knows and the phone's own app list; the two speed-ups read
        // their Testing Options switch.
        config.resolveApp = { KnownApps.launchID($0) }
        config.resolveInstalledApp = { KnownApps.installedLaunchID($0, isInstalled: Self.isInstalledOnPhone) }
        config.appNames = { SpeedOptions.appNames }
        config.quickRead = { SpeedOptions.quickRead }
        config.topSafeArea = { ActivityController.currentTopSafeAreaGeometry() }
        config.screenHistory = HistoryStore.agentSource
        core = PokiCore(config: config, host: host, transport: transport)
        (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(64))
        let continuation = self.continuation
        pump = Task { [core] in
            for await event in core.events {
                if case .toolStarted(let activity) = event, let intent = activity.intent {
                    continuation.yield(.stepIntent(session: activity.session, intent: intent))
                }
                continuation.yield(Self.map(event))
            }
        }
        core.onSession { signal in continuation.yield(.session(signal)) }
    }

    /// 0.3.1's Ask Before Sensitive Steps switch, which `ApprovalChoice.resolve` still reads.
    static let askKey = "approvals.ask"

    private static func isInstalledOnPhone(_ id: String) -> Bool {
        if KnownApps.isInstalledOnPhone(id) { return true }
        if Thread.isMainThread {
            return MainActor.assumeIsolated { AppIconStore.installedOnPhone(id) == true }
        }
        return AppIconStore.cachedInstalledOnPhone(id) == true
    }

    deinit { pump?.cancel() }

    func start(relay: RelayAddress) { core.start(relay: relay) }
    /// A computer's connection over USB or Wi-Fi (LocalListener): PokiCore proves both sides and
    /// answers its requests as it answers the relay's (issue #609).
    func serveLocal(_ connection: WebSocketConnection, transport: LocalTransport, computers: LocalComputers) async {
        await core.serveLocal(connection, transport: transport, host: computers)
    }
    func stop() { core.stop(); continuation.yield(.relay(.off)) }
    func resolveApproval(id: String, approved: Bool) { core.resolveApproval(id: id, approved: approved) }
    var hasPendingDecision: Bool { core.pendingApproval != nil || core.handoff != nil }
    var hasActiveDecision: Bool { core.hasActiveDecision }
    /// The person finished a handed-off screen (Done on the Live Activity): PokiCore lets inputs through again.
    func handoffDone(id: String) { core.handoffDone(id: id) }
    func clearTap(on text: String, inApp bundleID: String?, named name: String?, waiting seconds: Double) async -> TapClearance {
        await core.clearTap(on: text, inApp: bundleID, named: name, waiting: seconds)
    }
    func clearConnectorStep(connector: String, summary: String, always: Bool, waiting seconds: Double) async -> TapClearance {
        await core.clearConnectorStep(connector: connector, summary: summary, always: always, waiting: seconds)
    }
    func accessChanged() { core.accessChanged() }
    /// The app's own MCP tools (ask_poki), after look, do and status.
    func setHostTools(_ tools: [HostTool]) { core.setHostTools(tools) }
    func saveTaskMemories(_ writes: [TaskMemoryWrite], conversation: String, task: String) -> [Int] {
        core.saveTaskMemories(writes, conversation: conversation, task: task)
    }
    func tool(_ name: String, arguments: String) async -> ToolResult { await core.tool(name, arguments: arguments) }
    func discardVoiceOrigin(startedAt: TimeInterval) { core.discardVoiceOrigin(startedAt: startedAt) }
    func fastVoiceTool(_ name: String, arguments: String) async -> ToolResult { await core.fastVoiceTool(name, arguments: arguments) }
    /// `look`, `do` or `status` for the chat's model loop inside the app.
    /// `conversation`: the chat a `skills` call comes from, kept with a note as where it was heard.
    func callTool(_ name: String, arguments: String, localSession: String? = nil, expectedApps: Set<String>? = nil, conversation: String? = nil, localTask: String? = nil, offeredMemoryIDs: Set<String> = [], onActionSucceeded: PokiCore.ActionSucceeded? = nil) async -> PokiCore.ToolAnswer {
        await core.callTool(name, arguments: arguments, localSession: localSession, expectedApps: expectedApps, conversation: conversation, localTask: localTask, offeredMemoryIDs: offeredMemoryIDs, onActionSucceeded: onActionSucceeded)
    }
    func settle(timeout: Double) async -> Bool { await core.settle(timeout: timeout) }
    func itemPictures(_ requests: [String: ItemPictureRequest], localTask: String) async -> [ItemPictures] {
        await core.itemPictures(requests, localTask: localTask)
    }
    func bindCompanionTarget() async -> Bool { await core.bindCompanionTarget() }
    func prepareWorkspace(session: String) async -> Bool { await core.prepareWorkspace(session: session) }
    func discardWorkspace(session: String) async { await core.discardWorkspace(session: session) }
    func clearWorkspacePaneForSetup(session: String) async -> Bool {
        await core.clearWorkspacePaneForSetup(session: session)
    }
    func workspaceLauncherStep(session: String, request: JSON) async throws -> JSON {
        try await core.workspaceLauncherStep(session: session, request: request)
    }
    /// Ends the task: the phone goes back to the app it began in (or, `switching: false`, stays). The
    /// line says what happened.
    func finishTask(switching: Bool = true, localSession: String? = nil, ifNoLocalWorkspace: Bool = false, localTask: String? = nil) async -> String? {
        await core.finishTask(switching: switching, localSession: localSession, ifNoLocalWorkspace: ifNoLocalWorkspace, localTask: localTask)
    }
    func bringBackTargetApp(why: String, shouldRun: (@Sendable () async -> Bool)? = nil) async -> String? {
        await core.bringBackTargetApp(why: why, shouldRun: shouldRun)
    }
    func clearTaskScreenshots(localTask: String) {
        core.clearTaskScreenshots(localTask: localTask)
    }
    func finishTask(session: String) async -> String? { await core.finishTask(session: session) }

    private static func map(_ event: CoreEvent) -> ShellEvent {
        switch event {
        case .relay(.connecting): return .relay(.connecting)
        case .relay(.ready): return .relay(.ready)
        case .relay(.offline(let why)): return .relay(.offline(why))
        case .toolStarted(let activity): return .toolStarted(name: activity.name, summary: activity.summary, session: activity.session)
        case .toolFinished(let activity, let outcome, let facts):
            let delivery: String
            switch outcome { case .done(let text): delivery = text; case .failed(let text): delivery = "failed: \(text)" }
            return .toolFinished(summary: activity.summary, delivery: delivery, app: facts.app, thumbnail: facts.thumbnail, error: facts.error, session: activity.session)
        case .approvalRequested(let approval):
            return .approvalRequested(PendingApproval(id: approval.id, app: approval.app, summary: approval.summary, reason: approval.reason, expires: approval.expires, stopsWhenOff: approval.stopsWhenOff,
                                                      session: approval.session, intent: approval.intent, sourceSession: approval.sourceSession))
        case .approvalEnded(let id, let approved): return .approvalEnded(id: id, approved: approved)
        case .handoffRequested(let id, let kind, let text, let app): return .handoffRequested(id: id, kind: kind, text: text, app: app)
        case .handoffEnded(let id, let how): return .handoffEnded(id: id, how: how)
        case .sessionNote(let session, let text): return .sessionNote(session: session, text: text)
        }
    }
}

/// The relay key PokiCore signs with: the app's Ed25519 key from the keychain.
struct DeviceKey: RelayKey {
    let key: Curve25519.Signing.PrivateKey
    var publicKey: Data { key.publicKey.rawRepresentation }
    func sign(_ message: Data) throws -> Data { try key.signature(for: message) }
}

/// PokiCore's host. PokiCore holds it weakly, so AppModel keeps it. Thread-safe: PokiCore calls it from
/// its own tasks.
final class AppCoreHost: CoreHost, @unchecked Sendable {
    private let lock = NSLock()
    private var key: Curve25519.Signing.PrivateKey?
    private var hashes: [String] = []
    private var runner: RunnerState = .starting("not started")
    private var restart: (@Sendable () -> Void)?
    private var paused = false
    private var wake: (@Sendable () -> Void)?
    private var warm: (@Sendable () -> Void)?
    private var taskReturning: (@Sendable (String) async -> Void)?
    private var taskFinished: (@Sendable (String) async -> Void)?
    private var retry: (@Sendable () -> Void)?
    private var autoUnlock: (@Sendable (Double) async -> AutoUnlockOutcome)?
    private var fastVoiceAutoUnlock: (@Sendable (Double) async -> AutoUnlockOutcome)?
    private var automationEpoch = PhoneOperationCancellation()

    var automationCancellation: PhoneOperationCancellation? { lock.withLock { automationEpoch } }
    func invalidateAutomation() {
        lock.withLock {
            automationEpoch.cancel()
            automationEpoch = PhoneOperationCancellation()
        }
    }

    func update(key: Curve25519.Signing.PrivateKey?, hashes: [String]) { lock.withLock { self.key = key; self.hashes = hashes } }
    func update(runner: RunnerState) { lock.withLock { self.runner = runner } }
    /// Status queries must not wake or retry automation.
    var currentRunner: RunnerState { lock.withLock { runner } }
    func onRestart(_ action: @escaping @Sendable () -> Void) { lock.withLock { restart = action } }
    func onWake(_ action: @escaping @Sendable () -> Void) { lock.withLock { wake = action } }
    func onWarmUp(_ action: @escaping @Sendable () -> Void) { lock.withLock { warm = action } }
    func onExternalTaskReturning(_ action: @escaping @Sendable (String) async -> Void) {
        lock.withLock { taskReturning = action }
    }
    func externalTaskReturning(session: String) async {
        let action = lock.withLock { taskReturning }
        await action?(session)
    }
    func onExternalTaskFinished(_ action: @escaping @Sendable (String) async -> Void) {
        lock.withLock { taskFinished = action }
    }
    func externalTaskFinished(session: String) async {
        let action = lock.withLock { taskFinished }
        await action?(session)
    }

    func onAutoUnlock(_ action: @escaping @Sendable (Double) async -> AutoUnlockOutcome) { lock.withLock { autoUnlock = action } }
    func onFastVoiceAutoUnlock(_ action: @escaping @Sendable (Double) async -> AutoUnlockOutcome) { lock.withLock { fastVoiceAutoUnlock = action } }
    func unlockForLocalTask(timeout: Double) async -> AutoUnlockOutcome {
        guard !PhoneOperationCancellation.stopped else { return .failed }
        guard let unlock = lock.withLock({ autoUnlock }) else {
            await MainActor.run { AppLog.shared.add("auto-unlock", "request skipped: no handler registered") }
            return .skipped
        }
        return await unlock(timeout)
    }
    func unlockForFastVoice(timeout: Double) async -> AutoUnlockOutcome {
        guard !PhoneOperationCancellation.stopped else { return .failed }
        guard let unlock = lock.withLock({ fastVoiceAutoUnlock }) else {
            await MainActor.run { AppLog.shared.add("auto-unlock", "fast voice request skipped: no handler registered") }
            return .skipped
        }
        return await unlock(timeout)
    }
    /// A tool call found automation failed or not open yet: the app may try again (the in-process session, ESP-152).
    func onRetry(_ action: @escaping @Sendable () -> Void) { lock.withLock { retry = action } }
    /// A connection prepares dependencies without requesting phone automation.
    func warmUp() {
        lock.withLock { warm }?()
    }
    /// The runner was stopped while idle (or by the owner): the next tool call starts it again.
    func setPaused(_ value: Bool) { lock.withLock { paused = value } }

    func signingKey() throws -> RelayKey {
        guard let key = lock.withLock({ self.key }) else { throw NSError(domain: "Poki", code: 1, userInfo: [NSLocalizedDescriptionKey: "no relay key in the keychain"]) }
        return DeviceKey(key: key)
    }
    func accessHashes() -> [String] { lock.withLock { hashes } }
    private var consent: (@Sendable (String, String, String) async -> Bool)?
    /// The owner's OK for a client outside the relay's known list (AppModel.askToConnect).
    func onConsent(_ action: @escaping @Sendable (String, String, String) async -> Bool) { lock.withLock { consent = action } }
    func approveConnection(client: String, callback: String, connector: String) async -> Bool {
        guard let ask = lock.withLock({ consent }) else { return false }
        return await ask(client, callback, connector)
    }
    /// PokiCore asks as each device tool begins. A paused runner is started here, so the call answers
    /// "starting" and the next one finds it running. A failed session is opened again for this call,
    /// which waits for it: the call that heard the failure has already ended without asking.
    func runnerState() -> RunnerState {
        let (state, then) = lock.withLock { () -> (RunnerState, (@Sendable () -> Void)?) in
            guard !PhoneOperationCancellation.stopped else { return (runner, nil) }
            guard paused else {
                // Failed, or still starting: the app is asked to (re)open its session. Opening is
                // idempotent and the app ignores the ask while an open is under way, so a call that
                // waits on "starting" can never wait on an open nobody started. After the ask the app
                // sets the state again, so a failure it does not retry (a missed passcode) still
                // reaches the call.
                if case .failed = runner, retry != nil {
                    runner = .starting("opening a new automation session after the last one failed; it takes a few seconds")
                    return (runner, retry)
                }
                if case .starting = runner { return (runner, retry) }
                return (runner, nil)
            }
            paused = false
            runner = .starting("starting again after being idle; it takes a few seconds")
            return (runner, self.wake)
        }
        then?()
        return state
    }
    func restartRunner() {
        let action = lock.withLock { () -> (@Sendable () -> Void)? in
            guard !PhoneOperationCancellation.stopped else { return nil }
            let action = paused ? wake : restart
            paused = false
            return action
        }
        action?()
    }

    private var lastEncoded: (png: Data, width: Int, quality: Double, thumbWidth: Int, thumbQuality: Double, pair: EncodedPicturePair)?
    private var lastSingleEncoded: (png: Data, width: Int, quality: Double, jpeg: Data)?

    func jpeg(fromPNG png: Data, width: Int, quality: Double) throws -> Data {
        if let cached = lock.withLock({ () -> Data? in
            if let c = lastSingleEncoded, c.width == width, c.quality == quality, c.png == png {
                return c.jpeg
            }
            if let p = lastEncoded, p.width == width, p.quality == quality, p.png == png {
                return p.pair.jpeg
            }
            return nil
        }) {
            return cached
        }
        guard png.count >= 16,
              let source = CGImageSourceCreateWithData(png as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: Self.maxSide(source, width: width)] as CFDictionary) else {
            throw NSError(domain: "Poki", code: 2, userInfo: [NSLocalizedDescriptionKey: "the screenshot is not an image"])
        }
        let encoded = try Self.encodeJPEG(image, quality: quality)
        lock.withLock {
            lastSingleEncoded = (png, width, quality, encoded)
        }
        return encoded
    }

    func jpegPair(fromPNG png: Data, width: Int, quality: Double, thumbnailWidth: Int, thumbnailQuality: Double) throws -> EncodedPicturePair {
        if let cached = lock.withLock({ () -> EncodedPicturePair? in
            guard let c = lastEncoded, c.width == width, c.quality == quality,
                  c.thumbWidth == thumbnailWidth, c.thumbQuality == thumbnailQuality,
                  c.png == png else { return nil }
            return c.pair
        }) {
            return cached
        }
        guard png.count >= 16,
              let source = CGImageSourceCreateWithData(png as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let mainImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: Self.maxSide(source, width: width)] as CFDictionary) else {
            throw NSError(domain: "Poki", code: 2, userInfo: [NSLocalizedDescriptionKey: "the screenshot is not an image"])
        }
        let mainJPEG = try Self.encodeJPEG(mainImage, quality: quality)
        let thumbJPEG: Data?
        if let smallImage = Self.downscale(mainImage, width: thumbnailWidth) {
            thumbJPEG = try? Self.encodeJPEG(smallImage, quality: thumbnailQuality)
        } else {
            thumbJPEG = try? jpeg(fromPNG: png, width: thumbnailWidth, quality: thumbnailQuality)
        }
        let pair = EncodedPicturePair(jpeg: mainJPEG, thumbnail: thumbJPEG)
        lock.withLock {
            lastEncoded = (png, width, quality, thumbnailWidth, thumbnailQuality, pair)
        }
        return pair
    }

    private static func encodeJPEG(_ image: CGImage, quality: Double) throws -> Data {
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { throw NSError(domain: "Poki", code: 3) }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw NSError(domain: "Poki", code: 4) }
        return out as Data
    }

    private static func downscale(_ image: CGImage, width: Int) -> CGImage? {
        let srcW = image.width, srcH = image.height
        guard srcW > 0, srcH > 0, width > 0 else { return nil }
        let dstW = min(srcW, width)
        let dstH = max(1, Int((Double(srcH) * Double(dstW) / Double(srcW)).rounded()))
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: dstW, height: dstH, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            return nil
        }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
        return ctx.makeImage()
    }

    /// The thumbnail size limit is the longer side; a portrait screenshot `width` wide has a longer
    /// height, so the limit is the height that width gives.
    private static func maxSide(_ source: CGImageSource, width: Int) -> Int {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Double, let h = props[kCGImagePropertyPixelHeight] as? Double, w > 0 else { return width }
        return Int((Double(width) * max(w, h) / w).rounded())
    }
}

extension RunnerStatus {
    /// The launcher's state as PokiCore's RunnerState.
    var coreState: RunnerState {
        switch state {
        case "running": return .running
        case "failed": return .failed(detail ?? "the runner stopped", fix: fix)
        default: return .starting(title)
        }
    }
}
