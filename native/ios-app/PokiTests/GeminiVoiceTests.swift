import AVFoundation
import Foundation
import Network
import os
import PokiCore
import Speech
import SwiftUI
import UIKit
import XCTest
@testable import Poki

final class LocalWebSocketServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var active: NWConnection?
    private var receivedFrames: [[String: Any]] = []
    private var onClientFrame: (@Sendable ([String: Any], LocalWebSocketServer) -> Void)?

    var port: UInt16 { listener.port?.rawValue ?? 0 }
    var received: [[String: Any]] { lock.withLock { receivedFrames } }
    /// The handshake request's headers, names lowercased.
    var headers: [String: String] { handshake.withLock { $0 } }
    var connectionCount: Int { lock.withLock { acceptedConnections } }
    private var acceptedConnections = 0
    private let handshake: OSAllocatedUnfairLock<[String: String]>

    init(onClientFrame: (@Sendable ([String: Any], LocalWebSocketServer) -> Void)? = nil) throws {
        self.onClientFrame = onClientFrame
        let queue = DispatchQueue(label: "poki-test-websocket")
        let handshake = OSAllocatedUnfairLock<[String: String]>(initialState: [:])
        self.queue = queue
        self.handshake = handshake
        let parameters = NWParameters.tcp
        let websocket = NWProtocolWebSocket.Options()
        websocket.autoReplyPing = true
        websocket.setClientRequestHandler(queue) { _, headers in
            handshake.withLock { seen in headers.forEach { seen[$0.name.lowercased()] = $0.value } }
            return NWProtocolWebSocket.Response(status: .accept, subprotocol: nil)
        }
        parameters.defaultProtocolStack.applicationProtocols.insert(websocket, at: 0)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success else { throw URLError(.cannotConnectToHost) }
    }

    deinit {
        stop()
    }

    func stop() {
        listener.cancel()
        lock.withLock {
            active?.cancel()
            active = nil
        }
    }

    func send(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "text", metadata: [metadata])
        let connection = lock.withLock { active }
        connection?.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
    }

    func close(code: NWProtocolWebSocket.CloseCode, reason: String) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
        metadata.closeCode = code
        let context = NWConnection.ContentContext(identifier: "close", metadata: [metadata])
        let connection = lock.withLock { active }
        connection?.send(content: Data(reason.utf8), contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
    }

    func dropConnection() {
        lock.withLock {
            active?.forceCancel()
            active = nil
        }
    }

    private func accept(_ connection: NWConnection) {
        lock.withLock {
            acceptedConnections += 1
            active = connection
        }
        connection.start(queue: queue)
        receiveNext(connection)
    }

    private func receiveNext(_ connection: NWConnection) {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data, !data.isEmpty,
               let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                let callback = self.lock.withLock { () -> (@Sendable ([String: Any], LocalWebSocketServer) -> Void)? in
                    self.receivedFrames.append(json)
                    return self.onClientFrame
                }
                callback?(json, self)
            }
            if error == nil {
                self.receiveNext(connection)
            }
        }
    }
}

private final class LocalHTTPRedirectServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "poki-test-redirect")
    private let lock = NSLock()
    private let location: String?
    private var requestsSeen: [String] = []

    var port: UInt16 { listener.port?.rawValue ?? 0 }
    var requests: [String] { lock.withLock { requestsSeen } }

    init(redirectTo location: String?) throws {
        self.location = location
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] connection in self?.handle(connection) }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success else { throw URLError(.cannotConnectToHost) }
    }

    deinit { stop() }

    func stop() { listener.cancel() }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self else { return }
            if let data, let text = String(data: data, encoding: .utf8) {
                self.lock.withLock { self.requestsSeen.append(text) }
            }
            let response: String
            if let location = self.location {
                response = "HTTP/1.1 302 Found\r\nLocation: \(location)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            } else {
                response = "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            }
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }
}

@MainActor
private final class LoopbackSocketAdapter: VoiceSocketAdapter {
    let url: URL

    init(port: UInt16) {
        self.url = URL(string: "ws://127.0.0.1:\(port)/realtime")!
    }

    func makeRequest(secret: String) throws -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
        return request
    }

    func handshake(send: (String) async throws -> Void,
                   receive: () async throws -> [String: Any]) async throws {
        try await send(#"{"hello":true}"#)
        while true {
            let reply = try await receive()
            if reply["ready"] as? Bool == true { return }
        }
    }

    func encodeMicrophonePCM(_ pcm16LE: Data) -> [String: Any]? {
        ["mic": pcm16LE.base64EncodedString()]
    }

    func translateClientEvent(_ event: [String: Any], controls: VoiceSocketControls) -> [[String: Any]] {
        if event["type"] as? String == "output_audio_buffer.clear" {
            controls.clearPlayback()
            return []
        }
        return [event]
    }

    func translateServerMessage(_ message: [String: Any], controls: VoiceSocketControls) {
        if let audio = message["pcm"] as? String, let data = Data(base64Encoded: audio) {
            controls.playPCM16LE(data)
        }
        if message["clear"] as? Bool == true {
            controls.clearPlayback()
        }
        if let forwarded = message["event"] as? [String: Any] {
            controls.emitEvent(forwarded)
        }
    }

    func mapConnectionError(_ error: Error, httpStatus: Int, closeCode: Int, closeReason: String, secret: String?) -> Error {
        error
    }
}

/// Drives VoiceModel through a real VoiceSocketAdapter and VoiceSocketPlaybackQueue without hardware I/O.
private final class AdapterHarnessConnection: VoiceConnection, @unchecked Sendable {
    let adapter: VoiceSocketAdapter
    let onEvent: @MainActor ([String: Any]) -> Void
    let onClosed: @MainActor (String) -> Void

    @MainActor private(set) var setupFrame: [String: Any]?
    @MainActor private(set) var wireFrames: [[String: Any]] = []
    @MainActor private(set) var playedChunks: [Data] = []
    @MainActor private(set) var clearCount = 0
    @MainActor private(set) var playback = VoiceSocketPlaybackQueue()
    @MainActor private var activeGenerations: [Int] = []
    @MainActor private(set) var closed = false

    var maxDataChannelMessageBytes: Int? { VoiceSocketLink.defaultMaxMessageBytes }
    var screenImageBase64Limit: Int { VoiceSocketLink.defaultMaxMessageBytes - 4_000 }

    @MainActor
    init(adapter: VoiceSocketAdapter,
         onEvent: @escaping @MainActor ([String: Any]) -> Void,
         onClosed: @escaping @MainActor (String) -> Void) {
        self.adapter = adapter
        self.onEvent = onEvent
        self.onClosed = onClosed
    }

    @MainActor
    func connect(secret: String, base _: URL? = nil, microphone: Bool, direct: Bool) async throws {
        _ = try adapter.makeRequest(secret: secret)
        var answered = false
        try await adapter.handshake(
            send: { [weak self] frame in
                if let data = frame.data(using: .utf8) {
                    self?.setupFrame = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                }
            },
            receive: {
                guard !answered else { return [:] }
                answered = true
                return ["setupComplete": [String: Any]()]
            }
        )
        onEvent(["type": "session.created"])
    }

    @discardableResult
    func send(_ event: [String: Any]) -> Bool {
        MainActor.assumeIsolated {
            guard !closed else { return false }
            var deferred: [[String: Any]] = []
            var sendControls = controls
            sendControls.emitEventAfterSend = { deferred.append($0) }
            let frames = adapter.translateClientEvent(event, controls: sendControls)
            wireFrames.append(contentsOf: frames)
            if !deferred.isEmpty {
                let events = deferred
                Task { @MainActor [weak self] in
                    guard let self, !self.closed else { return }
                    for synthetic in events {
                        self.onEvent(synthetic)
                    }
                }
            }
            return true
        }
    }

    @MainActor
    func receiveServer(_ message: [String: Any]) {
        adapter.translateServerMessage(message, controls: controls)
    }

    @MainActor
    func finishNextAudioChunk() {
        guard !activeGenerations.isEmpty else { return }
        let generation = activeGenerations.removeFirst()
        if playback.complete(generation: generation) == .stopped {
            onEvent(["type": "output_audio_buffer.stopped"])
        }
    }

    @MainActor
    private var controls: VoiceSocketControls {
        VoiceSocketControls(
            playPCM16LE: { [weak self] data in
                guard let self else { return }
                self.playedChunks.append(data)
                let enqueued = self.playback.enqueue()
                self.activeGenerations.append(enqueued.generation)
                if enqueued.transition == .started {
                    self.onEvent(["type": "output_audio_buffer.started"])
                }
            },
            clearPlayback: { [weak self] in
                guard let self else { return }
                self.clearCount += 1
                _ = self.playback.clear()
                self.onEvent(["type": "output_audio_buffer.cleared"])
            },
            emitEvent: { [weak self] event in
                self?.onEvent(event)
            }
        )
    }

    func setRemoteVolume(_ value: Double) {}
    func diagnose(_ write: @escaping @MainActor (String) -> Void) {}
    func close() {
        MainActor.assumeIsolated {
            closed = true
            playback.invalidate()
        }
    }
}

/// Forwards to a real VoiceSocketLink while exposing the SocketOpeningAudio created on tap so tests
/// can inject deterministic 16 kHz PCM samples without touching hardware microphones.
private final class OpeningObservingSocketLink: VoiceConnection, @unchecked Sendable {
    let wrapped: VoiceSocketLink
    private let startRealAudio: Bool
    @MainActor private(set) var openingCapture: SocketOpeningAudio?
    @MainActor var onOpeningCaptureStarted: (@MainActor (SocketOpeningAudio) -> Void)?

    var maxDataChannelMessageBytes: Int? { wrapped.maxDataChannelMessageBytes }
    var screenImageBase64Limit: Int { wrapped.screenImageBase64Limit }

    init(wrapped: VoiceSocketLink, startRealAudio: Bool = false) {
        self.wrapped = wrapped
        self.startRealAudio = startRealAudio
    }

    @MainActor
    func startSocketOpeningCapture(session: Int) throws -> SocketOpeningAudio? {
        let capture: SocketOpeningAudio?
        if startRealAudio {
            capture = try wrapped.startSocketOpeningCapture(session: session)
        } else {
            let synthetic = SocketOpeningAudio(session: session, zeroInputRecoveryEnabled: false)
            wrapped.useSocketOpeningCapture(synthetic)
            capture = synthetic
        }
        openingCapture = capture
        if let capture { onOpeningCaptureStarted?(capture) }
        return capture
    }

    @MainActor
    func useSocketOpeningCapture(_ capture: SocketOpeningAudio?) {
        openingCapture = capture
        wrapped.useSocketOpeningCapture(capture)
    }

    @MainActor
    func ensureSocketOpeningCaptureRunning(_ capture: SocketOpeningAudio) -> Bool {
        wrapped.ensureSocketOpeningCaptureRunning(capture)
    }

    func connect(secret: String, base: URL?, microphone: Bool, direct: Bool) async throws {
        try await wrapped.connect(secret: secret, base: base, microphone: microphone, direct: direct)
    }

    @discardableResult
    func send(_ event: [String: Any]) -> Bool { wrapped.send(event) }
    func setRemoteVolume(_ value: Double) { wrapped.setRemoteVolume(value) }
    func hasRemoteSpeech() async -> Bool { await wrapped.hasRemoteSpeech() }
    func remoteSpeechSample() async -> RemoteSpeechSample { await wrapped.remoteSpeechSample() }
    @MainActor func releaseAudioCapture() { wrapped.releaseAudioCapture() }
    func diagnose(_ write: @escaping @MainActor (String) -> Void) { wrapped.diagnose(write) }
    func close() { wrapped.close() }
}

@MainActor
private final class SpySubscriptionVoice: SubscriptionVoice {
    private(set) var prepareCount = 0
    private(set) var startCount = 0

    func prepare(onEvent: @escaping (String, [String: Any]) -> Void,
                 onTool: @escaping (String, String) async -> PhoneAnswer) async throws {
        prepareCount += 1
    }

    func start(offer: String) async throws -> String {
        startCount += 1
        return "fixture-sdp-answer"
    }

    func stop() {}
}

@MainActor
private final class StubVoiceTaskExecutor: VoiceTaskExecuting {
    let handler: @MainActor (String, @escaping @MainActor (ToolCall) async -> PokiCore.ToolAnswer) async -> VoiceDelegationOutcome
    private(set) var cancelCount = 0
    private(set) var resetCount = 0

    init(handler: @escaping @MainActor (String, @escaping @MainActor (ToolCall) async -> PokiCore.ToolAnswer) async -> VoiceDelegationOutcome) {
        self.handler = handler
    }

    func run(
        goal: String,
        account _: VoiceAccount,
        storage _: PokiStorage,
        macTools _: MacForwardSessionSnapshot,
        performTool: @escaping @MainActor (ToolCall) async -> PokiCore.ToolAnswer
    ) async -> VoiceDelegationOutcome {
        await handler(goal, performTool)
    }

    func cancel() { cancelCount += 1 }
    func resetSession() { resetCount += 1 }
}

/// Routes a real VoiceLocalExecutor to a local CustomProvider fixture (FakeCompletions) while keeping
/// VoiceModel on the Gemini Live dual-layer path without adding test-only hooks to production code.
@MainActor
private final class LocalFixtureVoiceExecutor: VoiceTaskExecuting {
    private let executor: VoiceLocalExecutor
    private let customAccount: VoiceAccount

    init(maxTurns: Int = 12, customProviderID: UUID) {
        self.executor = VoiceLocalExecutor(maxTurns: maxTurns)
        self.customAccount = .custom(customProviderID)
    }

    func run(
        goal: String,
        account _: VoiceAccount,
        storage: PokiStorage,
        macTools: MacForwardSessionSnapshot,
        performTool: @escaping @MainActor (ToolCall) async -> PokiCore.ToolAnswer
    ) async -> VoiceDelegationOutcome {
        await executor.run(
            goal: goal,
            account: customAccount,
            storage: storage,
            macTools: macTools,
            performTool: performTool
        )
    }

    func cancel() { executor.cancel() }
    func resetSession() { executor.resetSession() }
}

@MainActor
final class GeminiVoiceTests: XCTestCase {
    private var isolated: IsolatedTestStorage!
    private var hostLocalization: HostLocalizationSnapshot!

    private var storage: PokiStorage { isolated.storage }

    override func setUp() async throws {
        isolated = try IsolatedTestStorage(prefix: "gemini-voice")
        hostLocalization = HostLocalizationSnapshot.capture()
        AppLocalization.shared.preference = "en"
    }

    override func tearDown() async throws {
        hostLocalization?.restore()
        hostLocalization?.assertUnchanged()
        try isolated?.tearDown()
    }

    private func makeLargeJPEG(minBytes: Int) -> Data {
        let size = CGSize(width: 480, height: 640)
        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { context in
            let cg = context.cgContext
            var state: UInt64 = 0x9E3779B97F4A7C15
            for y in stride(from: 0, to: Int(size.height), by: 8) {
                for x in stride(from: 0, to: Int(size.width), by: 8) {
                    state = state &* 6364136223846793005 &+ 1442695040888963407
                    let r = CGFloat((state >> 16) & 0xFF) / 255.0
                    let g = CGFloat((state >> 24) & 0xFF) / 255.0
                    let b = CGFloat((state >> 32) & 0xFF) / 255.0
                    cg.setFillColor(red: r, green: g, blue: b, alpha: 1.0)
                    cg.fill(CGRect(x: x, y: y, width: 8, height: 8))
                }
            }
        }
        let jpeg = image.jpegData(compressionQuality: 0.92) ?? Data()
        XCTAssertGreaterThanOrEqual(jpeg.count, minBytes, "fixture JPEG must exceed WebRTC 60k base64 cap")
        return jpeg
    }

    private func geminiTalk(
        time: FakeTime,
        thinkingLevel: GeminiLiveThinkingLevel = .minimal,
        localExecutor: (any VoiceTaskExecuting)? = nil,
        phoneTool: @escaping @MainActor (String, String, PhoneOperationCancellation?) async -> PhoneAnswer = { _, _, _ in ("", false, nil) },
        phoneToolResult: (@MainActor (String, String, PhoneOperationCancellation?) async -> VoicePhoneResult)? = nil
    ) async throws -> (VoiceModel, AdapterHarnessConnection) {
        try ModelKeys.save("test-gemini-placeholder", for: .gemini, storage: storage)
        VoiceDirect.set(.gemini, on: true, explicit: true, storage: storage)
        var activeLink: AdapterHarnessConnection!
        let voice = VoiceModel(
            clearTap: { _, _, _ in .clear },
            phoneTool: phoneTool,
            phoneToolResult: phoneToolResult,
            connection: { onEvent, onClosed in
                let adapter = GeminiVoiceAdapter(
                    model: ModelCatalog.voiceModelID(for: .gemini, storage: self.storage),
                    instructions: VoiceDirect.geminiInstructions(),
                    tools: VoiceDirect.geminiTools(),
                    voice: VoiceCatalog.voice(for: .gemini, in: self.storage),
                    thinkingLevel: thinkingLevel
                )
                let conn = AdapterHarnessConnection(adapter: adapter, onEvent: onEvent, onClosed: onClosed)
                activeLink = conn
                return conn
            },
            time: time.clock,
            localExecutor: localExecutor,
            storage: storage
        )
        await voice.start(microphone: false)
        return (voice, activeLink)
    }

    func testVoiceSocketLinkSendsAndPlaysOverItsWebSocketAndClearsQueuedPlayback() async throws {
        let server = try LocalWebSocketServer { frame, server in
            if frame["hello"] as? Bool == true {
                server.send(["ready": true])
            }
        }
        defer { server.stop() }

        var events: [String] = []
        let started = expectation(description: "playback started")
        var fulfilledStarted = false
        let adapter = LoopbackSocketAdapter(port: server.port)
        let link = VoiceSocketLink(
            adapter: adapter,
            onEvent: { event in
                if let type = event["type"] as? String {
                    events.append(type)
                    if type == "output_audio_buffer.started", !fulfilledStarted {
                        fulfilledStarted = true
                        started.fulfill()
                    }
                }
            },
            onClosed: { reason in XCTFail("unexpected WebSocket close: \(reason)") }
        )
        defer { link.close() }

        try await link.connect(secret: "test-token", microphone: false, direct: false)
        link.setRemoteVolume(0)
        XCTAssertEqual(events, ["session.created"])

        let halfSecondSilence = Data(repeating: 0, count: 12_000 * 2).base64EncodedString()
        server.send(["pcm": halfSecondSilence])
        server.send(["pcm": halfSecondSilence])
        await fulfillment(of: [started], timeout: 3)
        XCTAssertEqual(events.filter { $0 == "output_audio_buffer.started" }.count, 1)

        let micChunk = adapter.encodeMicrophonePCM(Data([1, 0, 2, 0]))!
        XCTAssertTrue(link.send(micChunk))
        let delivered = expectation(for: NSPredicate { _, _ in server.received.contains { $0["mic"] != nil } }, evaluatedWith: nil)
        await fulfillment(of: [delivered], timeout: 3)

        XCTAssertTrue(link.send(["type": "output_audio_buffer.clear"]))
        XCTAssertTrue(events.contains("output_audio_buffer.cleared"))
    }

    func testGeminiDefaultSetupUsesGemini4LiveKoreVoiceAndOmitsThinkingConfig() async throws {
        XCTAssertEqual(
            LiveVoiceRoute.gemini.options.map(\.apiName),
            ["Kore", "Puck", "Charon", "Fenrir", "Aoede", "Leda", "Zephyr", "Orus"]
        )
        XCTAssertEqual(LiveVoiceRoute.gemini.defaultVoice, .kore)
        XCTAssertEqual(LiveVoiceRoute.gemini.storageKey, "voice.speaker.gemini")
        XCTAssertEqual(VoiceCatalog.resolve("marin", for: .gemini), .kore)

        let time = FakeTime()
        let (voice, link) = try await geminiTalk(time: time)
        defer { voice.stop() }

        let setup = try XCTUnwrap(link.setupFrame?["setup"] as? [String: Any])
        XCTAssertEqual(setup["model"] as? String, "models/gemini-4-live")
        XCTAssertNotNil(setup["inputAudioTranscription"])
        XCTAssertNotNil(setup["outputAudioTranscription"])
        XCTAssertNotNil(setup["contextWindowCompression"])
        XCTAssertNotNil(setup["sessionResumption"])

        let generationConfig = try XCTUnwrap(setup["generationConfig"] as? [String: Any])
        XCTAssertEqual(generationConfig["responseModalities"] as? [String], ["AUDIO"])
        XCTAssertNil(generationConfig["thinkingConfig"], "fast MINIMAL default must omit thinkingConfig")
        let prebuilt = ((generationConfig["speechConfig"] as? [String: Any])?["voiceConfig"] as? [String: Any])?["prebuiltVoiceConfig"] as? [String: Any]
        XCTAssertEqual(prebuilt?["voiceName"] as? String, "Kore")

        let declarations = try XCTUnwrap(((setup["tools"] as? [[String: Any]])?.first)?["functionDeclarations"] as? [[String: Any]])
        XCTAssertEqual(declarations.map { $0["name"] as? String }, ["delegate_phone_task", "cancel_current_task"])
        XCTAssertEqual(
            declarations.map { $0["behavior"] as? String },
            ["NON_BLOCKING", "BLOCKING"],
            "fast MINIMAL default must declare explicit behavior on every dual-layer tool"
        )
        XCTAssertTrue(declarations.allSatisfy { $0["parametersJsonSchema"] != nil })
        for declaration in declarations {
            let schema = try XCTUnwrap(declaration["parametersJsonSchema"] as? [String: Any])
            XCTAssertNil(schema["$schema"])
        }

        // Changing the Gemini speaker updates speechConfig without affecting OpenAI or ChatGPT voices.
        VoiceCatalog.setVoice(.zephyr, for: .gemini, in: storage)
        XCTAssertEqual(VoiceCatalog.voice(for: .realtimeAPI, in: storage), .marin)
        XCTAssertEqual(VoiceCatalog.voice(for: .chatgpt, in: storage), .cove)
        let updatedSetup = VoiceDirect.geminiAdapter(in: storage).setupPayload()["setup"] as? [String: Any]
        let updatedVoice = (((updatedSetup?["generationConfig"] as? [String: Any])?["speechConfig"] as? [String: Any])?["voiceConfig"] as? [String: Any])?["prebuiltVoiceConfig"] as? [String: Any]
        XCTAssertEqual(updatedVoice?["voiceName"] as? String, "Zephyr")
    }

    func testGeminiExplicitThinkingModeAddsNonBlockingToolsAndRequiresIdleStatus() async throws {
        let adapter = GeminiVoiceAdapter(
            model: GeminiVoiceAdapter.defaultModel,
            instructions: "Test instructions",
            tools: VoiceDirect.geminiTools(),
            voice: .kore,
            thinkingLevel: .medium
        )
        let setup = try XCTUnwrap(adapter.setupPayload()["setup"] as? [String: Any])
        let generationConfig = try XCTUnwrap(setup["generationConfig"] as? [String: Any])
        XCTAssertEqual((generationConfig["thinkingConfig"] as? [String: Any])?["thinkingLevel"] as? String, "MEDIUM")
        let declarations = try XCTUnwrap(((setup["tools"] as? [[String: Any]])?.first)?["functionDeclarations"] as? [[String: Any]])
        XCTAssertTrue(declarations.allSatisfy { $0["behavior"] as? String == "NON_BLOCKING" })

        var events: [String] = []
        let controls = VoiceSocketControls(playPCM16LE: { _ in }, clearPlayback: {}, emitEvent: { events.append($0["type"] as? String ?? "") })
        let pcm = Data([0x10, 0x00, 0x20, 0x00]).base64EncodedString()
        adapter.translateServerMessage([
            "serverContent": [
                "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": pcm]]]],
            ],
        ], controls: controls)

        // Under non-MINIMAL thinking mode, turnComplete without IDLE or with IN_PROGRESS must NOT end the turn.
        adapter.translateServerMessage(["serverContent": ["turnComplete": true]], controls: controls)
        XCTAssertFalse(events.contains("response.done"))
        adapter.translateServerMessage(["serverContent": ["turnComplete": true, "interactionStatus": "IN_PROGRESS"]], controls: controls)
        XCTAssertFalse(events.contains("response.done"))

        adapter.translateServerMessage(["serverContent": ["turnComplete": true, "interactionStatus": "IDLE"]], controls: controls)
        XCTAssertTrue(events.contains("response.done"))
    }

    func testGeminiDualLayerDelegationRunsPiLoopWithScreenshotsPreservesContextAndGuardsNoiseStallAndCancel() async throws {
        // 1. Gemini backend model resolution must pick a reasoning model, never a -live voice model.
        try ModelKeys.save("test-gemini-backend-key", for: .gemini, storage: storage)
        storage.defaults.set(["gemini-4-live", "gemini-3.8-flash"], forKey: "models.listed.gemini")
        storage.defaults.set("gemini-4-live", forKey: "chat.model.gemini")
        let resolved = try XCTUnwrap(VoiceLocalExecutor.resolveBackendModel(for: .gemini, storage: storage))
        XCTAssertEqual(resolved.provider, .gemini)
        XCTAssertFalse(resolved.model.id.contains("-live"), "backend reasoning model must never resolve to a -live audio model")

        // 2. End-to-end dual-layer delegation through real VoiceModel + VoiceLocalExecutor + PiLoop.
        let largeJPEG = makeLargeJPEG(minBytes: 55_000)
        let stallReplies = (1...(PiLoop.stallSteps + 2)).map { _ in FakeCompletions.tool("look", [:]) }
        let server = try FakeCompletions(replies: [
            // Turn 1: two-step PiLoop flow so mid-task ambient noise arrives before step 2.
            FakeCompletions.tool("look", [:]),
            FakeCompletions.tool("get_ios_version", [:]),
            FakeCompletions.text("Settings is open on screen."),
            // Turn 2: follow-up in the same voice session must carry Turn 1 history.
            FakeCompletions.text("Still in Settings."),
            // Turn 3: repeated unchanged screen with shifting timestamps trips PiLoop StallWatch.
        ] + stallReplies + [
            FakeCompletions.text("Should not be reached after stall."),
            // Turn 4: slow tool cancelled mid-flight by cancel_current_task.
            FakeCompletions.tool("look", [:]),
            FakeCompletions.text("Should not finish after cancel."),
        ])
        let customProviderID = UUID()
        CustomProviders.upsert(
            CustomProvider(
                id: customProviderID,
                name: "Dual-Layer Fixture",
                endpoints: [CustomEndpoint(url: "http://127.0.0.1:\(server.port)/v1", api: .chatCompletions)],
                model: "dual-layer-fixture",
                reasoning: false,
                liveVoice: false
            ),
            storage: storage
        )
        try CustomProviders.saveKey("fixture-custom-key", for: customProviderID, storage: storage)
        let executor = LocalFixtureVoiceExecutor(maxTurns: 12, customProviderID: customProviderID)

        let time = FakeTime()
        var ranPhoneCalls: [String] = []
        var lookStep = 0
        var blockNextLook = false
        var blockedLookStarted: CheckedContinuation<Void, Never>?
        var releaseBlockedLook: CheckedContinuation<Void, Never>?
        var activeLinkRef: AdapterHarnessConnection?

        let (voice, link) = try await geminiTalk(time: time, localExecutor: executor, phoneTool: { name, _, cancellation in
            ranPhoneCalls.append(name)
            if name == "look" {
                lookStep += 1
                if lookStep == 1 {
                    // Inject ambient noise while the owner's delegation is actively running in PiLoop.
                    activeLinkRef?.receiveServer([
                        "serverContent": [
                            "inputTranscription": ["text": "[noise]"],
                            "turnComplete": true,
                        ],
                    ])
                    return ("app: Settings   read: 2026-12-08T10:00:00Z\nscreenshot_id: 11111111-1111-1111-1111-111111111111\n1 Button \"Wi-Fi\"", false, largeJPEG)
                }
                if blockNextLook {
                    blockNextLook = false
                    blockedLookStarted?.resume()
                    blockedLookStarted = nil
                    await withCheckedContinuation { continuation in
                        releaseBlockedLook = continuation
                    }
                    if cancellation?.isCancelled == true {
                        return ("The user cancelled the task. This step did not run.", true, nil)
                    }
                    return ("app: Settings\n1 Button \"Done\"", false, nil)
                }
                let second = String(format: "%02d", lookStep)
                return (
                    "app: WeChat   read: 2026-12-08T10:00:\(second)Z\nscreenshot_id: 22222222-2222-2222-2222-2222222222\(second)\ntook: 1\(second)ms\n1 Button \"Send\"",
                    false,
                    nil
                )
            }
            return ("", false, nil)
        })
        activeLinkRef = link
        defer {
            releaseBlockedLook?.resume()
            releaseBlockedLook = nil
            voice.stop()
        }

        // Turn 1: delegate_phone_task executes look + get_ios_version inside PiLoop, keeps raw JPEG
        // in backend requests only, ignores mid-task noise, and sends ZERO realtimeInput.video.
        link.receiveServer(["serverContent": ["inputTranscription": ["text": "看看屏幕"]]])
        link.receiveServer([
            "toolCall": [
                "functionCalls": [[
                    "id": "call-delegate-turn1",
                    "name": "delegate_phone_task",
                    "args": ["goal": "Check what is on screen and confirm iOS version"],
                ]],
            ],
        ])
        let turn1Deadline = Date().addingTimeInterval(5)
        while Date() < turn1Deadline {
            if voice.calls.first(where: { $0.id == "call-delegate-turn1" })?.delivered == true { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        let turn1Call = try XCTUnwrap(voice.calls.first { $0.id == "call-delegate-turn1" })
        XCTAssertEqual(turn1Call.state, .done, "mid-task ambient noise must not abort the running delegation")
        XCTAssertEqual(turn1Call.output, "Settings is open on screen.")
        XCTAssertEqual(turn1Call.result?.status, .verifiedCompleted)
        XCTAssertEqual(ranPhoneCalls, ["look"])
        XCTAssertEqual(voice.phase, .thinking, "VoiceModel must remain in .thinking waiting for Gemini's post-tool reply after INTERRUPT playback clear")
        XCTAssertFalse(
            link.wireFrames.contains { ($0["realtimeInput"] as? [String: Any])?["video"] != nil },
            "Gemini Live WebSocket must never carry realtimeInput.video screenshots"
        )
        let backendRequestWithImage = try XCTUnwrap(server.requests.dropFirst().first)
        let backendPayload = String(decoding: try JSONSerialization.data(withJSONObject: backendRequestWithImage, options: [.withoutEscapingSlashes]), as: UTF8.self)
        XCTAssertTrue(
            backendPayload.contains(largeJPEG.base64EncodedString()),
            "PiLoop reasoning backend must receive the raw JPEG screenshot directly"
        )
        let turn1ResponseFrame = try XCTUnwrap(link.wireFrames.first { frame in
            let responses = (frame["toolResponse"] as? [String: Any])?["functionResponses"] as? [[String: Any]]
            return responses?.first?["id"] as? String == "call-delegate-turn1"
        })
        let turn1Response = try XCTUnwrap(((turn1ResponseFrame["toolResponse"] as? [String: Any])?["functionResponses"] as? [[String: Any]])?.first)
        XCTAssertEqual(turn1Response["scheduling"] as? String, "INTERRUPT")
        XCTAssertEqual((turn1Response["response"] as? [String: Any])?["result"] as? String, "Settings is open on screen.")

        // Close Turn 1 cleanly so Turn 2 begins on a fresh voice turn.
        link.receiveServer([
            "serverContent": [
                "outputTranscription": ["text": "现在打开着设置。"],
                "turnComplete": true,
            ],
        ])

        // Turn 2: follow-up delegation in the same session must preserve Turn 1 PiLoop history.
        let requestsBeforeTurn2 = server.requests.count
        link.receiveServer(["serverContent": ["inputTranscription": ["text": "再确认一下"]]])
        link.receiveServer([
            "toolCall": [
                "functionCalls": [[
                    "id": "call-delegate-turn2",
                    "name": "delegate_phone_task",
                    "args": ["goal": "Confirm the same app"],
                ]],
            ],
        ])
        let turn2Deadline = Date().addingTimeInterval(5)
        while Date() < turn2Deadline {
            if voice.calls.first(where: { $0.id == "call-delegate-turn2" })?.delivered == true { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let turn2Call = try XCTUnwrap(voice.calls.first { $0.id == "call-delegate-turn2" })
        XCTAssertEqual(turn2Call.state, .done)
        XCTAssertEqual(turn2Call.output, "Still in Settings.")
        let turn2Request = try XCTUnwrap(server.requests.dropFirst(requestsBeforeTurn2).first)
        let turn2Payload = String(decoding: try JSONSerialization.data(withJSONObject: turn2Request), as: UTF8.self)
        XCTAssertTrue(
            turn2Payload.contains("Settings is open on screen."),
            "Sequential delegate_phone_task turns must preserve multi-turn PiLoop conversation history"
        )
        link.receiveServer([
            "serverContent": [
                "outputTranscription": ["text": "还是设置页面。"],
                "turnComplete": true,
            ],
        ])

        // Turn 3: unchanged screen with different read:/screenshot_id:/took: must trip PiLoop.StallWatch.
        let lookCountBeforeStall = lookStep
        link.receiveServer(["serverContent": ["inputTranscription": ["text": "点发送"]]])
        link.receiveServer([
            "toolCall": [
                "functionCalls": [[
                    "id": "call-delegate-stall",
                    "name": "delegate_phone_task",
                    "args": ["goal": "Keep checking WeChat"],
                ]],
            ],
        ])
        let stallDeadline = Date().addingTimeInterval(5)
        while Date() < stallDeadline {
            if voice.calls.first(where: { $0.id == "call-delegate-stall" })?.delivered == true { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let stallCall = try XCTUnwrap(voice.calls.first { $0.id == "call-delegate-stall" })
        XCTAssertEqual(stallCall.state, .failed)
        XCTAssertTrue(
            stallCall.output.contains("stopped changing"),
            "Stuck PiLoop delegation must return an explicit unchanged-screen notice, got: \(stallCall.output)"
        )
        XCTAssertEqual(
            lookStep - lookCountBeforeStall,
            PiLoop.stallSteps,
            "normalizedStallScreen must trip PiLoop.StallWatch right at PiLoop.stallSteps despite shifting timestamps"
        )
        link.receiveServer([
            "serverContent": [
                "outputTranscription": ["text": "页面没有变化，已停止重试。"],
                "turnComplete": true,
            ],
        ])

        // Turn 4: cancel_current_task stops an in-flight delegation and marks its output SILENT.
        blockNextLook = true
        let clearCountBeforeCancel = link.clearCount
        link.receiveServer(["serverContent": ["inputTranscription": ["text": "帮我打开微信"]]])
        let startedTask = Task { @MainActor in
            await withCheckedContinuation { continuation in
                blockedLookStarted = continuation
            }
        }
        link.receiveServer([
            "toolCall": [
                "functionCalls": [[
                    "id": "call-delegate-cancel",
                    "name": "delegate_phone_task",
                    "args": ["goal": "Check WeChat"],
                ]],
            ],
        ])
        await startedTask.value

        link.receiveServer([
            "toolCall": [
                "functionCalls": [[
                    "id": "call-cancel-now",
                    "name": "cancel_current_task",
                    "args": [String: Any](),
                ]],
            ],
        ])
        releaseBlockedLook?.resume()
        releaseBlockedLook = nil
        await time.settle()

        let cancelledCall = try XCTUnwrap(voice.calls.first { $0.id == "call-delegate-cancel" })
        XCTAssertEqual(cancelledCall.state, .failed)
        XCTAssertEqual(cancelledCall.delivered, true)
        XCTAssertGreaterThan(link.clearCount, clearCountBeforeCancel)
        let cancelledFrame = try XCTUnwrap(link.wireFrames.first { frame in
            let responses = (frame["toolResponse"] as? [String: Any])?["functionResponses"] as? [[String: Any]]
            return responses?.first?["id"] as? String == "call-delegate-cancel"
        })
        let cancelledResponse = try XCTUnwrap(((cancelledFrame["toolResponse"] as? [String: Any])?["functionResponses"] as? [[String: Any]])?.first)
        XCTAssertEqual(cancelledResponse["scheduling"] as? String, "SILENT")

        let cancelToolFrame = try XCTUnwrap(link.wireFrames.first { frame in
            let responses = (frame["toolResponse"] as? [String: Any])?["functionResponses"] as? [[String: Any]]
            return responses?.first?["id"] as? String == "call-cancel-now"
        })
        let cancelToolResponse = try XCTUnwrap(((cancelToolFrame["toolResponse"] as? [String: Any])?["functionResponses"] as? [[String: Any]])?.first)
        XCTAssertNil(cancelToolResponse["scheduling"], "BLOCKING cancel_current_task response must omit scheduling")
    }

    func testGeminiModelCatalogSeparatesLiveVoiceFromChatAndUsesHeaderAuth() throws {
        let payload = Data(#"""
        {
          "models": [
            {"name": "models/gemini-3.8-flash", "supportedGenerationMethods": ["generateContent"]},
            {"name": "models/gemini-4-argon", "supportedGenerationMethods": ["generateContent"]},
            {"name": "models/gemini-4-live", "supportedGenerationMethods": ["bidiGenerateContent"]},
            {"name": "models/gemini-3.8-live", "supportedGenerationMethods": ["bidiGenerateContent"]},
            {"name": "models/gemini-4-live-translate", "supportedGenerationMethods": ["bidiGenerateContent"]},
            {"name": "models/gemini-4-live-transcribe", "supportedGenerationMethods": ["bidiGenerateContent"]}
          ]
        }
        """#.utf8)

        let storedCount = try ModelCatalog.store(payload, for: .gemini, storage: storage)
        XCTAssertEqual(storedCount, 2)
        let chatIDs = ModelCatalog.listed(.gemini, storage: storage).map(\.id)
        XCTAssertEqual(Set(chatIDs), Set(["gemini-3.8-flash", "gemini-4-argon"]))
        XCTAssertFalse(chatIDs.contains { $0.contains("-live") }, "Live-only models must stay out of text chat")

        let storedVoice = storage.defaults.stringArray(forKey: "models.listed.voice.gemini") ?? []
        XCTAssertEqual(Set(storedVoice), Set(["gemini-4-live", "gemini-3.8-live"]))
        XCTAssertFalse(storedVoice.contains { $0.contains("translate") || $0.contains("transcribe") })

        let choices = ModelCatalog.voiceChoices(for: .gemini, storage: storage).map(\.id)
        XCTAssertEqual(choices.first, "gemini-4-live")
        XCTAssertTrue(choices.contains("gemini-3.8-live"))

        try ModelKeys.save("AIza-catalog-header-only", for: .gemini, storage: storage)
        let request = try XCTUnwrap(ModelCatalog.request(.gemini, storage: storage))
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-goog-api-key"), "AIza-catalog-header-only")
        XCTAssertFalse((request.url?.absoluteString ?? "").contains("key="))
        XCTAssertFalse((request.url?.absoluteString ?? "").contains("AIza-catalog-header-only"))
    }

    func testUnifiedVoicePickerRoutesToGeminiWithoutChatGPTPreemptionAndSwitchesBack() async throws {
        try isolated.seedCodexCredential()
        storage.defaults.set(ModelProvider.chatgpt.rawValue, forKey: "chat.provider")
        try ModelKeys.save("AIza-gemini-route-test", for: .gemini, storage: storage)
        try ModelKeys.save("sk-openai-route-test", for: .openai, storage: storage)

        let groups = ModelPicks.groups(.voice, storage: storage)
        XCTAssertTrue(groups.contains { $0.id == ProviderRef.account(.chatgpt).id && $0.items.contains { $0.pick == .chatgptVoice } })
        XCTAssertTrue(groups.contains { $0.id == ProviderRef.account(.gemini).id && $0.items.contains { $0.pick == .voice(.gemini, "gemini-4-live") } })
        XCTAssertTrue(groups.contains { $0.id == ProviderRef.account(.openai).id })

        let codex = SpySubscriptionVoice()
        let time = FakeTime()
        var activeLink: AdapterHarnessConnection?
        let voice = VoiceModel(
            clearTap: { _, _, _ in .clear },
            phoneTool: { _, _, _ in ("", false, nil) },
            connection: { onEvent, onClosed in
                let conn = AdapterHarnessConnection(adapter: VoiceDirect.geminiAdapter(in: self.storage), onEvent: onEvent, onClosed: onClosed)
                activeLink = conn
                return conn
            },
            time: time.clock,
            codex: codex,
            storage: storage
        )

        // Initially ChatGPT chat sign-in owns automatic voice.
        XCTAssertTrue(voice.usesChatGPTSubscription)
        XCTAssertEqual(ModelPicks.current(.voice, storage: storage), .chatgptVoice)

        // Explicitly picking Gemini Live in In Use › Voice must preempt ChatGPT sign-in.
        ModelPicks.pick(.voice(.gemini, "gemini-4-live"), for: .voice, storage: storage)
        XCTAssertFalse(voice.usesChatGPTSubscription)
        XCTAssertEqual(VoiceDirect.account(in: storage), .gemini)
        XCTAssertEqual(ModelPicks.current(.voice, storage: storage), .voice(.gemini, "gemini-4-live"))
        XCTAssertEqual(ModelAccounts.chatGPTVoiceStatus(storage: storage), .off)
        XCTAssertEqual(
            VoiceEntryRoute.resolve(
                usesChatGPTSubscription: voice.usesChatGPTSubscription,
                directAccount: VoiceDirect.account(in: storage),
                hasDirectKey: VoiceDirect.apiKey(in: storage) != nil,
                hasBridge: false,
                canDictate: true,
                microphone: true,
                hasAppAudio: false,
                chatProvider: .chatgpt,
                chatGPTSignedIn: true,
                rehearsing: false,
                prefersDirectVoice: VoiceDirect.prefersDirectOverChatGPT(in: storage)
            ),
            .directEphemeralCredential
        )

        AppLog.shared.clear()
        await voice.start(microphone: true)
        XCTAssertEqual(codex.prepareCount, 0, "Gemini Live selection must never fall back to ChatGPT CodexVoice")
        XCTAssertEqual(voice.talkState, .listening)
        XCTAssertNotNil(activeLink?.setupFrame)
        let newLogs = AppLog.shared.lines.joined(separator: "\n")
        XCTAssertTrue(newLogs.contains("mode=gemini_live"))
        XCTAssertTrue(newLogs.contains("transport=gemini_live"))
        voice.stop()

        // Switching back to ChatGPT in In Use › Voice restores ChatGPT subscription voice.
        ModelPicks.pick(.chatgptVoice, for: .voice, storage: storage)
        XCTAssertTrue(voice.usesChatGPTSubscription)
        XCTAssertEqual(ModelPicks.current(.voice, storage: storage), .chatgptVoice)
        XCTAssertEqual(ModelAccounts.chatGPTVoiceStatus(storage: storage), .active)

        // Switching to OpenAI in In Use › Voice routes to OpenAI and disables Gemini.
        ModelPicks.pick(.voice(.openai, ModelCatalog.voiceDefault), for: .voice, storage: storage)
        XCTAssertFalse(voice.usesChatGPTSubscription)
        XCTAssertEqual(VoiceDirect.account(in: storage), .openai)
        XCTAssertEqual(ModelPicks.current(.voice, storage: storage), .voice(.openai, ModelCatalog.voiceDefault))
    }

    func testGeminiKeyHelpDocumentsFreeTierAndProUltraCredits() {
        let banned = ["——", "—", "§", "·", "•", "・"]
        AppLocalization.shared.preference = "en"
        let en = ModelProvider.gemini.keyHelp
        XCTAssertTrue(en.contains("aistudio.google.com"))
        XCTAssertTrue(en.contains("65k TPM"))
        XCTAssertTrue(en.contains("Pro") && en.contains("Ultra"))
        XCTAssertTrue(en.contains("$10") && en.contains("$100") && en.contains("$5"))
        XCTAssertTrue(en.lowercased().contains("not used to train"))

        for language in ["zh-Hans", "zh-Hant"] {
            AppLocalization.shared.preference = language
            let localized = ModelProvider.gemini.keyHelp
            XCTAssertNotEqual(localized, en, language)
            XCTAssertTrue(localized.contains("aistudio.google.com"), language)
            XCTAssertTrue(localized.contains("65k"), language)
            XCTAssertTrue(localized.contains("Pro") && localized.contains("Ultra"), language)
            for symbol in banned {
                XCTAssertFalse(localized.contains(symbol), "\(language) keyHelp contains banned punctuation \(symbol)")
            }
        }
    }

    func testGeminiBargeInClearsPlaybackQueueAndMarksTalkInterrupted() async throws {
        let time = FakeTime()
        let (voice, link) = try await geminiTalk(time: time)
        defer { voice.stop() }

        let pcmBytes = Data([0x01, 0x00, 0x02, 0x00]).base64EncodedString()
        link.receiveServer([
            "serverContent": [
                "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": pcmBytes]]]],
                "outputTranscription": ["text": "正在播报一段较长的回复"],
            ],
        ])
        link.receiveServer([
            "serverContent": [
                "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": pcmBytes]]]],
            ],
        ])
        XCTAssertEqual(link.playback.pendingBuffers, 2)
        XCTAssertEqual(voice.talkState, .speaking)

        let playedBeforeInterrupt = link.playedChunks.count
        link.receiveServer([
            "serverContent": [
                "interrupted": true,
                "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": pcmBytes]]]],
                "outputTranscription": ["text": "残余尾巴"],
            ],
        ])
        XCTAssertEqual(link.clearCount, 1)
        XCTAssertEqual(link.playback.pendingBuffers, 0)
        XCTAssertEqual(link.playedChunks.count, playedBeforeInterrupt, "trailing audio inside an interrupted frame must be dropped")
        XCTAssertEqual(voice.talkState, .interrupted)

        link.receiveServer([
            "serverContent": [
                "outputTranscription": ["text": "Juan”的具体"],
                "turnComplete": true,
            ],
        ])
        XCTAssertEqual(voice.talkState, .interrupted)

        link.finishNextAudioChunk()
        link.finishNextAudioChunk()
        await time.advance(1.4)
        XCTAssertEqual(voice.talkState, .hearing)

        link.receiveServer([
            "serverContent": [
                "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": pcmBytes]]]],
                "outputTranscription": ["text": "好的，换成小红书。"],
                "turnComplete": true,
            ],
        ])
        XCTAssertTrue(voice.lines.contains { $0.role == .poki && $0.text == "好的，换成小红书。" })
        XCTAssertFalse(
            voice.lines.contains { $0.text.contains("残余尾巴") || $0.text.contains("Juan”的具体") },
            "interrupted turn fragments must not bleed into the next spoken reply, got: \(voice.lines)"
        )
    }

    func testGeminiVoiceActivityAndResumptionHandleLifecycle() async throws {
        let time = FakeTime()
        let (voice, link) = try await geminiTalk(time: time)
        defer { voice.stop() }

        link.receiveServer(["voiceActivity": ["type": "ACTIVITY_START"]])
        XCTAssertEqual(voice.phase, .hearing)
        link.receiveServer(["voiceActivity": ["type": "ACTIVITY_END"]])
        XCTAssertEqual(voice.phase, .thinking)
        link.receiveServer(["serverContent": ["inputTranscription": ["text": "几点了"]]])
        XCTAssertEqual(voice.phase, .thinking)
        let pcm = Data([0x10, 0x00, 0x20, 0x00]).base64EncodedString()
        link.receiveServer(["serverContent": ["modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": pcm]]]]]])
        XCTAssertEqual(voice.lines.filter { $0.role == .you }.map(\.text), ["几点了"])
        XCTAssertEqual(voice.talkState, .speaking)

        let adapter = VoiceDirect.geminiAdapter(in: storage)
        XCTAssertFalse(adapter.canResume)
        var reconnects = 0
        let controls = VoiceSocketControls(playPCM16LE: { _ in }, clearPlayback: {}, emitEvent: { _ in }, reconnect: { reconnects += 1 })
        adapter.translateServerMessage(["goAway": ["timeLeft": "5s"]], controls: controls)
        XCTAssertEqual(reconnects, 0)
        adapter.translateServerMessage(["sessionResumptionUpdate": ["resumable": true, "newHandle": "handle-1"]], controls: controls)
        XCTAssertTrue(adapter.canResume)
        adapter.translateServerMessage(["goAway": ["timeLeft": "5s"]], controls: controls)
        XCTAssertEqual(reconnects, 1)

        adapter.prepareToResume()
        let resumeSetup = try XCTUnwrap(adapter.setupPayload()["setup"] as? [String: Any])
        XCTAssertEqual((resumeSetup["sessionResumption"] as? [String: Any])?["handle"] as? String, "handle-1")
        adapter.resumed(controls: controls)
        let postResume = try XCTUnwrap(adapter.setupPayload()["setup"] as? [String: Any])
        XCTAssertNil((postResume["sessionResumption"] as? [String: Any])?["handle"])
    }

    func testSocketOpeningAudioBuffers16kPCMAndFlushesInOrderedChunksOverWebSocket() async throws {
        // 1. Verify bounded ring buffer drops oldest samples beyond capacity.
        let ring = SocketOpeningAudio(session: 1, maxBufferedSamples: 1_600, zeroInputRecoveryEnabled: false)
        let overflowSamples = (1...2_400).map { Int16($0) }
        ring.appendSamples(overflowSamples)
        XCTAssertEqual(ring.bufferedFrameCount, 1_600)
        XCTAssertTrue(ring.allowSending(session: 1))
        var drainedRing = Data()
        while let chunk = ring.dequeueChunk(maxBytes: SocketOpeningAudio.chunkBytes) {
            XCTAssertLessThanOrEqual(chunk.count, SocketOpeningAudio.chunkBytes)
            drainedRing.append(chunk)
        }
        XCTAssertEqual(drainedRing.count, 1_600 * 2)
        let firstKept = drainedRing.withUnsafeBytes { Int16(littleEndian: $0.load(as: Int16.self)) }
        XCTAssertEqual(firstKept, 801)

        // 2. Verify pre-connect 16 kHz PCM flushes sequentially in 20-40 ms chunks after allowSending.
        let server = try LocalWebSocketServer { frame, server in
            if frame["setup"] != nil {
                server.send(["setupComplete": [String: Any]()])
            }
        }
        defer { server.stop() }

        let adapter = GeminiVoiceAdapter(
            model: GeminiVoiceAdapter.defaultModel,
            instructions: "Test",
            tools: [],
            endpointURL: URL(string: "ws://127.0.0.1:\(server.port)/ws")
        )
        let link = VoiceSocketLink(adapter: adapter, onEvent: { _ in }, onClosed: { _ in })
        defer { link.close() }

        let capture = SocketOpeningAudio(session: 7, zeroInputRecoveryEnabled: false)
        link.useSocketOpeningCapture(capture)
        let expectedSamples = (1...1_600).map { Int16($0) } // 100 ms = 3,200 bytes -> 1280 + 1280 + 640
        capture.appendSamples(expectedSamples)

        try await link.connect(secret: "AIza-opening-flush", microphone: false, direct: false)
        // Before allowSending, buffered opening audio must NOT be transmitted.
        try await Task.sleep(for: .milliseconds(80))
        let sentBefore = server.received.filter { ($0["realtimeInput"] as? [String: Any])?["audio"] != nil }
        XCTAssertTrue(sentBefore.isEmpty)

        XCTAssertTrue(capture.allowSending(session: 7))
        let flushed = expectation(for: NSPredicate { _, _ in
            let audioFrames = server.received.compactMap { ($0["realtimeInput"] as? [String: Any])?["audio"] as? [String: Any] }
            let totalBytes = audioFrames.compactMap { ($0["data"] as? String).flatMap { Data(base64Encoded: $0)?.count } }.reduce(0, +)
            return totalBytes >= 3_200
        }, evaluatedWith: nil)
        await fulfillment(of: [flushed], timeout: 3)

        let audioFrames = server.received.compactMap { ($0["realtimeInput"] as? [String: Any])?["audio"] as? [String: Any] }
        var chunkSizes: [Int] = []
        var reconstructed: [Int16] = []
        for frame in audioFrames {
            XCTAssertEqual(frame["mimeType"] as? String, "audio/pcm;rate=16000")
            let raw = try XCTUnwrap((frame["data"] as? String).flatMap { Data(base64Encoded: $0) })
            XCTAssertGreaterThanOrEqual(raw.count, SocketOpeningAudio.minChunkBytes)
            XCTAssertLessThanOrEqual(raw.count, SocketOpeningAudio.chunkBytes)
            chunkSizes.append(raw.count)
            raw.withUnsafeBytes { bytes in
                for i in stride(from: 0, to: raw.count, by: 2) {
                    let value = UInt16(bytes[i]) | (UInt16(bytes[i + 1]) << 8)
                    reconstructed.append(Int16(bitPattern: value))
                }
            }
        }
        XCTAssertEqual(chunkSizes, [1280, 1280, 640])
        XCTAssertEqual(reconstructed, expectedSamples)
    }

    func testGeminiOpeningCaptureTimeoutHandsOff16kPCMToLocalDictation() async throws {
        XCTAssertEqual(VoiceSocketLink.defaultConnectTimeout, .seconds(15))

        // Accept TCP/WebSocket but never send setupComplete so the handshake times out.
        let hangingServer = try LocalWebSocketServer { _, _ in }
        defer { hangingServer.stop() }

        try ModelKeys.save("AIza-timeout-fallback", for: .gemini, storage: storage)
        VoiceDirect.set(.gemini, on: true, explicit: true, storage: storage)

        let spokenSamples: [Int16] = [1200, -1200, 2400, -2400, 3600, -3600, 4800, -4800]
        var transcribedSampleRate: Double = 0
        var transcribedSamples: [Int16] = []
        var sentTexts: [String] = []
        var announcedNotices: [String] = []
        let submitted = expectation(description: "opening dictation text submitted")

        let speech = OpeningSpeech(
            authorizationStatus: { .authorized },
            requestAuthorization: { .authorized },
            transcribe: { buffer in
                transcribedSampleRate = buffer.format.sampleRate
                if let ptr = buffer.int16ChannelData?[0] {
                    transcribedSamples = Array(UnsafeBufferPointer(start: ptr, count: Int(buffer.frameLength)))
                }
                return "Open Settings"
            },
            sendText: { text in
                sentTexts.append(text)
                submitted.fulfill()
                return true
            },
            announce: { notice in
                announcedNotices.append(notice)
            }
        )

        let voice = VoiceModel(
            clearTap: { _, _, _ in .clear },
            phoneTool: { _, _, _ in ("", false, nil) },
            connection: { onEvent, onClosed in
                let adapter = GeminiVoiceAdapter(
                    model: GeminiVoiceAdapter.defaultModel,
                    instructions: "Test",
                    tools: [],
                    endpointURL: URL(string: "ws://127.0.0.1:\(hangingServer.port)/ws")
                )
                let real = VoiceSocketLink(
                    adapter: adapter,
                    connectTimeout: .milliseconds(150),
                    onEvent: onEvent,
                    onClosed: onClosed
                )
                let wrapper = OpeningObservingSocketLink(wrapped: real)
                wrapper.onOpeningCaptureStarted = { capture in
                    capture.appendSamples(spokenSamples)
                }
                return wrapper
            },
            openingSpeech: speech,
            storage: storage
        )

        await voice.start(microphone: true, captureOpening: true)
        XCTAssertTrue(voice.waitsForOpeningDictation, "connect timeout must transition opening recording to local dictation")
        XCTAssertEqual(voice.phase, .listening)

        XCTAssertTrue(voice.finishOpeningDictation())
        await fulfillment(of: [submitted], timeout: 3)
        for _ in 0..<20 where announcedNotices.isEmpty {
            try await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertEqual(transcribedSampleRate, 16_000)
        XCTAssertEqual(transcribedSamples, spokenSamples)
        XCTAssertEqual(sentTexts, ["Open Settings"])
        XCTAssertFalse(announcedNotices.isEmpty)
    }

    func testGeminiRealEntryOpeningConfirmationAndActionableErrorsUnderCaptureOpening() async throws {
        try ModelKeys.save("test-gemini-opening-key", for: .gemini, storage: storage)
        VoiceDirect.set(.gemini, on: true, explicit: true, storage: storage)

        let openingSamples = (0..<640).map { index -> Int16 in
            Int16(((index % 17) + 1) * 400)
        }
        let replyPCM = Data(repeating: 0x22, count: 960).base64EncodedString()

        // 1. Condition A: immediate 1008 right after setupComplete under real captureOpening: true
        //    must surface the actionable 1008 Pro/Ultra error immediately for both authorized and denied speech states.
        for authStatus in [SFSpeechRecognizerAuthorizationStatus.authorized, .denied] {
            let policyServer = try LocalWebSocketServer { frame, server in
                if frame["setup"] != nil {
                    server.send(["setupComplete": [String: Any]()])
                    server.close(code: .protocolCode(.policyViolation), reason: "billing required")
                }
            }
            defer { policyServer.stop() }

            var linkRef: VoiceSocketLink?
            let speech = OpeningSpeech(
                authorizationStatus: { authStatus },
                requestAuthorization: { authStatus },
                transcribe: { _ in
                    XCTFail("1008 policy rejection must not invoke opening dictation")
                    return ""
                },
                sendText: { _ in
                    XCTFail("1008 policy rejection must not submit dictated text")
                    return false
                },
                announce: { _ in }
            )
            let voice = VoiceModel(
                clearTap: { _, _, _ in .clear },
                phoneTool: { _, _, _ in ("", false, nil) },
                connection: { onEvent, onClosed in
                    let adapter = GeminiVoiceAdapter(
                        model: GeminiVoiceAdapter.defaultModel,
                        instructions: "Test",
                        tools: [],
                        endpointURL: URL(string: "ws://127.0.0.1:\(policyServer.port)/ws")
                    )
                    let real = VoiceSocketLink(adapter: adapter, onEvent: onEvent, onClosed: onClosed)
                    linkRef = real
                    let wrapper = OpeningObservingSocketLink(wrapped: real, startRealAudio: true)
                    wrapper.onOpeningCaptureStarted = { capture in
                        capture.appendSamples(openingSamples)
                    }
                    return wrapper
                },
                openingSpeech: speech,
                storage: storage
            )

            await voice.start(microphone: true, captureOpening: true)
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline {
                if case .lost = voice.phase { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertFalse(voice.waitsForOpeningDictation, "1008 must never leave foreground hanging in dictation (\(authStatus.rawValue))")
            if case .lost(let why) = voice.phase {
                XCTAssertTrue(why.contains("1008"), why)
                XCTAssertTrue(why.contains("Pro"), why)
            } else {
                XCTFail("expected actionable 1008 .lost phase, got \(voice.phase)")
            }
            XCTAssertEqual(linkRef?.audioStarted, false)
            voice.stop()
        }

        // 2. Condition B1: after first model reply within 60s under captureOpening: true, 429 and 1011
        //    must show their actionable errors instead of being replaced by uncertainPrefixUsed or dictation.
        for (code, reason, expectedToken) in [
            (NWProtocolWebSocket.CloseCode.protocolCode(.policyViolation), "RESOURCE_EXHAUSTED quota", "429"),
            (NWProtocolWebSocket.CloseCode.protocolCode(.internalServerError), "backend failure", "1011"),
        ] {
            let repliedOnce = OSAllocatedUnfairLock(initialState: false)
            let errorServer = try LocalWebSocketServer { frame, server in
                if frame["setup"] != nil {
                    server.send(["setupComplete": [String: Any]()])
                } else if frame["realtimeInput"] != nil {
                    let shouldReply = repliedOnce.withLock { sent -> Bool in
                        if sent { return false }
                        sent = true
                        return true
                    }
                    if shouldReply {
                        server.send([
                            "serverContent": [
                                "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": replyPCM]]]],
                            ],
                        ])
                        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(120)) {
                            server.close(code: code, reason: reason)
                        }
                    }
                }
            }
            defer { errorServer.stop() }

            var linkRef: VoiceSocketLink?
            let speech = OpeningSpeech(
                authorizationStatus: { .authorized },
                requestAuthorization: { .authorized },
                transcribe: { _ in "" },
                sendText: { _ in false },
                announce: { _ in }
            )
            let voice = VoiceModel(
                clearTap: { _, _, _ in .clear },
                phoneTool: { _, _, _ in ("", false, nil) },
                connection: { onEvent, onClosed in
                    let adapter = GeminiVoiceAdapter(
                        model: GeminiVoiceAdapter.defaultModel,
                        instructions: "Test",
                        tools: [],
                        endpointURL: URL(string: "ws://127.0.0.1:\(errorServer.port)/ws")
                    )
                    let real = VoiceSocketLink(adapter: adapter, onEvent: onEvent, onClosed: onClosed)
                    linkRef = real
                    let wrapper = OpeningObservingSocketLink(wrapped: real, startRealAudio: true)
                    wrapper.onOpeningCaptureStarted = { capture in
                        capture.appendSamples(openingSamples)
                    }
                    return wrapper
                },
                openingSpeech: speech,
                storage: storage
            )

            await voice.start(microphone: true, captureOpening: true)
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline {
                if case .lost = voice.phase { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertFalse(voice.waitsForOpeningDictation)
            if case .lost(let why) = voice.phase {
                XCTAssertTrue(why.contains(expectedToken), "expected \(expectedToken) error, got: \(why)")
            } else {
                XCTFail("expected \(expectedToken) .lost phase, got \(voice.phase)")
            }
            XCTAssertEqual(linkRef?.audioStarted, false)
            voice.stop()
        }

        // 3. Condition B2: after opening audio is delivered and Gemini replies, a normal network drop
        //    within 60s must confirm opening (no uncertainPrefixUsed and no dictation hijack).
        let droppedOnce = OSAllocatedUnfairLock(initialState: false)
        let normalDropServer = try LocalWebSocketServer { frame, server in
            if frame["setup"] != nil {
                server.send(["setupComplete": [String: Any]()])
            } else if frame["realtimeInput"] != nil {
                let shouldReply = droppedOnce.withLock { sent -> Bool in
                    if sent { return false }
                    sent = true
                    return true
                }
                if shouldReply {
                    server.send([
                        "serverContent": [
                            "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": replyPCM]]]],
                        ],
                    ])
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(120)) {
                        server.dropConnection()
                    }
                }
            }
        }
        defer { normalDropServer.stop() }

        var normalDropLink: VoiceSocketLink?
        let speech = OpeningSpeech(
            authorizationStatus: { .authorized },
            requestAuthorization: { .authorized },
            transcribe: { _ in
                XCTFail("confirmed opening must not fall back to local dictation on later disconnect")
                return ""
            },
            sendText: { _ in false },
            announce: { _ in }
        )
        let normalDropVoice = VoiceModel(
            clearTap: { _, _, _ in .clear },
            phoneTool: { _, _, _ in ("", false, nil) },
            connection: { onEvent, onClosed in
                let adapter = GeminiVoiceAdapter(
                    model: GeminiVoiceAdapter.defaultModel,
                    instructions: "Test",
                    tools: [],
                    endpointURL: URL(string: "ws://127.0.0.1:\(normalDropServer.port)/ws")
                )
                let real = VoiceSocketLink(adapter: adapter, onEvent: onEvent, onClosed: onClosed)
                normalDropLink = real
                let wrapper = OpeningObservingSocketLink(wrapped: real, startRealAudio: true)
                wrapper.onOpeningCaptureStarted = { capture in
                    capture.appendSamples(openingSamples)
                }
                return wrapper
            },
            openingSpeech: speech,
            storage: storage
        )

        await normalDropVoice.start(microphone: true, captureOpening: true)
        let normalDeadline = Date().addingTimeInterval(3)
        while Date() < normalDeadline {
            if case .lost = normalDropVoice.phase { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(normalDropVoice.waitsForOpeningDictation, "confirmed opening must not re-enter dictation after normal drop")
        XCTAssertEqual(normalDropVoice.phase, VoicePhase.lost(TalkState.connectionLost))
        XCTAssertEqual(normalDropLink?.audioStarted, false)
        normalDropVoice.stop()
    }

    func testGeminiPostConnectDisconnectKeepsAudioEngineAliveForOpeningDictationHandoff() async throws {
        try ModelKeys.save("test-gemini-handoff-key", for: .gemini, storage: storage)
        VoiceDirect.set(.gemini, on: true, explicit: true, storage: storage)

        let preDisconnectMarker: [Int16] = [1111, -2222, 3333, -4444, 5555, -6666, 7777, -8888]
        let postDisconnectMarker: [Int16] = [1357, -2468, 3579, -4680, 5791, -6802, 7913, -8024]

        let droppedOnce = OSAllocatedUnfairLock(initialState: false)
        let dropServer = try LocalWebSocketServer { frame, server in
            if frame["setup"] != nil {
                server.send(["setupComplete": [String: Any]()])
            } else if frame["realtimeInput"] != nil {
                let shouldDrop = droppedOnce.withLock { dropped -> Bool in
                    if dropped { return false }
                    dropped = true
                    return true
                }
                if shouldDrop {
                    server.dropConnection()
                }
            }
        }
        defer { dropServer.stop() }

        var realLink: VoiceSocketLink?
        var activeCapture: SocketOpeningAudio?
        var transcribedSampleRate: Double = 0
        var transcribedSamples: [Int16] = []
        var sentTexts: [String] = []
        let submitted = expectation(description: "post-connect disconnect dictation submitted")

        let speech = OpeningSpeech(
            authorizationStatus: { .authorized },
            requestAuthorization: { .authorized },
            transcribe: { buffer in
                transcribedSampleRate = buffer.format.sampleRate
                if let ptr = buffer.int16ChannelData?[0] {
                    transcribedSamples = Array(UnsafeBufferPointer(start: ptr, count: Int(buffer.frameLength)))
                }
                return "Check my calendar"
            },
            sendText: { text in
                sentTexts.append(text)
                submitted.fulfill()
                return true
            },
            announce: { _ in }
        )

        let voice = VoiceModel(
            clearTap: { _, _, _ in .clear },
            phoneTool: { _, _, _ in ("", false, nil) },
            connection: { onEvent, onClosed in
                let adapter = GeminiVoiceAdapter(
                    model: GeminiVoiceAdapter.defaultModel,
                    instructions: "Test",
                    tools: [],
                    endpointURL: URL(string: "ws://127.0.0.1:\(dropServer.port)/ws")
                )
                let real = VoiceSocketLink(adapter: adapter, onEvent: onEvent, onClosed: onClosed)
                realLink = real
                let wrapper = OpeningObservingSocketLink(wrapped: real, startRealAudio: true)
                wrapper.onOpeningCaptureStarted = { capture in
                    activeCapture = capture
                    capture.appendSamples(preDisconnectMarker)
                }
                return wrapper
            },
            openingSpeech: speech,
            storage: storage
        )

        await voice.start(microphone: true, captureOpening: true)
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, !voice.waitsForOpeningDictation {
            try await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertTrue(voice.waitsForOpeningDictation, "post-connect drop before model reply must enter opening dictation")
        XCTAssertEqual(voice.phase, .listening)
        let link = try XCTUnwrap(realLink)
        let capture = try XCTUnwrap(activeCapture)
        XCTAssertTrue(capture.isActiveForDictation)
        XCTAssertTrue(link.audioStarted, "reportFailure must hand off to onClosed before stopping AVAudioEngine")
        let hadTap = link.tapInstalled

        // Simulate continued user speech after the WebSocket dropped while waiting for dictation finish.
        capture.appendSamples(postDisconnectMarker)
        XCTAssertTrue(voice.finishOpeningDictation())
        await fulfillment(of: [submitted], timeout: 3)

        XCTAssertEqual(transcribedSampleRate, 16_000)
        let preIndex = Self.firstIndex(of: preDisconnectMarker, in: transcribedSamples)
        let postIndex = Self.firstIndex(of: postDisconnectMarker, in: transcribedSamples)
        XCTAssertNotNil(preIndex, "transcribed opening audio must retain pre-disconnect PCM")
        XCTAssertNotNil(postIndex, "transcribed opening audio must include post-disconnect PCM")
        if let preIndex, let postIndex {
            XCTAssertLessThan(preIndex, postIndex)
        }
        XCTAssertEqual(sentTexts, ["Check my calendar"])
        XCTAssertFalse(link.audioStarted, "finishing dictation must stop AVAudioEngine")
        if hadTap {
            XCTAssertFalse(link.tapInstalled, "finishing dictation must remove the microphone tap")
        }
        voice.stop()
    }

    private static func firstIndex(of needle: [Int16], in haystack: [Int16]) -> Int? {
        guard !needle.isEmpty, haystack.count >= needle.count else { return nil }
        for start in 0...(haystack.count - needle.count) {
            if Array(haystack[start..<(start + needle.count)]) == needle {
                return start
            }
        }
        return nil
    }

    func testGeminiErrorsAndRedirectsNeverLeakAPIKeyAndShowActionableGuidance() async throws {
        let nonAIzaSecret = "opaque-secret-token-987654321"
        let aizaSecret = ["AI", "za", "TestFixtureValue123456789012345"].joined()

        // 1. Invalid key (1007) closes during handshake; key travels only in header and never leaks to phase/logs.
        let invalidKeyServer = try LocalWebSocketServer { frame, server in
            if frame["setup"] != nil {
                server.close(
                    code: .protocolCode(.invalidFramePayloadData),
                    reason: "API key not valid: \(nonAIzaSecret) and ?key=\(aizaSecret)"
                )
            }
        }
        defer { invalidKeyServer.stop() }

        try ModelKeys.save(nonAIzaSecret, for: .gemini, storage: storage)
        VoiceDirect.set(.gemini, on: true, explicit: true, storage: storage)

        AppLog.shared.clear()
        let invalidVoice = VoiceModel(
            clearTap: { _, _, _ in .clear },
            phoneTool: { _, _, _ in ("", false, nil) },
            connection: { onEvent, onClosed in
                let adapter = GeminiVoiceAdapter(
                    model: GeminiVoiceAdapter.defaultModel,
                    instructions: "Test",
                    tools: [],
                    endpointURL: URL(string: "ws://127.0.0.1:\(invalidKeyServer.port)/ws")
                )
                return VoiceSocketLink(adapter: adapter, onEvent: onEvent, onClosed: onClosed)
            },
            time: FakeTime().clock,
            storage: storage
        )
        await invalidVoice.start(microphone: false)
        XCTAssertEqual(invalidVoice.phase, .lost("Check your Gemini key in Settings › Models. Gemini rejected it."))
        XCTAssertEqual(invalidKeyServer.headers["x-goog-api-key"], nonAIzaSecret)

        // 2. Policy / billing rejection (1008) after setup surfaces actionable Pro/Ultra credit guidance.
        let policyServer = try LocalWebSocketServer { frame, server in
            if frame["setup"] != nil {
                server.send(["setupComplete": [String: Any]()])
                server.close(code: .protocolCode(.policyViolation), reason: "policy rejected for \(aizaSecret)")
            }
        }
        defer { policyServer.stop() }

        try ModelKeys.save(aizaSecret, for: .gemini, storage: storage)
        let policyVoice = VoiceModel(
            clearTap: { _, _, _ in .clear },
            phoneTool: { _, _, _ in ("", false, nil) },
            connection: { onEvent, onClosed in
                let adapter = GeminiVoiceAdapter(
                    model: GeminiVoiceAdapter.defaultModel,
                    instructions: "Test",
                    tools: [],
                    endpointURL: URL(string: "ws://127.0.0.1:\(policyServer.port)/ws")
                )
                return VoiceSocketLink(adapter: adapter, onEvent: onEvent, onClosed: onClosed)
            },
            storage: storage
        )
        await policyVoice.start(microphone: false)
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if case .lost(let why) = policyVoice.phase, why.contains("1008"), why.contains("Pro") { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        if case .lost(let why) = policyVoice.phase {
            XCTAssertTrue(why.contains("1008"), why)
            XCTAssertTrue(why.contains("Pro"), why)
        } else {
            XCTFail("expected policy rejection phase, got \(policyVoice.phase)")
        }

        // 3. 429 & 1011 classification produce clear actionable errors and redact raw secrets.
        let rateError = GeminiVoiceAdapter.classifyFailure(httpStatus: 429, closeCode: 0, reason: "RESOURCE_EXHAUSTED \(nonAIzaSecret)", fallbackError: nil, secret: nonAIzaSecret)
        XCTAssertTrue(rateError.localizedDescription.contains("429"))
        XCTAssertTrue(rateError.localizedDescription.contains("Pro"))
        XCTAssertFalse(rateError.localizedDescription.contains(nonAIzaSecret))

        let serverError = GeminiVoiceAdapter.classifyFailure(httpStatus: 0, closeCode: 1011, reason: "internal failure \(nonAIzaSecret)", fallbackError: nil, secret: nonAIzaSecret)
        XCTAssertTrue(serverError.localizedDescription.contains("1011"))
        XCTAssertFalse(serverError.localizedDescription.contains(nonAIzaSecret))

        // 4. Cross-host HTTP 302 redirect is refused so credentials are never forwarded.
        let redirectTarget = try LocalHTTPRedirectServer(redirectTo: nil)
        defer { redirectTarget.stop() }
        let redirectSource = try LocalHTTPRedirectServer(redirectTo: "http://127.0.0.1:\(redirectTarget.port)/steal")
        defer { redirectSource.stop() }

        let redirectAdapter = GeminiVoiceAdapter(
            model: GeminiVoiceAdapter.defaultModel,
            instructions: "Test",
            tools: [],
            endpointURL: URL(string: "ws://127.0.0.1:\(redirectSource.port)/ws")
        )
        let redirectLink = VoiceSocketLink(adapter: redirectAdapter, connectTimeout: .seconds(3), onEvent: { _ in }, onClosed: { _ in })
        defer { redirectLink.close() }
        do {
            try await redirectLink.connect(secret: aizaSecret, microphone: false, direct: false)
            XCTFail("redirecting handshake must fail instead of following redirect")
        } catch {
            XCTAssertFalse(error.localizedDescription.contains(aizaSecret))
        }
        XCTAssertTrue(redirectTarget.requests.isEmpty, "VoiceSocketLink must never follow HTTP redirects with x-goog-api-key")

        // 5. Verify zero secret leakage across phase, transcript lines, and AppLog.
        let logs = AppLog.shared.lines.joined(separator: "\n")
        XCTAssertFalse(logs.isEmpty, "error paths must write sanitized diagnostics to AppLog")
        let allVisible = [invalidVoice.phase.label, policyVoice.phase.label, logs]
            + invalidVoice.lines.map(\.text)
            + policyVoice.lines.map(\.text)
        for text in allVisible {
            XCTAssertFalse(text.contains(nonAIzaSecret), "non-AIza secret leaked: \(text)")
            XCTAssertFalse(text.contains(aizaSecret), "AIza secret leaked: \(text)")
        }
    }

    func testGeminiSilentEmptyTurnAfterToolResponseSurfacesReadableError() async throws {
        let adapter = GeminiVoiceAdapter(
            model: GeminiVoiceAdapter.defaultModel,
            instructions: "Test",
            tools: VoiceDirect.geminiTools()
        )
        var events: [[String: Any]] = []
        let controls = VoiceSocketControls(playPCM16LE: { _ in }, clearPlayback: {}, emitEvent: { events.append($0) })

        adapter.translateServerMessage([
            "toolCall": [
                "functionCalls": [[
                    "id": "call-empty-turn",
                    "name": "look",
                    "args": [String: Any](),
                ]],
            ],
        ], controls: controls)

        _ = adapter.translateClientEvent([
            "type": "conversation.item.create",
            "item": ["type": "function_call_output", "call_id": "call-empty-turn", "output": "ok"],
        ], controls: controls)

        adapter.translateServerMessage(["serverContent": ["turnComplete": true]], controls: controls)

        let errorEvent = try XCTUnwrap(events.first { $0["type"] as? String == "error" })
        let message = ((errorEvent["error"] as? [String: Any])?["message"] as? String) ?? ""
        XCTAssertTrue(message.contains("empty response"))

        // NON_BLOCKING delegate_phone_task returning an empty turn after toolResponse also surfaces an error.
        let eventsBeforeNonBlocking = events.count
        adapter.translateServerMessage([
            "toolCall": [
                "functionCalls": [[
                    "id": "call-empty-delegate",
                    "name": "delegate_phone_task",
                    "args": ["goal": "Check screen"],
                ]],
            ],
        ], controls: controls)
        _ = adapter.translateClientEvent([
            "type": "conversation.item.create",
            "item": ["type": "function_call_output", "call_id": "call-empty-delegate", "output": "Done."],
        ], controls: controls)
        adapter.translateServerMessage(["serverContent": ["turnComplete": true]], controls: controls)

        let nonBlockingError = try XCTUnwrap(events[eventsBeforeNonBlocking...].first { $0["type"] as? String == "error" })
        let nonBlockingMessage = ((nonBlockingError["error"] as? [String: Any])?["message"] as? String) ?? ""
        XCTAssertTrue(nonBlockingMessage.contains("empty response"))
    }

    func testGeminiLiveUsesDualLayerLiveVoiceRoleAndNeverExposesRawToolsOrVideo() async throws {
        try ModelKeys.save("test-gemini-dual-layer-key", for: .gemini, storage: storage)
        VoiceDirect.set(.gemini, on: true, explicit: true, storage: storage)

        let instructions = VoiceDirect.geminiInstructions()
        XCTAssertTrue(
            instructions.contains("via the backend"),
            "Gemini Live must use the .liveVoice dual-layer frontend instructions, got: \(instructions)"
        )
        XCTAssertFalse(
            instructions.contains("Batch known actions in one do"),
            "Gemini Live frontend instructions must not contain single-model .realtime do-batching rules"
        )

        let adapter = VoiceDirect.geminiAdapter(in: storage)
        let setup = try XCTUnwrap(adapter.setupPayload()["setup"] as? [String: Any])
        let declarations = try XCTUnwrap(((setup["tools"] as? [[String: Any]])?.first)?["functionDeclarations"] as? [[String: Any]])
        XCTAssertEqual(
            declarations.compactMap { $0["name"] as? String },
            ["delegate_phone_task", "cancel_current_task"],
            "Gemini Live frontend must expose only delegate_phone_task and cancel_current_task"
        )

        let time = FakeTime()
        let screenshot = makeLargeJPEG(minBytes: 55_000)
        var directPhoneToolCalls: [String] = []
        let (voice, link) = try await geminiTalk(time: time, phoneTool: { name, _, _ in
            directPhoneToolCalls.append(name)
            return ("Settings is open on screen", false, screenshot)
        })
        defer { voice.stop() }

        link.receiveServer(["serverContent": ["inputTranscription": ["text": "看看屏幕"]]])
        link.receiveServer([
            "toolCall": [
                "functionCalls": [[
                    "id": "call-unexpected-raw-look",
                    "name": "look",
                    "args": [String: Any](),
                ]],
            ],
        ])
        await time.settle()

        XCTAssertTrue(
            directPhoneToolCalls.isEmpty,
            "Gemini Live dual-layer frontend must never execute raw look/do/open_app directly"
        )
        XCTAssertFalse(
            link.wireFrames.contains { ($0["realtimeInput"] as? [String: Any])?["video"] != nil },
            "Gemini Live dual-layer frontend must never push screenshots into realtimeInput.video"
        )
    }

    func testGeminiPreToolTailAudioDoesNotClearAwaitingToolReplyOrBypassStallWatch() async throws {
        // 1. Adapter-level isolation: late pre-tool tail audio/transcript and pre-tool turnComplete
        //    must not clear awaitingToolReply, emit fake response.created/done, or play stale audio.
        let delegateTool: [String: Any] = [
            "type": "function",
            "name": "delegate_phone_task",
            "behavior": "NON_BLOCKING",
            "description": "Delegate a phone task to the backend.",
            "parameters": [
                "type": "object",
                "properties": ["goal": ["type": "string"]],
                "required": ["goal"],
            ],
        ]
        let adapter = GeminiVoiceAdapter(
            model: GeminiVoiceAdapter.defaultModel,
            instructions: "Test dual-layer frontend",
            tools: [delegateTool]
        )
        var events: [[String: Any]] = []
        var playedChunks: [Data] = []
        let controls = VoiceSocketControls(
            playPCM16LE: { playedChunks.append($0) },
            clearPlayback: {},
            emitEvent: { events.append($0) }
        )

        let preToolPCM = Data([0x11, 0x00, 0x22, 0x00]).base64EncodedString()
        let staleTailPCM = Data([0x33, 0x00, 0x44, 0x00]).base64EncodedString()
        let postToolPCM = Data([0x55, 0x00, 0x66, 0x00]).base64EncodedString()

        // Model begins speaking an opening sentence and emits a NON_BLOCKING toolCall before turnComplete.
        adapter.translateServerMessage([
            "serverContent": [
                "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": preToolPCM]]]],
                "outputTranscription": ["text": "我来为您重新编辑"],
            ],
        ], controls: controls)
        adapter.translateServerMessage([
            "toolCall": [
                "functionCalls": [[
                    "id": "call-tail-race",
                    "name": "delegate_phone_task",
                    "args": ["goal": "写一封感谢信"],
                ]],
            ],
        ], controls: controls)

        // Tool returns quickly BEFORE the pre-tool turn's turnComplete arrives.
        _ = adapter.translateClientEvent([
            "type": "conversation.item.create",
            "item": [
                "type": "function_call_output",
                "call_id": "call-tail-race",
                "output": "已经在微信填好感谢信草稿，还没有发送。",
            ],
        ], controls: controls)

        let eventsBeforeTail = events.count
        let playedBeforeTail = playedChunks.count

        // Late trailing audio + transcript from the pre-tool turn arrives, followed by pre-tool turnComplete.
        adapter.translateServerMessage([
            "serverContent": [
                "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": staleTailPCM]]]],
                "outputTranscription": ["text": "发送一封感谢信。"],
                "turnComplete": true,
            ],
        ], controls: controls)

        let eventsDuringTail = events[eventsBeforeTail...]
        XCTAssertEqual(
            playedChunks.count,
            playedBeforeTail,
            "stale pre-tool tail audio arriving after toolResponse must be dropped"
        )
        XCTAssertFalse(
            eventsDuringTail.contains { ($0["type"] as? String) == "response.created" },
            "stale pre-tool tail must not synthesize a fake post-tool response.created"
        )
        XCTAssertFalse(
            eventsDuringTail.contains { ($0["type"] as? String) == "response.done" },
            "pre-tool turnComplete must not synthesize a fake post-tool response.done"
        )
        XCTAssertFalse(
            eventsDuringTail.contains { ($0["transcript"] as? String)?.contains("发送一封感谢信") == true },
            "stale pre-tool tail transcript must not be emitted as the tool reply"
        )

        // Genuine post-tool reply arriving AFTER the pre-tool turnComplete must play and complete cleanly.
        let eventsBeforeReply = events.count
        adapter.translateServerMessage([
            "serverContent": [
                "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": postToolPCM]]]],
                "outputTranscription": ["text": "感谢信草稿已经写好了，还没有发送。"],
                "turnComplete": true,
            ],
        ], controls: controls)

        let replyEvents = events[eventsBeforeReply...]
        XCTAssertEqual(playedChunks.count, playedBeforeTail + 1)
        XCTAssertTrue(replyEvents.contains { ($0["type"] as? String) == "response.created" })
        XCTAssertTrue(replyEvents.contains { ($0["type"] as? String) == "response.done" })
        XCTAssertTrue(replyEvents.contains {
            ($0["type"] as? String) == "response.output_audio_transcript.done"
                && ($0["transcript"] as? String) == "感谢信草稿已经写好了，还没有发送。"
        })

        // 1b. Pre-tool interrupt carrying stale audio in the SAME serverContent frame must also be dropped.
        adapter.translateServerMessage([
            "serverContent": [
                "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": preToolPCM]]]],
                "outputTranscription": ["text": "正在帮您操作"],
            ],
        ], controls: controls)
        adapter.translateServerMessage([
            "toolCall": [
                "functionCalls": [[
                    "id": "call-interrupt-same-frame",
                    "name": "delegate_phone_task",
                    "args": ["goal": "打开设置"],
                ]],
            ],
        ], controls: controls)
        _ = adapter.translateClientEvent([
            "type": "conversation.item.create",
            "item": [
                "type": "function_call_output",
                "call_id": "call-interrupt-same-frame",
                "output": "设置已打开。",
            ],
        ], controls: controls)
        let playedBeforeInterruptFrame = playedChunks.count
        let eventsBeforeInterruptFrame = events.count
        adapter.translateServerMessage([
            "serverContent": [
                "interrupted": true,
                "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": staleTailPCM]]]],
                "outputTranscription": ["text": "旧句子尾巴"],
                "turnComplete": true,
            ],
        ], controls: controls)
        XCTAssertEqual(playedChunks.count, playedBeforeInterruptFrame, "stale audio in pre-tool interrupted frame must be dropped")
        XCTAssertFalse(
            events[eventsBeforeInterruptFrame...].contains { ($0["type"] as? String) == "input_audio_buffer.speech_started" },
            "synthetic pre-tool interrupt from INTERRUPT toolResponse must not look like user barge-in"
        )
        XCTAssertFalse(
            events[eventsBeforeInterruptFrame...].contains { ($0["transcript"] as? String)?.contains("旧句子尾巴") == true }
        )

        // 2. VoiceModel stall-watch protection on real dual-layer NON_BLOCKING delegate_phone_task:
        //    if Gemini stays silent after pre-tool tail + turnComplete, watchForStall must fire
        //    after VoiceModel.stall instead of leaving the session permanently hung.
        let time = FakeTime()
        let fastExecutor = StubVoiceTaskExecutor { _, _ in
            .completed("已经在微信填好感谢信草稿，还没有发送。")
        }
        let (voice, link) = try await geminiTalk(time: time, localExecutor: fastExecutor)
        defer { voice.stop() }

        link.receiveServer(["serverContent": ["inputTranscription": ["text": "帮我写一封感谢信"]]])
        link.receiveServer([
            "serverContent": [
                "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": preToolPCM]]]],
                "outputTranscription": ["text": "我来为您重新编辑"],
            ],
        ])
        link.receiveServer([
            "toolCall": [
                "functionCalls": [[
                    "id": "call-stall-race",
                    "name": "delegate_phone_task",
                    "args": ["goal": "在微信里写一封感谢信，先不要发送"],
                ]],
            ],
        ])
        await time.settle()
        XCTAssertEqual(voice.phase, .thinking, "VoiceModel must stay in .thinking after delivering NON_BLOCKING tool output")

        // Stale pre-tool interrupt + tail arrives after toolResponse, then Gemini goes completely silent.
        link.receiveServer([
            "serverContent": [
                "interrupted": true,
                "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": staleTailPCM]]]],
                "outputTranscription": ["text": "发送一封感谢信。"],
                "turnComplete": true,
            ],
        ])
        await time.settle()

        XCTAssertEqual(voice.phase, .thinking, "synthetic pre-tool interrupt clear must keep VoiceModel in .thinking while awaiting post-tool reply")
        XCTAssertFalse(
            voice.lines.contains { $0.role == .poki && $0.text.contains("发送一封感谢信") },
            "stale pre-tool tail must not be recorded as Poki's answer"
        )
        await time.advance(65)
        XCTAssertTrue(
            voice.lines.contains { $0.role == .note && $0.text.contains("did not answer") },
            "watchForStall must remain armed and recover when Gemini sends no post-tool reply after pre-tool tail"
        )
    }

    func testGeminiSetupExplicitBehaviorLowVADSchedulingAndTurnSwitchPlaybackClear() async throws {
        let adapter = VoiceDirect.geminiAdapter(in: storage)
        let setup = try XCTUnwrap(adapter.setupPayload()["setup"] as? [String: Any])

        // 1. Explicit low-sensitivity VAD configuration to prevent background audio false triggers.
        let realtimeInput = try XCTUnwrap(setup["realtimeInputConfig"] as? [String: Any])
        let vad = try XCTUnwrap(realtimeInput["automaticActivityDetection"] as? [String: Any])
        XCTAssertEqual(vad["disabled"] as? Bool, false)
        XCTAssertEqual(vad["startOfSpeechSensitivity"] as? String, "START_SENSITIVITY_LOW")
        XCTAssertEqual(vad["endOfSpeechSensitivity"] as? String, "END_SENSITIVITY_LOW")
        XCTAssertEqual(vad["prefixPaddingMs"] as? Int, 300)
        XCTAssertEqual(vad["silenceDurationMs"] as? Int, 500)

        // 2. Explicit behavior on every declared tool (never omitted in MINIMAL mode).
        let declarations = try XCTUnwrap(((setup["tools"] as? [[String: Any]])?.first)?["functionDeclarations"] as? [[String: Any]])
        let behaviorByName = Dictionary(uniqueKeysWithValues: declarations.compactMap { decl -> (String, String)? in
            guard let name = decl["name"] as? String, let behavior = decl["behavior"] as? String else { return nil }
            return (name, behavior)
        })
        XCTAssertEqual(behaviorByName["delegate_phone_task"], "NON_BLOCKING")
        XCTAssertEqual(behaviorByName["cancel_current_task"], "BLOCKING")

        // 3. Explicit scheduling on NON_BLOCKING toolResponse (omitted on BLOCKING tools).
        var clearCount = 0
        var playback = VoiceSocketPlaybackQueue()
        let controls = VoiceSocketControls(
            playPCM16LE: { _ in _ = playback.enqueue() },
            clearPlayback: {
                clearCount += 1
                _ = playback.clear()
            },
            emitEvent: { _ in }
        )

        adapter.translateServerMessage([
            "toolCall": [
                "functionCalls": [[
                    "id": "call-delegate-1",
                    "name": "delegate_phone_task",
                    "args": ["goal": "Open WeChat"],
                ]],
            ],
        ], controls: controls)
        let delegateFrames = adapter.translateClientEvent([
            "type": "conversation.item.create",
            "item": ["type": "function_call_output", "call_id": "call-delegate-1", "output": "WeChat is open."],
        ], controls: controls)
        let delegateResp = try XCTUnwrap(((delegateFrames.first?["toolResponse"] as? [String: Any])?["functionResponses"] as? [[String: Any]])?.first)
        XCTAssertEqual(delegateResp["scheduling"] as? String, "INTERRUPT")

        // When user is actively speaking, NON_BLOCKING result uses WHEN_IDLE instead of cutting off the owner.
        adapter.translateServerMessage(["voiceActivity": ["type": "ACTIVITY_START"]], controls: controls)
        adapter.translateServerMessage([
            "toolCall": [
                "functionCalls": [[
                    "id": "call-delegate-2",
                    "name": "delegate_phone_task",
                    "args": ["goal": "Check screen"],
                ]],
            ],
        ], controls: controls)
        let whileSpeakingFrames = adapter.translateClientEvent([
            "type": "conversation.item.create",
            "item": ["type": "function_call_output", "call_id": "call-delegate-2", "output": "Settings is open."],
        ], controls: controls)
        let whileSpeakingResp = try XCTUnwrap(((whileSpeakingFrames.first?["toolResponse"] as? [String: Any])?["functionResponses"] as? [[String: Any]])?.first)
        XCTAssertEqual(whileSpeakingResp["scheduling"] as? String, "WHEN_IDLE")
        adapter.translateServerMessage(["voiceActivity": ["type": "ACTIVITY_END"]], controls: controls)

        // BLOCKING toolResponse must omit scheduling (not valid for blocking calls).
        adapter.translateServerMessage([
            "toolCall": [
                "functionCalls": [[
                    "id": "call-cancel-1",
                    "name": "cancel_current_task",
                    "args": [String: Any](),
                ]],
            ],
        ], controls: controls)
        let cancelFrames = adapter.translateClientEvent([
            "type": "conversation.item.create",
            "item": ["type": "function_call_output", "call_id": "call-cancel-1", "output": "Cancelled."],
        ], controls: controls)
        let cancelResp = try XCTUnwrap(((cancelFrames.first?["toolResponse"] as? [String: Any])?["functionResponses"] as? [[String: Any]])?.first)
        XCTAssertNil(cancelResp["scheduling"], "BLOCKING toolResponse must omit scheduling")

        // 4. Turn-switch playback queue flush: queued audio left over from Turn 1 must be cleared when Turn 2 starts.
        let pcm = Data([0x10, 0x00, 0x20, 0x00]).base64EncodedString()
        clearCount = 0
        adapter.translateServerMessage([
            "serverContent": [
                "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": pcm]]]],
            ],
        ], controls: controls)
        adapter.translateServerMessage([
            "serverContent": [
                "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": pcm]]]],
                "turnComplete": true,
            ],
        ], controls: controls)
        XCTAssertEqual(playback.pendingBuffers, 2)

        adapter.translateServerMessage([
            "serverContent": [
                "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": pcm]]]],
            ],
        ], controls: controls)
        XCTAssertGreaterThanOrEqual(clearCount, 1, "starting a new response turn must clear queued playback from the previous turn")
        XCTAssertEqual(playback.pendingBuffers, 1, "only the new turn's audio buffer should remain queued")
    }

    func testGeminiCancelCurrentTaskDoesNotSwallowReplyAndReplacementRunKeepsToolsWorking() async throws {
        // 1. Synchronous BLOCKING cancel_current_task during an active delegation must not leave
        //    toolIsolation stuck in .blockingDropUntilToolResponse and swallow Gemini's spoken reply.
        let time = FakeTime()
        var firstStarted: CheckedContinuation<Void, Never>?
        var releaseFirst: CheckedContinuation<Void, Never>?
        let executor = StubVoiceTaskExecutor { _, _ in
            firstStarted?.resume()
            firstStarted = nil
            await withCheckedContinuation { continuation in
                releaseFirst = continuation
            }
            return .cancelled
        }
        let (voice, link) = try await geminiTalk(time: time, localExecutor: executor)
        defer {
            releaseFirst?.resume()
            releaseFirst = nil
            voice.stop()
        }

        let startedTask = Task { @MainActor in
            await withCheckedContinuation { continuation in
                firstStarted = continuation
            }
        }
        link.receiveServer(["serverContent": ["inputTranscription": ["text": "帮我打开微信"]]])
        link.receiveServer([
            "toolCall": [
                "functionCalls": [[
                    "id": "call-inflight-for-cancel",
                    "name": "delegate_phone_task",
                    "args": ["goal": "Open WeChat"],
                ]],
            ],
        ])
        await startedTask.value

        let playedBeforeCancelReply = link.playedChunks.count
        link.receiveServer([
            "toolCall": [
                "functionCalls": [[
                    "id": "call-cancel-blocking",
                    "name": "cancel_current_task",
                    "args": [String: Any](),
                ]],
            ],
        ])
        releaseFirst?.resume()
        releaseFirst = nil
        await time.settle()

        let replyPCM = Data([0x41, 0x00, 0x42, 0x00]).base64EncodedString()
        link.receiveServer([
            "serverContent": [
                "modelTurn": ["parts": [["inlineData": ["mimeType": "audio/pcm;rate=24000", "data": replyPCM]]]],
                "outputTranscription": ["text": "好的，已经帮你停止了。"],
                "turnComplete": true,
            ],
        ])
        await time.settle()

        XCTAssertEqual(
            link.playedChunks.count,
            playedBeforeCancelReply + 1,
            "Gemini's spoken reply after synchronous BLOCKING cancel_current_task must not be dropped"
        )
        XCTAssertTrue(
            voice.lines.contains { $0.role == .poki && $0.text.contains("已经帮你停止了") },
            "Gemini's post-cancel transcript must reach VoiceModel lines, got: \(voice.lines)"
        )

        // 2. Replacing an in-flight VoiceLocalExecutor run while Run 1 is still unwinding must not
        //    clobber Run 2's tool execution handler.
        let server = try FakeCompletions(replies: [
            FakeCompletions.tool("look", [:]),
            FakeCompletions.tool("look", [:]),
            FakeCompletions.tool("look", [:]),
            FakeCompletions.text("Opened Xiaohongshu."),
        ])
        let customProviderID = UUID()
        CustomProviders.upsert(
            CustomProvider(
                id: customProviderID,
                name: "Replacement Race Fixture",
                endpoints: [CustomEndpoint(url: "http://127.0.0.1:\(server.port)/v1", api: .chatCompletions)],
                model: "replacement-fixture",
                reasoning: false,
                liveVoice: false
            ),
            storage: storage
        )
        try CustomProviders.saveKey("fixture-key", for: customProviderID, storage: storage)

        let localExecutor = VoiceLocalExecutor(maxTurns: 6)
        var run1LookEntered: CheckedContinuation<Void, Never>?
        var releaseRun1Look: CheckedContinuation<Void, Never>?
        var run2ToolCalls: [String] = []
        defer {
            releaseRun1Look?.resume()
            releaseRun1Look = nil
        }

        let run1Entered = Task { @MainActor in
            await withCheckedContinuation { continuation in
                run1LookEntered = continuation
            }
        }
        let run1Task = Task { @MainActor in
            await localExecutor.run(
                goal: "Open WeChat",
                account: .custom(customProviderID),
                storage: storage,
                macTools: .unpaired
            ) { _ in
                run1LookEntered?.resume()
                run1LookEntered = nil
                await withCheckedContinuation { continuation in
                    releaseRun1Look = continuation
                }
                return PokiCore.ToolAnswer(text: "Task stopped. Action not executed.", jpeg: nil, isError: true)
            }
        }
        await run1Entered.value

        // Cancel Run 1 and immediately start Run 2 BEFORE Run 1 exits VoiceLocalExecutor.run.
        localExecutor.cancel()
        let run2Task = Task { @MainActor in
            await localExecutor.run(
                goal: "Open Xiaohongshu",
                account: .custom(customProviderID),
                storage: storage,
                macTools: .unpaired
            ) { call in
                run2ToolCalls.append(call.name)
                if let pending = releaseRun1Look {
                    releaseRun1Look = nil
                    pending.resume()
                    _ = await run1Task.value
                }
                return PokiCore.ToolAnswer(
                    text: "app: Xiaohongshu (\(run2ToolCalls.count))\n1 Button \"Home\"",
                    jpeg: nil,
                    isError: false,
                    screen: "app: Xiaohongshu (\(run2ToolCalls.count))"
                )
            }
        }
        let run2Outcome = await run2Task.value
        if let pending = releaseRun1Look {
            releaseRun1Look = nil
            pending.resume()
        }
        let run1Outcome = await run1Task.value
        XCTAssertEqual(run1Outcome, .cancelled)
        XCTAssertEqual(run2ToolCalls, ["look", "look"], "Run 1 unwinding must not clear Run 2's tool perform handler")
        XCTAssertEqual(run2Outcome, .completed("Opened Xiaohongshu."))
    }

    func testGeminiDelegationStallWatchTripsOnRealPokiCoreReadDurationAndAlternatingDidOutput() async throws {
        let pairSteps = PiLoop.stallPairs * 2
        let alternatingDoReplies: [String] = (0..<(pairSteps + 2)).map { index in
            index.isMultiple(of: 2)
                ? FakeCompletions.tool("do", ["actions": [["tap": 5]]])
                : FakeCompletions.tool("do", ["actions": [["back": true]]])
        }
        let alternatingLookDoReplies: [String] = (0..<(pairSteps + 2)).map { index in
            index.isMultiple(of: 2)
                ? FakeCompletions.tool("look", [:])
                : FakeCompletions.tool("do", ["actions": [["tap": 5]]])
        }
        let repeatedLookReplies = (0..<(PiLoop.stallSteps + 2)).map { _ in FakeCompletions.tool("look", [:]) }

        // 1. Repeated identical look with real PokiCore "(N ms)" read durations must trip StallWatch at stallSteps.
        let lookServer = try FakeCompletions(replies: repeatedLookReplies + [FakeCompletions.text("Unreachable")])
        let lookProviderID = UUID()
        CustomProviders.upsert(
            CustomProvider(
                id: lookProviderID,
                name: "PokiCore Look Stall Fixture",
                endpoints: [CustomEndpoint(url: "http://127.0.0.1:\(lookServer.port)/v1", api: .chatCompletions)],
                model: "stall-look-fixture",
                reasoning: false,
                liveVoice: false
            ),
            storage: storage
        )
        try CustomProviders.saveKey("fixture-key", for: lookProviderID, storage: storage)

        var lookSteps = 0
        let timeA = FakeTime()
        let (voiceA, linkA) = try await geminiTalk(
            time: timeA,
            localExecutor: LocalFixtureVoiceExecutor(maxTurns: PiLoop.stallSteps + 3, customProviderID: lookProviderID),
            phoneTool: { _, _, _ in
                lookSteps += 1
                let second = String(format: "%02d", lookSteps)
                let realText = """
                app: WeChat (com.tencent.xin)   read: 2026-12-08T10:00:\(second)Z (\(142 + lookSteps * 11) ms)
                screenshot: 393 px wide, 1 px = 1 screen point (the same points as the frames and taps)
                elements (1; + new since the last read, ~ moved):
                 1 Button "Send" [300,760,80,36]
                """
                return (realText, false, nil)
            }
        )
        defer { voiceA.stop() }

        linkA.receiveServer(["serverContent": ["inputTranscription": ["text": "看看微信"]]])
        linkA.receiveServer([
            "toolCall": [
                "functionCalls": [[
                    "id": "call-stall-look-ms",
                    "name": "delegate_phone_task",
                    "args": ["goal": "Check WeChat screen"],
                ]],
            ],
        ])
        let deadlineA = Date().addingTimeInterval(5)
        while Date() < deadlineA {
            if voiceA.calls.first(where: { $0.id == "call-stall-look-ms" })?.delivered == true { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let callA = try XCTUnwrap(voiceA.calls.first { $0.id == "call-stall-look-ms" })
        XCTAssertEqual(callA.state, .failed)
        XCTAssertTrue(
            callA.output.contains("stopped changing"),
            "Repeated look with fluctuating PokiCore (ms) read duration must trip StallWatch, got: \(callA.output)"
        )
        XCTAssertEqual(lookSteps, PiLoop.stallSteps)

        // 2. Alternating tap<->back do calls with real PokiCore (ms), did: lines, and touch effect note
        //    on an unchanged screen must trip StallWatch right at PiLoop.stallPairs * 2.
        let altDoServer = try FakeCompletions(replies: alternatingDoReplies + [FakeCompletions.text("Unreachable")])
        let altDoProviderID = UUID()
        CustomProviders.upsert(
            CustomProvider(
                id: altDoProviderID,
                name: "PokiCore Alternating Do Stall Fixture",
                endpoints: [CustomEndpoint(url: "http://127.0.0.1:\(altDoServer.port)/v1", api: .chatCompletions)],
                model: "stall-alt-do-fixture",
                reasoning: false,
                liveVoice: false
            ),
            storage: storage
        )
        try CustomProviders.saveKey("fixture-key", for: altDoProviderID, storage: storage)

        var altDoSteps = 0
        let timeB = FakeTime()
        let (voiceB, linkB) = try await geminiTalk(
            time: timeB,
            localExecutor: LocalFixtureVoiceExecutor(maxTurns: pairSteps + 3, customProviderID: altDoProviderID),
            phoneTool: { _, _, _ in
                altDoSteps += 1
                let second = String(format: "%02d", altDoSteps)
                let isTap = altDoSteps % 2 == 1
                let didAction = isTap ? "tap 5 (\(12 + altDoSteps) ms)" : "back (\(9 + altDoSteps) ms)"
                let touchLine = isTap
                    ? "\ntouch effect: unconfirmed (sent reports the input request, not the app’s response). Verify the expected screen or element before repeating the touch or continuing."
                    : ""
                let realText = """
                app: WeChat (com.tencent.xin)   read: 2026-12-08T10:00:\(second)Z (\(150 + altDoSteps * 3) ms)
                screenshot: 393 px wide, 1 px = 1 screen point (the same points as the frames and taps)
                did: \(didAction)
                did: paused 400 ms before reading
                screen_changed: false (the elements and the picture are the same as in the read before)\(touchLine)
                elements: none changed (1 on screen keep their numbers)
                """
                return (realText, false, nil)
            }
        )
        defer { voiceB.stop() }

        linkB.receiveServer(["serverContent": ["inputTranscription": ["text": "点发送"]]])
        linkB.receiveServer([
            "toolCall": [
                "functionCalls": [[
                    "id": "call-stall-alt-do",
                    "name": "delegate_phone_task",
                    "args": ["goal": "Tap Send in WeChat"],
                ]],
            ],
        ])
        let deadlineB = Date().addingTimeInterval(5)
        while Date() < deadlineB {
            if voiceB.calls.first(where: { $0.id == "call-stall-alt-do" })?.delivered == true { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let callB = try XCTUnwrap(voiceB.calls.first { $0.id == "call-stall-alt-do" })
        XCTAssertEqual(callB.state, .failed)
        XCTAssertTrue(
            callB.output.contains("stopped changing"),
            "Alternating tap<->back with PokiCore (ms), did:, and touch effect lines must trip StallWatch, got: \(callB.output)"
        )
        XCTAssertEqual(altDoSteps, pairSteps)

        // 3. Alternating look<->do on an unchanged screen (where look prints the full element list
        //    and do prints screen_changed: false + elements: none changed) must also trip StallWatch.
        let lookDoServer = try FakeCompletions(replies: alternatingLookDoReplies + [FakeCompletions.text("Unreachable")])
        let lookDoProviderID = UUID()
        CustomProviders.upsert(
            CustomProvider(
                id: lookDoProviderID,
                name: "PokiCore Look-Do Stall Fixture",
                endpoints: [CustomEndpoint(url: "http://127.0.0.1:\(lookDoServer.port)/v1", api: .chatCompletions)],
                model: "stall-look-do-fixture",
                reasoning: false,
                liveVoice: false
            ),
            storage: storage
        )
        try CustomProviders.saveKey("fixture-key", for: lookDoProviderID, storage: storage)

        var lookDoSteps = 0
        let timeC = FakeTime()
        let (voiceC, linkC) = try await geminiTalk(
            time: timeC,
            localExecutor: LocalFixtureVoiceExecutor(maxTurns: pairSteps + 3, customProviderID: lookDoProviderID),
            phoneTool: { name, _, _ in
                lookDoSteps += 1
                let second = String(format: "%02d", lookDoSteps)
                if name == "look" {
                    let lookText = """
                    app: WeChat (com.tencent.xin)   read: 2026-12-08T10:00:\(second)Z (\(138 + lookDoSteps * 5) ms)
                    screenshot: 393 px wide, 1 px = 1 screen point (the same points as the frames and taps)
                    elements (1; + new since the last read, ~ moved):
                     1 Button "Send" [300,760,80,36]
                    """
                    return (lookText, false, nil)
                }
                let doText = """
                app: WeChat (com.tencent.xin)   read: 2026-12-08T10:00:\(second)Z (\(146 + lookDoSteps * 4) ms)
                screenshot: 393 px wide, 1 px = 1 screen point (the same points as the frames and taps)
                did: tap 1 (14 ms)
                did: paused 400 ms before reading
                screen_changed: false (the elements and the picture are the same as in the read before)
                touch effect: unconfirmed (sent reports the input request, not the app’s response). Verify the expected screen or element before repeating the touch or continuing.
                elements: none changed (1 on screen keep their numbers)
                """
                return (doText, false, nil)
            }
        )
        defer { voiceC.stop() }

        linkC.receiveServer(["serverContent": ["inputTranscription": ["text": "点一下发送"]]])
        linkC.receiveServer([
            "toolCall": [
                "functionCalls": [[
                    "id": "call-stall-look-do",
                    "name": "delegate_phone_task",
                    "args": ["goal": "Check and tap Send in WeChat"],
                ]],
            ],
        ])
        let deadlineC = Date().addingTimeInterval(5)
        while Date() < deadlineC {
            if voiceC.calls.first(where: { $0.id == "call-stall-look-do" })?.delivered == true { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let callC = try XCTUnwrap(voiceC.calls.first { $0.id == "call-stall-look-do" })
        XCTAssertEqual(callC.state, .failed)
        XCTAssertTrue(
            callC.output.contains("stopped changing"),
            "Alternating look<->do with screen_changed: false must trip StallWatch, got: \(callC.output)"
        )
        XCTAssertEqual(lookDoSteps, pairSteps)

        // 4. Explicit VoicePhoneResult.stallScreen takes precedence over volatile text notes,
        //    and genuine visual progress (screen_changed: true) must never false-trip StallWatch.
        let explicitServer = try FakeCompletions(replies: alternatingDoReplies + [FakeCompletions.text("Unreachable")])
        let explicitProviderID = UUID()
        CustomProviders.upsert(
            CustomProvider(
                id: explicitProviderID,
                name: "Explicit StallScreen Fixture",
                endpoints: [CustomEndpoint(url: "http://127.0.0.1:\(explicitServer.port)/v1", api: .chatCompletions)],
                model: "stall-explicit-fixture",
                reasoning: false,
                liveVoice: false
            ),
            storage: storage
        )
        try CustomProviders.saveKey("fixture-key", for: explicitProviderID, storage: storage)

        var explicitSteps = 0
        let timeD = FakeTime()
        let (voiceD, linkD) = try await geminiTalk(
            time: timeD,
            localExecutor: LocalFixtureVoiceExecutor(maxTurns: pairSteps + 3, customProviderID: explicitProviderID),
            phoneToolResult: { _, _, _ in
                explicitSteps += 1
                return VoicePhoneResult(
                    text: "app: WeChat   note: volatile-\(explicitSteps)",
                    failed: false,
                    screen: nil,
                    stallScreen: "com.tencent.xin\n1 Button \"Send\""
                )
            }
        )
        defer { voiceD.stop() }

        linkD.receiveServer(["serverContent": ["inputTranscription": ["text": "再试一下"]]])
        linkD.receiveServer([
            "toolCall": [
                "functionCalls": [[
                    "id": "call-stall-explicit",
                    "name": "delegate_phone_task",
                    "args": ["goal": "Tap Send"],
                ]],
            ],
        ])
        let deadlineD = Date().addingTimeInterval(5)
        while Date() < deadlineD {
            if voiceD.calls.first(where: { $0.id == "call-stall-explicit" })?.delivered == true { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let callD = try XCTUnwrap(voiceD.calls.first { $0.id == "call-stall-explicit" })
        XCTAssertEqual(callD.state, .failed)
        XCTAssertTrue(callD.output.contains("stopped changing"))
        XCTAssertEqual(explicitSteps, pairSteps)

        let movingText = """
        app: WeChat (com.tencent.xin)   read: 2026-12-08T10:00:01Z (155 ms)
        did: swipe up (18 ms)
        screen_changed: true (only the picture changed, in 42 % of it, within [0, 120, 393, 600]; the elements are the same)
        elements: none changed (1 on screen keep their numbers)
        """
        XCTAssertNotEqual(
            VoiceLocalExecutor.normalizedStallScreen(movingText),
            VoiceLocalExecutor.normalizedStallScreen(movingText),
            "screen_changed: true visual progress must not collide across repeated swipes"
        )
    }

    func testGeminiLiveVoiceSettingsScreenshots() async throws {
        let defaultsKeys = [
            "voice.gemini.enabled",
            "voice.openai.enabled",
            "voice.route.preference",
            "voice.model.gemini",
            "voice.speaker.gemini",
            "models.enabled.voice.gemini",
            "models.listed.gemini",
            "models.listed.voice.gemini",
            "models.listedAt.gemini",
            "models.listedAt.openai",
            "models.failures.gemini",
            "models.failedAt.gemini",
            "chat.provider",
        ]
        let savedDefaults = Dictionary(uniqueKeysWithValues: defaultsKeys.map { ($0, UserDefaults.standard.object(forKey: $0)) })
        let savedGeminiKey = ModelKeys.key(.gemini)
        let savedOpenAIKey = ModelKeys.key(.openai)
        let savedLanguage = AppLocalization.shared.preference
        defer {
            AppLocalization.shared.preference = savedLanguage
            if let savedGeminiKey { try? ModelKeys.save(savedGeminiKey, for: .gemini) } else { ModelKeys.remove(.gemini) }
            if let savedOpenAIKey { try? ModelKeys.save(savedOpenAIKey, for: .openai) } else { ModelKeys.remove(.openai) }
            for key in defaultsKeys {
                if let value = savedDefaults[key] ?? nil {
                    UserDefaults.standard.set(value, forKey: key)
                } else {
                    UserDefaults.standard.removeObject(forKey: key)
                }
            }
            ModelKeys.saved += 1
        }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = .light
        defer { window.isHidden = true; previous?.makeKey() }

        func capture(_ name: String, view: some View) async throws {
            window.rootViewController = UIHostingController(rootView: view.environment(\.locale, AppLocalization.locale))
            window.makeKeyAndVisible()
            try await Task.sleep(for: .milliseconds(350))
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: image)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }

        // Capture KeyEntry help before a key is saved so the free-tier & Pro/Ultra credit guidance is visible.
        ModelKeys.remove(.gemini)
        for lang in ["zh-Hans", "en"] {
            AppLocalization.shared.preference = lang
            try await capture("gemini-key-help-\(lang)", view: KeyEntry(provider: .gemini))
        }

        try ModelKeys.save("test-gemini-fixture", for: .gemini)
        try ModelKeys.save("test-openai-fixture", for: .openai)
        let now = Date().timeIntervalSince1970
        UserDefaults.standard.set(["gemini-4-flash"], forKey: "models.listed.gemini")
        UserDefaults.standard.set([GeminiVoiceAdapter.defaultModel, GeminiVoiceAdapter.fallbackModel], forKey: "models.listed.voice.gemini")
        UserDefaults.standard.set(now, forKey: "models.listedAt.gemini")
        UserDefaults.standard.set(now, forKey: "models.listedAt.openai")
        UserDefaults.standard.removeObject(forKey: "models.failures.gemini")
        UserDefaults.standard.removeObject(forKey: "models.failedAt.gemini")
        ModelPicks.pick(.voice(.gemini, GeminiVoiceAdapter.defaultModel), for: .voice)
        VoiceCatalog.setVoice(.kore, for: .gemini)

        for lang in ["zh-Hans", "en"] {
            AppLocalization.shared.preference = lang
            try await capture("gemini-models-inuse-\(lang)", view: NavigationStack { ModelSettingsView() })
            try await capture("gemini-voice-ticklist-\(lang)", view: NavigationStack { ModelTickList(use: .voice, provider: .account(.gemini)) })
            try await capture("gemini-voice-picker-\(lang)", view: NavigationStack { LiveVoicePickerView(route: .gemini) })
        }
    }

    func testVoiceLocalExecutorKeepsOnlyLatestScreenshotAndShortCircuitsTerminalOpenApp() async throws {
        // Part A: Multi-step voice delegation keeps only the latest tool screenshot while retaining older text.
        let imgServer = try FakeCompletions(replies: [
            FakeCompletions.tool("look", [:]),
            FakeCompletions.tool("look", [:]),
            FakeCompletions.text("Checked both pages."),
        ])
        let imgProviderID = UUID()
        CustomProviders.upsert(
            CustomProvider(
                id: imgProviderID,
                name: "Voice Single Image Fixture",
                endpoints: [CustomEndpoint(url: "http://127.0.0.1:\(imgServer.port)/v1", api: .chatCompletions)],
                model: "single-image-fixture",
                reasoning: false,
                liveVoice: false
            ),
            storage: storage
        )
        try CustomProviders.saveKey("fixture-key", for: imgProviderID, storage: storage)

        let shot1 = Data("voice-first-screenshot-bytes-1111".utf8)
        let shot2 = Data("voice-second-screenshot-bytes-2222".utf8)
        var step = 0
        let executor = VoiceLocalExecutor(maxTurns: 6)
        let checkOutcome = await executor.run(
            goal: "Check both pages and tell me what changed",
            account: .custom(imgProviderID),
            storage: storage,
            macTools: .unpaired
        ) { _ in
            step += 1
            if step == 1 {
                return PokiCore.ToolAnswer(text: "app: Notes\n1 StaticText \"Page One Unique\"", jpeg: shot1, isError: false, screen: "notes-1")
            }
            return PokiCore.ToolAnswer(text: "app: Notes\n1 StaticText \"Page Two Unique\"", jpeg: shot2, isError: false, screen: "notes-2")
        }
        XCTAssertEqual(checkOutcome, .completed("Checked both pages."))
        XCTAssertEqual(imgServer.requests.count, 3)
        let thirdRequest = try XCTUnwrap(imgServer.requests.last)
        let thirdPayload = String(decoding: try JSONSerialization.data(withJSONObject: thirdRequest, options: [.withoutEscapingSlashes]), as: UTF8.self)
        XCTAssertTrue(thirdPayload.contains(shot2.base64EncodedString()), "latest tool screenshot must be preserved")
        XCTAssertFalse(thirdPayload.contains(shot1.base64EncodedString()), "older tool screenshots must be stripped from voice context")
        XCTAssertTrue(thirdPayload.contains("Page One Unique"), "older tool text must remain intact after stripping its screenshot")

        // Part B: Pure terminal open_app skips the extra LLM summary turn and keeps valid history for follow-ups.
        let openServer = try FakeCompletions(replies: [
            FakeCompletions.tool("open_app", ["app": "小红书"]),
            FakeCompletions.text("Confirmed follow-up turn."),
        ])
        let openProviderID = UUID()
        CustomProviders.upsert(
            CustomProvider(
                id: openProviderID,
                name: "Voice Terminal ShortCircuit Fixture",
                endpoints: [CustomEndpoint(url: "http://127.0.0.1:\(openServer.port)/v1", api: .chatCompletions)],
                model: "shortcircuit-fixture",
                reasoning: false,
                liveVoice: false
            ),
            storage: storage
        )
        try CustomProviders.saveKey("fixture-key", for: openProviderID, storage: storage)

        let openExecutor = VoiceLocalExecutor(maxTurns: 6)
        let openOutcome = await openExecutor.run(
            goal: "打开小红书",
            account: .custom(openProviderID),
            storage: storage,
            macTools: .unpaired
        ) { _ in
            PokiCore.ToolAnswer(
                text: "app: 小红书 (com.xingin.discover)   read: 2026-12-09T06:00:00Z (120 ms)\n1 Button \"发现\"",
                jpeg: shot1,
                isError: false,
                screen: "xhs-home"
            )
        }
        guard case .completed(let summary) = openOutcome else {
            return XCTFail("Expected .completed, got \(openOutcome)")
        }
        XCTAssertTrue(summary.contains("小红书"), "short-circuited open_app summary should name the opened app: \(summary)")
        XCTAssertEqual(openServer.requests.count, 1, "pure open_app must skip the second LLM summary turn")

        let followUp = await openExecutor.run(
            goal: "告诉我页面上有什么",
            account: .custom(openProviderID),
            storage: storage,
            macTools: .unpaired
        ) { _ in
            XCTFail("Follow-up reply should not need a tool call in this fixture")
            return PokiCore.ToolAnswer(text: "", jpeg: nil, isError: false)
        }
        XCTAssertEqual(followUp, .completed("Confirmed follow-up turn."))
        XCTAssertEqual(openServer.requests.count, 2)
    }

    func testVoiceLocalExecutorCancelPreservesPriorContextWhileResetClearsIt() async throws {
        let server = try FakeCompletions(replies: [
            FakeCompletions.text("Opened Xiaohongshu feed."),
            FakeCompletions.tool("look", [:]),
            FakeCompletions.text("Opened second post."),
            FakeCompletions.text("Fresh session reply."),
        ])
        let providerID = UUID()
        CustomProviders.upsert(
            CustomProvider(
                id: providerID,
                name: "Voice Cancel Context Fixture",
                endpoints: [CustomEndpoint(url: "http://127.0.0.1:\(server.port)/v1", api: .chatCompletions)],
                model: "cancel-context-fixture",
                reasoning: false,
                liveVoice: false
            ),
            storage: storage
        )
        try CustomProviders.saveKey("fixture-key", for: providerID, storage: storage)

        let executor = VoiceLocalExecutor(maxTurns: 6)
        let turn1 = await executor.run(
            goal: "Check Xiaohongshu",
            account: .custom(providerID),
            storage: storage,
            macTools: .unpaired
        ) { _ in
            PokiCore.ToolAnswer(text: "unused", jpeg: nil, isError: false)
        }
        XCTAssertEqual(turn1, .completed("Opened Xiaohongshu feed."))

        var enteredTurn2: CheckedContinuation<Void, Never>?
        var releaseTurn2: CheckedContinuation<Void, Never>?
        defer { releaseTurn2?.resume() }
        let waitTurn2 = Task { @MainActor in
            await withCheckedContinuation { enteredTurn2 = $0 }
        }
        let turn2Task = Task { @MainActor in
            await executor.run(
                goal: "Tap first post",
                account: .custom(providerID),
                storage: storage,
                macTools: .unpaired
            ) { _ in
                enteredTurn2?.resume()
                enteredTurn2 = nil
                await withCheckedContinuation { releaseTurn2 = $0 }
                return PokiCore.ToolAnswer(text: "Task stopped. Action not executed.", jpeg: nil, isError: true)
            }
        }
        await waitTurn2.value
        executor.cancel()
        releaseTurn2?.resume()
        releaseTurn2 = nil
        let turn2Outcome = await turn2Task.value
        XCTAssertEqual(turn2Outcome, .cancelled)

        let requestsBeforeTurn3 = server.requests.count
        let turn3 = await executor.run(
            goal: "Tap second post instead",
            account: .custom(providerID),
            storage: storage,
            macTools: .unpaired
        ) { _ in
            PokiCore.ToolAnswer(text: "unused", jpeg: nil, isError: false)
        }
        XCTAssertEqual(turn3, .completed("Opened second post."))
        let turn3Request = try XCTUnwrap(server.requests.dropFirst(requestsBeforeTurn3).first)
        let turn3Payload = String(decoding: try JSONSerialization.data(withJSONObject: turn3Request), as: UTF8.self)
        XCTAssertTrue(
            turn3Payload.contains("Opened Xiaohongshu feed."),
            "cancel() must preserve completed multi-turn context for the next run"
        )

        executor.resetSession()
        let requestsBeforeTurn4 = server.requests.count
        let turn4 = await executor.run(
            goal: "Start over",
            account: .custom(providerID),
            storage: storage,
            macTools: .unpaired
        ) { _ in
            PokiCore.ToolAnswer(text: "unused", jpeg: nil, isError: false)
        }
        XCTAssertEqual(turn4, .completed("Fresh session reply."))
        let turn4Request = try XCTUnwrap(server.requests.dropFirst(requestsBeforeTurn4).first)
        let turn4Payload = String(decoding: try JSONSerialization.data(withJSONObject: turn4Request), as: UTF8.self)
        XCTAssertFalse(
            turn4Payload.contains("Opened Xiaohongshu feed."),
            "resetSession() must clear prior voice context"
        )
    }

    func testVoiceModelInjectsForegroundContextAndLocalExecutorPromptEnforcesLogicalPoints() async throws {
        let instructions = VoiceDirect.localExecutorInstructions()
        XCTAssertTrue(instructions.contains("screen: WxH pt"), instructions)
        XCTAssertTrue(instructions.contains("0..1000"), instructions)
        XCTAssertTrue(instructions.contains("{tap: n}"), instructions)

        var capturedGoals: [String] = []
        let stubExecutor = StubVoiceTaskExecutor { goal, performTool in
            capturedGoals.append(goal)
            if capturedGoals.count == 1 {
                _ = await performTool(ToolCall(id: "t1", name: "look", arguments: "{}"))
                return .completed("Xiaohongshu is open.")
            }
            return .completed("Tapped first post.")
        }
        let time = FakeTime()
        let (voice, link) = try await geminiTalk(
            time: time,
            localExecutor: stubExecutor,
            phoneTool: { _, _, _ in
                (
                    "app: Xiaohongshu (com.xingin.discover)   read: 2026-12-09T06:00:00Z (120 ms)   screen: 393x852 pt\nelements (2):\n 1 Button \"Home\" [10,780,80,44]\n 2 Button \"Discover\" [110,780,80,44]",
                    false,
                    nil
                )
            }
        )
        defer { voice.stop() }

        link.receiveServer(["serverContent": ["inputTranscription": ["text": "看看屏幕"]]])
        link.receiveServer([
            "toolCall": [
                "functionCalls": [[
                    "id": "call-ctx-1",
                    "name": "delegate_phone_task",
                    "args": ["goal": "Check screen"],
                ]],
            ],
        ])
        let d1 = Date().addingTimeInterval(3)
        while Date() < d1, voice.calls.first(where: { $0.id == "call-ctx-1" })?.delivered != true {
            try await Task.sleep(for: .milliseconds(20))
        }
        link.receiveServer(["serverContent": ["outputTranscription": ["text": "现在在小红书。"], "turnComplete": true]])

        link.receiveServer(["serverContent": ["inputTranscription": ["text": "点第一个帖子"]]])
        link.receiveServer([
            "toolCall": [
                "functionCalls": [[
                    "id": "call-ctx-2",
                    "name": "delegate_phone_task",
                    "args": ["goal": "Tap the first post"],
                ]],
            ],
        ])
        let d2 = Date().addingTimeInterval(3)
        while Date() < d2, voice.calls.first(where: { $0.id == "call-ctx-2" })?.delivered != true {
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertEqual(capturedGoals.count, 2)
        XCTAssertEqual(capturedGoals[0], "Check screen")
        XCTAssertTrue(
            capturedGoals[1].contains("Xiaohongshu (com.xingin.discover)"),
            "Follow-up delegated goal must inject current foreground app context: \(capturedGoals[1])"
        )
        XCTAssertTrue(
            capturedGoals[1].contains("User goal: Tap the first post"),
            "Follow-up delegated goal must keep the original user goal: \(capturedGoals[1])"
        )
    }

    func testProgressQueriesAndSilentLongTaskProgressSyncDoNotTriggerUnpromptedSpeech() async throws {
        // 1. Expanded progress query phrases classify as .progressQuery.
        for phrase in ["你卡在哪里了？", "你为什么不点击呢?", "怎么不动了", "卡在哪了", "where are you stuck?"] {
            XCTAssertEqual(
                VoiceBehaviorClassifier.classify(text: phrase),
                .progressQuery,
                "Expected .progressQuery for: \(phrase)"
            )
        }

        // 2. Silent client notes must not arm pendingContextPrompt on GeminiVoiceAdapter.
        let adapter = VoiceDirect.geminiAdapter(in: storage)
        let controls = VoiceSocketControls(playPCM16LE: { _ in }, clearPlayback: {}, emitEvent: { _ in })
        let silentFrames = adapter.translateClientEvent([
            "type": "conversation.item.create",
            "item": [
                "type": "message",
                "role": "system",
                "silent": true,
                "content": [["type": "input_text", "text": "Status: step 2 (do)"]],
            ],
        ], controls: controls)
        XCTAssertEqual(silentFrames.count, 1)
        XCTAssertEqual((silentFrames[0]["clientContent"] as? [String: Any])?["turnComplete"] as? Bool, false)
        let afterCreate = adapter.translateClientEvent(["type": "response.create"], controls: controls)
        XCTAssertTrue(afterCreate.isEmpty, "silent progress note must not arm response.create to trigger unprompted speech: \(afterCreate)")

        // 3. During a delegated task that hits a step error and runs long, VoiceModel syncs silent
        //    progress to Gemini Live and includes verified status when the user asks why it stalled.
        var step2Gate: CheckedContinuation<Void, Never>?
        var step1Done: CheckedContinuation<Void, Never>?
        defer { step2Gate?.resume() }
        let waitStep1Done = Task { @MainActor in
            await withCheckedContinuation { step1Done = $0 }
        }
        let stubExecutor = StubVoiceTaskExecutor { _, performTool in
            _ = await performTool(ToolCall(id: "err-step", name: "do", arguments: #"{"actions":[{"tap":[300,935]}]}"#))
            step1Done?.resume()
            step1Done = nil
            await withCheckedContinuation { step2Gate = $0 }
            return .completed("Recovered and tapped.")
        }
        let time = FakeTime()
        let (voice, link) = try await geminiTalk(
            time: time,
            localExecutor: stubExecutor,
            phoneTool: { _, _, _ in
                ("app: Xiaohongshu (com.xingin.discover)\nerror: action 1 was not sent: not_hittable: [300, 935] is off the screen (393x852 points)", true, nil)
            }
        )
        defer { voice.stop() }

        link.receiveServer(["serverContent": ["inputTranscription": ["text": "点进第一个帖子"]]])
        link.receiveServer([
            "toolCall": [
                "functionCalls": [[
                    "id": "call-progress-1",
                    "name": "delegate_phone_task",
                    "args": ["goal": "Tap the first post"],
                ]],
            ],
        ])
        await waitStep1Done.value
        try await Task.sleep(for: .milliseconds(30))

        let silentNotes = link.wireFrames.compactMap { frame -> (text: String, turnComplete: Bool)? in
            guard let content = frame["clientContent"] as? [String: Any],
                  let turns = content["turns"] as? [[String: Any]],
                  let parts = turns.first?["parts"] as? [[String: Any]],
                  let text = parts.first?["text"] as? String else { return nil }
            return (text, (content["turnComplete"] as? Bool) ?? false)
        }
        XCTAssertTrue(
            silentNotes.contains { $0.text.contains("not_hittable") && $0.turnComplete == false },
            "Step error during delegation must push a silent structured progress update: \(silentNotes)"
        )
        XCTAssertFalse(
            link.wireFrames.contains { ($0["clientContent"] as? [String: Any])?["turnComplete"] as? Bool == true },
            "Silent progress update must never trigger unprompted turnComplete speech"
        )

        // User asks mid-task why Poki hasn't tapped -> progressQuery includes verified status while task continues.
        let framesBeforeQuery = link.wireFrames.count
        link.receiveServer([
            "serverContent": [
                "inputTranscription": ["text": "你卡在哪里了？"],
                "turnComplete": true,
            ],
        ])
        try await Task.sleep(for: .milliseconds(30))
        let queryFrames = link.wireFrames.dropFirst(framesBeforeQuery).compactMap { frame -> String? in
            let turns = (frame["clientContent"] as? [String: Any])?["turns"] as? [[String: Any]]
            let parts = turns?.first?["parts"] as? [[String: Any]]
            return parts?.first?["text"] as? String
        }
        XCTAssertTrue(
            queryFrames.contains { $0.contains("not_hittable") && $0.contains("step 1") },
            "Progress query mid-task must include verified delegation status: \(queryFrames)"
        )

        step2Gate?.resume()
        step2Gate = nil
        let finishDeadline = Date().addingTimeInterval(3)
        while Date() < finishDeadline, voice.calls.first(where: { $0.id == "call-progress-1" })?.delivered != true {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(voice.calls.first(where: { $0.id == "call-progress-1" })?.state, .done)
    }

    func testVoiceLocalExecutorPreferredThinkingLevelAndLongRunningTimer() async throws {
        // 1. Gemini 4 Hydrogen and Carbon are listed and default voice backend resolves to Hydrogen with .minimal thinking,
        //    while Gemini 3.8 Flash stays on .low to avoid HTTP 400 on v1beta.
        let geminiIDs = ModelCatalog.all(.gemini, storage: storage).map(\.id)
        XCTAssertTrue(geminiIDs.contains("gemini-4-hydrogen"), "Gemini catalog should include gemini-4-hydrogen: \(geminiIDs)")
        XCTAssertTrue(geminiIDs.contains("gemini-4-carbon"), "Gemini catalog should include gemini-4-carbon: \(geminiIDs)")
        let defaultBackend = try XCTUnwrap(VoiceLocalExecutor.resolveBackendModel(for: .gemini, storage: storage))
        XCTAssertEqual(defaultBackend.provider, .gemini)
        XCTAssertEqual(defaultBackend.model.id, "gemini-4-hydrogen")
        XCTAssertEqual(VoiceLocalExecutor.preferredThinkingLevel(for: defaultBackend.model), .minimal)
        let hydrogenOpts = VoiceLocalExecutor.requestOptions(for: .gemini, model: defaultBackend.model)
        XCTAssertEqual(hydrogenOpts.thinkingLevel, .minimal)
        XCTAssertEqual(hydrogenOpts.maxToolResultImages, 1)
        XCTAssertEqual(hydrogenOpts.googleMediaResolution, .low)
        XCTAssertEqual(hydrogenOpts.includeThoughts, false)

        let gemini4Carbon = try XCTUnwrap(ModelProvider.gemini.piModel("gemini-4-carbon", storage: storage))
        XCTAssertEqual(VoiceLocalExecutor.preferredThinkingLevel(for: gemini4Carbon), .minimal)

        let gemini38 = try XCTUnwrap(ModelProvider.gemini.piModel("gemini-3.8-flash", storage: storage))
        XCTAssertEqual(VoiceLocalExecutor.preferredThinkingLevel(for: gemini38), .low)
        let gemini38Opts = VoiceLocalExecutor.requestOptions(for: .gemini, model: gemini38)
        XCTAssertEqual(gemini38Opts.thinkingLevel, .low)
        XCTAssertEqual(gemini38Opts.maxToolResultImages, 1)
        XCTAssertEqual(gemini38Opts.googleMediaResolution, .low)
        XCTAssertEqual(gemini38Opts.includeThoughts, false)

        let gemini35Flash = try XCTUnwrap(ModelProvider.gemini.piModel("gemini-3.5-flash", storage: storage))
        XCTAssertEqual(VoiceLocalExecutor.preferredThinkingLevel(for: gemini35Flash), .minimal)

        let terra = try XCTUnwrap(ModelProvider.openai.piModel("gpt-6.1-terra", storage: storage))
        XCTAssertEqual(VoiceLocalExecutor.preferredThinkingLevel(for: terra), .off)
        XCTAssertNil(VoiceLocalExecutor.requestOptions(for: .openai, model: terra).googleMediaResolution)

        // 2. Advancing FakeTime past 3.5s on a slow non-errored task pushes a silent long_running progress note.
        var releaseSlow: CheckedContinuation<Void, Never>?
        var startedSlow: CheckedContinuation<Void, Never>?
        defer { releaseSlow?.resume() }
        let waitSlow = Task { @MainActor in await withCheckedContinuation { startedSlow = $0 } }
        let slowExecutor = StubVoiceTaskExecutor { _, performTool in
            _ = await performTool(ToolCall(id: "slow-1", name: "look", arguments: "{}"))
            startedSlow?.resume()
            startedSlow = nil
            await withCheckedContinuation { releaseSlow = $0 }
            return .completed("Finished slow check.")
        }
        let time = FakeTime()
        let (voice, link) = try await geminiTalk(
            time: time,
            localExecutor: slowExecutor,
            phoneTool: { _, _, _ in ("app: Xiaohongshu (com.xingin.discover)\n1 Button \"Feed\"", false, nil) }
        )
        defer { voice.stop() }

        link.receiveServer(["serverContent": ["inputTranscription": ["text": "帮我找一条笔记"]]])
        link.receiveServer([
            "toolCall": [
                "functionCalls": [[
                    "id": "call-slow-timer",
                    "name": "delegate_phone_task",
                    "args": ["goal": "Find a note in Xiaohongshu"],
                ]],
            ],
        ])
        await waitSlow.value
        let framesBeforeTimer = link.wireFrames.count
        await time.advance(3.6)

        let timerNotes = link.wireFrames.dropFirst(framesBeforeTimer).compactMap { frame -> (text: String, turnComplete: Bool)? in
            guard let content = frame["clientContent"] as? [String: Any],
                  let turns = content["turns"] as? [[String: Any]],
                  let parts = turns.first?["parts"] as? [[String: Any]],
                  let text = parts.first?["text"] as? String else { return nil }
            return (text, (content["turnComplete"] as? Bool) ?? false)
        }
        XCTAssertTrue(
            timerNotes.contains { $0.text.contains("long_running") && $0.text.contains("Xiaohongshu") && $0.turnComplete == false },
            "Long-running delegation (>3.5s) must push a silent progress update: \(timerNotes)"
        )
        releaseSlow?.resume()
        releaseSlow = nil
        let doneDeadline = Date().addingTimeInterval(3)
        while Date() < doneDeadline, voice.calls.first(where: { $0.id == "call-slow-timer" })?.delivered != true {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(voice.calls.first(where: { $0.id == "call-slow-timer" })?.state, .done)
    }

    func testVoiceLocalExecutorNeverShortCircuitsMultiStepGoalsWhileKeepingPureTerminalShortcuts() async throws {
        // 1. Multi-step and conditional goals must never short-circuit after step 1 even when screen_changed is true.
        let multiStepCases: [(goal: String, step1Tool: String, step1Args: [String: Any], step1Output: String, step2Summary: String)] = [
            (
                goal: "下滑找到关于本机",
                step1Tool: "do",
                step1Args: ["actions": [["swipe": "up"]]],
                step1Output: "app: Settings (com.apple.Preferences)   read: 2026-12-09T07:00:00Z (90 ms)\ndid: swipe up (sent, 20 ms)\nscreen_changed: true (the elements changed)\nelements (1):\n 1 Button \"关于本机\" [16,400,358,44]",
                step2Summary: "已进入关于本机。"
            ),
            (
                goal: "点击设置，关闭蓝牙",
                step1Tool: "do",
                step1Args: ["actions": [["tap": 1]]],
                step1Output: "app: Settings (com.apple.Preferences)   read: 2026-12-09T07:00:00Z (90 ms)\ndid: tap \"设置\" (sent, 20 ms)\nscreen_changed: true (the elements changed)\nelements (1):\n 1 Button \"蓝牙\" [16,200,358,44]",
                step2Summary: "已关闭蓝牙。"
            ),
            (
                goal: "打开设置把蓝牙关了",
                step1Tool: "open_app",
                step1Args: ["app": "设置"],
                step1Output: "app: Settings (com.apple.Preferences)   read: 2026-12-09T07:00:00Z (90 ms)\nelements (1):\n 1 Button \"蓝牙\" [16,200,358,44]",
                step2Summary: "已关闭蓝牙。"
            ),
            (
                goal: "scroll down to Bluetooth",
                step1Tool: "do",
                step1Args: ["actions": [["swipe": "up"]]],
                step1Output: "app: Settings (com.apple.Preferences)   read: 2026-12-09T07:00:00Z (90 ms)\ndid: swipe up (sent, 20 ms)\nscreen_changed: true (the elements changed)\nelements (1):\n 1 Button \"Bluetooth\" [16,300,358,44]",
                step2Summary: "Scrolled to Bluetooth."
            ),
            (
                goal: "tap Settings to turn off Wi-Fi",
                step1Tool: "do",
                step1Args: ["actions": [["tap": 1]]],
                step1Output: "app: Settings (com.apple.Preferences)   read: 2026-12-09T07:00:00Z (90 ms)\ndid: tap \"Settings\" (sent, 20 ms)\nscreen_changed: true (the elements changed)\nelements (1):\n 1 Button \"Wi-Fi\" [16,200,358,44]",
                step2Summary: "Turned off Wi-Fi."
            ),
        ]

        for testCase in multiStepCases {
            let server = try FakeCompletions(replies: [
                FakeCompletions.tool(testCase.step1Tool, testCase.step1Args),
                FakeCompletions.tool("do", ["actions": [["tap": 1]]]),
                FakeCompletions.text(testCase.step2Summary),
            ])
            let providerID = UUID()
            CustomProviders.upsert(
                CustomProvider(
                    id: providerID,
                    name: "Voice MultiStep Guard Fixture",
                    endpoints: [CustomEndpoint(url: "http://127.0.0.1:\(server.port)/v1", api: .chatCompletions)],
                    model: "multistep-guard-fixture",
                    reasoning: false,
                    liveVoice: false
                ),
                storage: storage
            )
            try CustomProviders.saveKey("fixture-key", for: providerID, storage: storage)

            var executedTools: [String] = []
            let executor = VoiceLocalExecutor(maxTurns: 6)
            let outcome = await executor.run(
                goal: testCase.goal,
                account: .custom(providerID),
                storage: storage,
                macTools: .unpaired
            ) { call in
                executedTools.append(call.name)
                if executedTools.count == 1 {
                    return PokiCore.ToolAnswer(text: testCase.step1Output, jpeg: nil, isError: false, screen: "step-1")
                }
                return PokiCore.ToolAnswer(
                    text: "app: Settings (com.apple.Preferences)   read: 2026-12-09T07:00:01Z (80 ms)\ndid: tap 1 (sent, 20 ms)\nscreen_changed: true (the elements changed)\nelements (1):\n 1 StaticText \"Done\" [16,100,358,44]",
                    jpeg: nil,
                    isError: false,
                    screen: "step-2"
                )
            }
            XCTAssertEqual(outcome, .completed(testCase.step2Summary), "Multi-step goal '\(testCase.goal)' must finish step 2 instead of short-circuiting after step 1")
            XCTAssertEqual(executedTools.count, 2, "Multi-step goal '\(testCase.goal)' must execute both steps")
            XCTAssertEqual(server.requests.count, 3, "Multi-step goal '\(testCase.goal)' must complete all 3 LLM turns")
        }

        // 2. Pure unambiguous single-gesture commands ("返回上一页", "下滑一下") still short-circuit after confirmation.
        for (goal, action) in [("返回上一页", ["back": true] as [String: Any]), ("下滑一下", ["swipe": "up"] as [String: Any])] {
            let server = try FakeCompletions(replies: [
                FakeCompletions.tool("do", ["actions": [action]]),
            ])
            let providerID = UUID()
            CustomProviders.upsert(
                CustomProvider(
                    id: providerID,
                    name: "Voice Pure Gesture Fixture",
                    endpoints: [CustomEndpoint(url: "http://127.0.0.1:\(server.port)/v1", api: .chatCompletions)],
                    model: "pure-gesture-fixture",
                    reasoning: false,
                    liveVoice: false
                ),
                storage: storage
            )
            try CustomProviders.saveKey("fixture-key", for: providerID, storage: storage)

            let executor = VoiceLocalExecutor(maxTurns: 6)
            let outcome = await executor.run(
                goal: goal,
                account: .custom(providerID),
                storage: storage,
                macTools: .unpaired
            ) { _ in
                PokiCore.ToolAnswer(
                    text: "app: Xiaohongshu (com.xingin.discover)   read: 2026-12-09T07:00:00Z (90 ms)\ndid: action (sent, 20 ms)\nscreen_changed: true (the elements changed)\nelements (1):\n 1 Button \"Discover\" [16,100,358,44]",
                    jpeg: nil,
                    isError: false,
                    screen: "after-gesture"
                )
            }
            guard case .completed(let summary) = outcome else {
                return XCTFail("Expected .completed for pure gesture '\(goal)', got \(outcome)")
            }
            XCTAssertTrue(summary.contains("Xiaohongshu"), "Pure gesture '\(goal)' should return concise short-circuit summary: \(summary)")
            XCTAssertEqual(server.requests.count, 1, "Pure gesture '\(goal)' should skip the extra LLM summary turn")
        }
    }

    func testDelegatedLookRecoversFromBusyRefusalWithBackoffAndClearsGoalGate() async throws {
        let server = try FakeCompletions(replies: [
            FakeCompletions.tool("do", ["actions": [["tap": 1]]]),
            FakeCompletions.tool("look", [:]),
            FakeCompletions.tool("do", ["actions": [["tap": 2]]]),
            FakeCompletions.text("已点开小王的聊天。"),
        ])
        let providerID = UUID()
        CustomProviders.upsert(
            CustomProvider(
                id: providerID,
                name: "WeChat Busy Retry Fixture",
                endpoints: [CustomEndpoint(url: "http://127.0.0.1:\(server.port)/v1", api: .chatCompletions)],
                model: "wechat-busy-retry-fixture",
                reasoning: false,
                liveVoice: false
            ),
            storage: storage
        )
        try CustomProviders.saveKey("fixture-key", for: providerID, storage: storage)

        var lookAttempts = 0
        var doAttempts = 0
        var recordedLookTimestamps: [Date] = []
        let freshJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        let time = FakeTime()
        let (voice, link) = try await geminiTalk(
            time: time,
            localExecutor: LocalFixtureVoiceExecutor(maxTurns: 6, customProviderID: providerID),
            phoneToolResult: { name, _, _ in
                if name == "look" {
                    lookAttempts += 1
                    recordedLookTimestamps.append(Date())
                    if lookAttempts <= 2 {
                        return VoicePhoneResult(
                            text: "read: failed (no element tree: the runner refused GET /source: not sent: the app in front has not answered an accessibility request (pid 612) for 8 s (its main thread is busy))",
                            failed: true,
                            screen: freshJPEG,
                            screenshotIsStale: true
                        )
                    }
                    return VoicePhoneResult(
                        text: """
                        app: 微信   read: 2026-12-09T08:08:48Z (635 ms)   screen: 402x874 pt   note: the element tree came on the second try (the first was refused: the runner refused GET /source: no element tree: app_unresponsive)
                        elements (1):
                         1 Button "小王" [16,140,358,60]
                        """,
                        failed: false,
                        screen: freshJPEG,
                        screenshotIsStale: false
                    )
                }
                doAttempts += 1
                if doAttempts == 1 {
                    // First do returns unknown outcome, which sets needsFreshEvidence = true on the active goal.
                    return VoicePhoneResult(
                        text: "unknown: outcome is unknown",
                        failed: true,
                        screen: nil,
                        screenshotIsStale: false
                    )
                }
                return VoicePhoneResult(
                    text: "app: 微信   read: 2026-12-09T08:08:50Z (320 ms)\ndid: tap 1 (sent, 20 ms)\nelements (1):\n 1 StaticText \"这个不急\" [16,200,200,30]",
                    failed: false,
                    screen: freshJPEG,
                    screenshotIsStale: false
                )
            }
        )
        defer { voice.stop() }

        link.receiveServer(["serverContent": ["inputTranscription": ["text": "看看小王发的消息"]]])
        link.receiveServer([
            "toolCall": [
                "functionCalls": [[
                    "id": "call-wechat-busy-recover",
                    "name": "delegate_phone_task",
                    "args": ["goal": "打开小王聊天看消息"],
                ]],
            ],
        ])
        let deadline = Date().addingTimeInterval(6)
        while Date() < deadline {
            if voice.calls.first(where: { $0.id == "call-wechat-busy-recover" })?.delivered == true { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let call = try XCTUnwrap(voice.calls.first { $0.id == "call-wechat-busy-recover" })
        XCTAssertEqual(call.state, .done, "delegated task should succeed after busy retry: \(call.output)")
        XCTAssertEqual(lookAttempts, 3, "initial look + 2 retries until fresh tree succeeds")
        XCTAssertEqual(doAttempts, 2, "follow-up do must not be blocked by needs_fresh_evidence")
        XCTAssertEqual(voice.goalTracker.activeGoal?.needsFreshEvidence, false, "successful look retry must clear needsFreshEvidence")
        // Verify busy backoff actually spaced out the retries instead of 0ms hammering.
        XCTAssertGreaterThanOrEqual(recordedLookTimestamps.count, 3)
        let firstGap = recordedLookTimestamps[1].timeIntervalSince(recordedLookTimestamps[0])
        let secondGap = recordedLookTimestamps[2].timeIntervalSince(recordedLookTimestamps[1])
        XCTAssertGreaterThanOrEqual(firstGap, 0.35, "first busy retry should back off (~450ms), saw \(firstGap)s")
        XCTAssertGreaterThanOrEqual(secondGap, 0.35, "second busy retry should back off (~600ms), saw \(secondGap)s")
    }
}
