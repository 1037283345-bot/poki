import ActivityKit
import AudioToolbox
import AVFoundation
import Foundation
import PokiCore
import Security
import Speech
import UIKit
import WebRTC
import XCTest
@testable import Poki

extension URLProtocol {
    func respond(status: Int = 200, headers: [String: String]? = nil, body: String) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

extension XCTestCase {
    @MainActor func waitForCondition(timeout: TimeInterval = 2, _ condition: @escaping () -> Bool) async {
        await fulfillment(of: [expectation(for: NSPredicate { _, _ in condition() }, evaluatedWith: nil)], timeout: timeout)
    }
}

func makeJPEGDataURL(_ raw: String) -> String {
    "data:image/jpeg;base64," + Data(raw.utf8).base64EncodedString()
}

func assertContainsAll(_ text: String, _ expected: [String], file: StaticString = #filePath, line: UInt = #line) {
    for item in expected { XCTAssertTrue(text.contains(item), "missing \(item) in \(text)", file: file, line: line) }
}

extension URLRequest {
    var testHTTPBodyData: Data {
        if let body = httpBody, !body.isEmpty { return body }
        guard let stream = httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

/// The voice bridge's token answer, served to URLSession.shared without a Mac.
final class BridgeStub: URLProtocol {
    static let address = "http://voice-bridge.test/voice/0123456789abcdef"
    static let liveAddress = "http://voice-live-bridge.test/voice/0123456789abcdef"
    static let secureLiveAddress = "https://voice-live-bridge.test/voice/0123456789abcdef"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var screenshots: [String] = []
    nonisolated(unsafe) private static var uploadedImages: [String] = []
    nonisolated(unsafe) private static var screenError: (status: Int, body: String)?
    nonisolated(unsafe) private static var screenTransportError: Error?
    nonisolated(unsafe) private static var screenDescriptionOverride: String?
    static var screenshotSchemes: [String] { lock.withLock { screenshots } }
    static var capturedImages: [String] { lock.withLock { uploadedImages } }

    static func resetScreenshots() {
        lock.withLock {
            screenshots.removeAll(); uploadedImages.removeAll()
            screenError = nil; screenTransportError = nil; screenDescriptionOverride = nil
        }
    }
    static func failScreen(status: Int, body: String) { lock.withLock { screenTransportError = nil; screenError = (status, body) } }
    static func failScreen(error: Error) { lock.withLock { screenError = nil; screenTransportError = error } }
    static func setScreenDescription(_ text: String?) { lock.withLock { screenError = nil; screenTransportError = nil; screenDescriptionOverride = text } }

    override class func canInit(with request: URLRequest) -> Bool { ["voice-bridge.test", "voice-live-bridge.test"].contains(request.url?.host()) }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var statusCode = 200
        let body: String
        if request.url?.host() == "voice-live-bridge.test" {
            switch request.url?.lastPathComponent {
            case "session": body = #"{"sdp":"sdp-answer"}"#
            case "screen":
                let image = ((try? JSONSerialization.jsonObject(with: request.testHTTPBodyData)) as? [String: Any])?["image"] as? String
                let (failure, transportError, overrideText) = Self.lock.withLock { () -> ((Int, String)?, Error?, String?) in
                    Self.screenshots.append(request.url?.scheme ?? "")
                    if let image { Self.uploadedImages.append(image) }
                    return (Self.screenError, Self.screenTransportError, Self.screenDescriptionOverride)
                }
                if let transportError { client?.urlProtocol(self, didFailWithError: transportError); return }
                if let failure {
                    (statusCode, body) = failure
                } else if let overrideText {
                    body = (try? JSONSerialization.data(withJSONObject: ["text": overrideText])).flatMap { String(data: $0, encoding: .utf8) } ?? #"{"text":""}"#
                } else {
                    body = image == makeJPEGDataURL("first synthetic screenshot") ? #"{"text":"First screen description"}"#
                        : image == makeJPEGDataURL("second synthetic screenshot") ? #"{"text":"Second screen description"}"#
                        : #"{"text":"Unrecognized screenshot"}"#
                }
            default: body = #"{"live":true,"model":"gpt-live-1.1","local_tools":["get_ios_version","look","open_app","do"]}"#
            }
        } else {
            body = #"{"value":"ek_test","model":"gpt-realtime","local_tools":["get_ios_version","look","do"]}"#
        }
        respond(status: statusCode, body: body)
    }
    override func stopLoading() {}
}

/// A voice bridge in trouble: one host no longer knows the address, the other never answers in time.
final class BridgeTroubleStub: URLProtocol {
    static let gone = "http://voice-bridge-gone.test/voice/0123456789abcdef"
    static let slow = "http://voice-bridge-slow.test/voice/0123456789abcdef"
    override class func canInit(with request: URLRequest) -> Bool {
        ["voice-bridge-gone.test", "voice-bridge-slow.test"].contains(request.url?.host())
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard request.url?.host() == "voice-bridge-gone.test" else {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        respond(status: 404, body: #"{"error":"unknown token"}"#)
    }
    override func stopLoading() {}
}

/// A voice bridge stub whose `/token` response stays suspended until released by the test.
final class DelayedBridgeStub: URLProtocol, @unchecked Sendable {
    static let address = "http://voice-delayed-bridge.test/voice/0123456789abcdef"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var pending: [DelayedBridgeStub] = []
    nonisolated(unsafe) private static var onTokenRequest: (@Sendable () -> Void)?
    private var completed = false

    static func reset(onTokenRequest: (@Sendable () -> Void)? = nil) {
        lock.withLock {
            pending.removeAll()
            self.onTokenRequest = onTokenRequest
        }
    }

    static func releaseAll() {
        let waiting = lock.withLock { () -> [DelayedBridgeStub] in
            let current = pending
            pending.removeAll()
            return current
        }
        for stub in waiting {
            stub.completeIfNeeded()
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host() == "voice-delayed-bridge.test"
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let notify = Self.lock.withLock { () -> (@Sendable () -> Void)? in
            Self.pending.append(self)
            return Self.onTokenRequest
        }
        notify?()
    }

    override func stopLoading() {
        Self.lock.withLock {
            completed = true
            Self.pending.removeAll { $0 === self }
        }
    }

    private func completeIfNeeded() {
        let shouldFinish = Self.lock.withLock { () -> Bool in
            guard !completed else { return false }
            completed = true
            return true
        }
        guard shouldFinish, request.url != nil else { return }
        respond(body: #"{"value":"ek_delayed","model":"gpt-realtime","local_tools":["get_ios_version","look","do"]}"#)
    }
}

/// OpenAI's client_secrets endpoint, served without the network: it keeps the session Poki asked for.
final class OpenAIStub: URLProtocol {
    nonisolated(unsafe) static var session: [String: Any]?
    nonisolated(unsafe) static var responsesReply: (status: Int, body: String)?
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "api.openai.com" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.session = (try? JSONSerialization.jsonObject(with: request.testHTTPBodyData) as? [String: Any])?["session"] as? [String: Any]
        if request.url?.path() == "/v1/responses", let reply = Self.responsesReply {
            respond(status: reply.status, body: reply.body)
            return
        }
        let reply = request.url?.path() == "/v1/live/sessions" ? #"{"transport":{"sdp":"sdp-answer"}}"# : #"{"value":"ek_test"}"#
        respond(body: reply)
    }
    override func stopLoading() {}
}

/// The Realtime connection: the test plays the server's events in and sees what was sent and whether it was closed.
final class FakeConnection: VoiceConnection, @unchecked Sendable {
    var onEvent: (@MainActor ([String: Any]) -> Void)?
    var onSend: (@MainActor ([String: Any]) -> Void)?
    var onClosed: (@MainActor (String) -> Void)?
    private(set) var closed = false
    private(set) var sent: [[String: Any]] = []
    private(set) var liveAnswer: String?
    private(set) var remoteVolume = 1.0
    @MainActor var remoteSpeech = false
    @MainActor var remoteSpeechSampleOverride: RemoteSpeechSample?
    @MainActor private(set) var releasedAudioCapture = false
    @MainActor var failNetworkPath = false
    var failSend = false
    var shouldSend: (([String: Any]) -> Bool)?
    var acknowledgesImages = true
    @MainActor var openingCaptureRunning: Bool? = true
    @MainActor private(set) var transportOpened = false
    @MainActor private(set) var attachedOpeningCapture: OpeningVoiceCapture?
    @MainActor var openingAudio: OpeningAudioProbe?
    @MainActor var onBeforeStartOpeningCapture: (@MainActor () -> Void)?

    @MainActor func startOpeningCapture(session: Int) throws -> OpeningVoiceCapture? {
        onBeforeStartOpeningCapture?()
        guard let openingAudio else { return nil }
        let capture = try openingAudio.makeCapture(session: session)
        if openingAudio.startRealCapture { openingCaptureRunning = nil }
        useOpeningCapture(capture)
        return capture
    }

    @MainActor func useOpeningCapture(_ capture: OpeningVoiceCapture?) { attachedOpeningCapture = capture }

    @MainActor func ensureOpeningCaptureRunning(_ capture: OpeningVoiceCapture) -> Bool {
        openingCaptureRunning ?? capture.audio.ensureRunning()
    }

    @MainActor func connect(secret: String, base: URL?, microphone: Bool, direct: Bool) async throws {
        attachRecordingIfNeeded()
        if failNetworkPath { throw VoiceError.noPath("failed") }
        transportOpened = true
    }

    @MainActor func connectLive(microphone: Bool, direct: Bool, exchange: (String) async throws -> String) async throws {
        attachRecordingIfNeeded()
        if failNetworkPath { throw VoiceError.noPath("failed") }
        liveAnswer = try await exchange("sdp-offer")
        transportOpened = true
    }

    @MainActor private func attachRecordingIfNeeded() {
        guard let capture = attachedOpeningCapture, let openingAudio else { return }
        _ = capture.audio.initialize(with: openingAudio)
        _ = capture.audio.initializeRecording()
        _ = capture.audio.startRecording()
    }

    func send(_ event: [String: Any]) -> Bool {
        if failSend { return false }
        if let shouldSend, !shouldSend(event) { return false }
        sent.append(event)
        if acknowledgesImages, let item = event["item"] as? [String: Any],
           let parts = item["content"] as? [[String: Any]], parts.first?["type"] as? String == "input_image",
           let id = item["id"] as? String {
            Task { @MainActor in self.play(["type": "conversation.item.done", "item": ["id": id, "status": "completed"]]) }
        }
        if let onSend {
            Task { @MainActor in onSend(event) }
        }
        return true
    }

    func setRemoteVolume(_ value: Double) { remoteVolume = value }
    func hasRemoteSpeech() async -> Bool { await MainActor.run { remoteSpeech } }
    func remoteSpeechSample() async -> RemoteSpeechSample {
        await MainActor.run {
            if let override = remoteSpeechSampleOverride { return override }
            return remoteSpeech ? .active(freshMedia: true) : .quiet
        }
    }
    @MainActor func releaseAudioCapture() { releasedAudioCapture = true }
    func diagnose(_ write: @escaping @MainActor (String) -> Void) {}

    @MainActor func close() {
        closed = true
        if let capture = attachedOpeningCapture {
            _ = capture.audio.stopRecording()
            attachedOpeningCapture = nil
        }
    }

    @MainActor func play(_ events: [String: Any]...) { for event in events { onEvent?(event) } }

    @MainActor func backend(_ type: String, _ fields: [String: Any] = [:], delegation: String? = "d1") {
        play(["type": "response.event", "delegation_id": delegation as Any? ?? NSNull(), "event": fields.merging(["type": type]) { _, type in type }])
    }

    @MainActor func call(_ id: String, _ name: String, arguments: String = "{}", delegation: String? = "d1") {
        backend("response.output_item.done", ["item": ["type": "function_call", "call_id": id, "name": name, "arguments": arguments]], delegation: delegation)
    }

    @MainActor func playToolCall(_ id: String, _ name: String, arguments: String = "{}", responseID: String? = "r1",
                                 withDone: Bool = true, includeResponseID: Bool = false) {
        if let responseID { play(["type": "response.created", "response": ["id": responseID]]) }
        playToolItem(id, name, arguments: arguments, responseID: includeResponseID ? responseID : nil)
        if withDone, let responseID { play(["type": "response.done", "response": ["id": responseID]]) }
    }

    @MainActor func playToolItem(_ id: String, _ name: String, arguments: String = "{}", responseID: String? = nil) {
        var event: [String: Any] = ["type": "response.output_item.done",
                                    "item": ["type": "function_call", "call_id": id, "name": name, "arguments": arguments]]
        if let responseID { event["response_id"] = responseID }
        play(event)
    }

    @MainActor func playSpokenReply(id: String, transcript: String? = nil) {
        play(["type": "response.created", "response": ["id": id]], ["type": "output_audio_buffer.started"])
        if let transcript { play(["type": "response.output_audio_transcript.done", "transcript": transcript]) }
        play(["type": "response.done", "response": ["id": id]], ["type": "output_audio_buffer.stopped"])
    }

    @MainActor func playTranscription(_ transcript: String, itemID: String? = nil, source: String? = nil) {
        var event: [String: Any] = ["type": "conversation.item.input_audio_transcription.completed", "transcript": transcript]
        if let itemID { event["item_id"] = itemID }
        if let source { event["source"] = source }
        play(event)
    }

    @MainActor func playUserSpeech(_ transcript: String, itemID: String? = nil, commit: Bool = false, source: String? = nil) {
        var started: [String: Any] = ["type": "input_audio_buffer.speech_started"]
        var stopped: [String: Any] = ["type": "input_audio_buffer.speech_stopped"]
        if let itemID { started["item_id"] = itemID; stopped["item_id"] = itemID }
        if let source { started["source"] = source }
        play(started, stopped)
        if commit, let itemID { play(["type": "input_audio_buffer.committed", "item_id": itemID]) }
        playTranscription(transcript, itemID: itemID, source: source)
    }

    @MainActor func playRealtimeCommit(_ itemID: String, transcript: String? = nil, source: String? = nil, speech: Bool = false) {
        if speech {
            play(["type": "input_audio_buffer.speech_started", "item_id": itemID],
                 ["type": "input_audio_buffer.speech_stopped", "item_id": itemID])
        }
        play(["type": "input_audio_buffer.committed", "item_id": itemID])
        if let transcript { playTranscription(transcript, itemID: itemID, source: source) }
    }

    @MainActor func playDelegation(_ id: String, responseID: String? = nil, offsetMS: Int? = nil) {
        var info: [String: Any] = ["id": id]
        if let responseID { info["response_id"] = responseID }
        var event: [String: Any] = ["type": "session.delegation.created", "delegation": info]
        if let offsetMS { event["offset_ms"] = offsetMS }
        play(event)
    }

    @MainActor func playLiveTranscript(_ delta: String, role: String = "input", startMS: Int? = nil, endMS: Int? = nil,
                                       source: String? = nil, itemID: String? = nil) {
        var event: [String: Any] = ["type": "session.\(role)_transcript.delta", "delta": delta]
        if let startMS { event["start_ms"] = startMS }
        if let endMS { event["end_ms"] = endMS }
        if let source { event["source"] = source }
        if let itemID { event["item_id"] = itemID }
        play(event)
    }

    @MainActor func playLiveTurn(_ delta: String, delegation: String? = nil, startMS: Int? = 0, endMS: Int? = 400,
                                 source: String? = nil, itemID: String? = nil, offsetMS: Int? = nil, responseID: String? = nil) {
        playLiveTranscript(delta, startMS: startMS, endMS: endMS, source: source, itemID: itemID)
        if let delegation { playDelegation(delegation, responseID: responseID, offsetMS: offsetMS) }
    }

    func failFirstInputImage() -> () -> Int {
        let attempts = LockedBox(0)
        shouldSend = { event in
            guard Self.isInputImageEvent(event) else { return true }
            let next = attempts.get() + 1
            attempts.set(next)
            return next > 1
        }
        return { attempts.get() }
    }

    func blockAllInputImages() { shouldSend = { !Self.isInputImageEvent($0) } }

    var notes: [String] {
        sent.compactMap { event in
            guard let item = event["item"] as? [String: Any], item["role"] as? String == "system" else { return nil }
            return (item["content"] as? [[String: Any]])?.first?["text"] as? String
        }
    }

    func toolOutputs(forCallID id: String) -> [String] {
        sent.compactMap { ($0["item"] as? [String: Any]).flatMap { $0["call_id"] as? String == id ? $0["output"] as? String : nil } }
    }
    func toolOutput(forCallID id: String) -> String? { toolOutputs(forCallID: id).first }
    func toolOutputIndex(forCallID id: String) -> Int? { sent.firstIndex { ($0["item"] as? [String: Any])?["call_id"] as? String == id } }
    var responseCreateIndices: [Int] { sent.indices.filter { sent[$0]["type"] as? String == "response.create" } }
    var responseCreateCount: Int { responseCreateIndices.count }
    func hasSent(type: String) -> Bool { sent.contains { $0["type"] as? String == type } }
    func sentEvents(type: String) -> [[String: Any]] { sent.filter { $0["type"] as? String == type } }
    var deletedItemIDs: [String] { sentEvents(type: "conversation.item.delete").compactMap { $0["item_id"] as? String } }

    var sentInputImages: [(index: Int, id: String, url: String)] {
        sent.indices.compactMap { index in
            guard let item = sent[index]["item"] as? [String: Any], item["role"] as? String == "user",
                  let part = (item["content"] as? [[String: Any]])?.first, part["type"] as? String == "input_image" else { return nil }
            return (index: index, id: item["id"] as? String ?? "", url: part["image_url"] as? String ?? "")
        }
    }

    static func isInputImageEvent(_ event: [String: Any]) -> Bool {
        ((event["item"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["type"] as? String == "input_image"
    }

    func assertImageOutputResponseOrder(callID: String, message: String = "image must precede tool output and response.create",
                                        file: StaticString = #filePath, line: UInt = #line) {
        guard let imageIndex = sentInputImages.first?.index,
              let outputIndex = toolOutputIndex(forCallID: callID),
              let askIndex = responseCreateIndices.first else {
            return XCTFail(message, file: file, line: line)
        }
        XCTAssertLessThan(imageIndex, outputIndex, file: file, line: line)
        XCTAssertLessThan(outputIndex, askIndex, file: file, line: line)
    }
}

final class OpeningAudioProbe: NSObject, RTCAudioDeviceDelegate, @unchecked Sendable {
    let preferredInputSampleRate = 48_000.0
    let preferredOutputSampleRate = 48_000.0
    let preferredInputIOBufferDuration = 0.01
    let preferredOutputIOBufferDuration = 0.01
    private let lock = NSLock()
    private var _sent: [Int16] = []
    private var _deliveredSampleTimes: [Double] = []
    var sent: [Int16] { lock.withLock { _sent } }
    var deliveredSampleTimes: [Double] { lock.withLock { _deliveredSampleTimes } }
    var transcriptions: [[Int16]] = []
    var notices: [String] = []
    var textTasks: [String] = []
    var speechAuthorization = SFSpeechRecognizerAuthorizationStatus.authorized
    var permissionAnswer = SFSpeechRecognizerAuthorizationStatus.authorized
    var transcription = ""
    var transcribeSamples: (([Int16]) -> String)?
    var transcriptionFails = false
    var permissionRequests = 0
    var playoutRequests = 0
    var announceObservedCaptureStopped: [Bool] = []
    var zeroInputRecoveryEnabled: Bool?
    var notificationCenter = NotificationCenter()
    var isInBackground = false
    var startRealCapture = false
    var uptime: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    var queryAudioUnitRunState: @MainActor (AudioComponentInstance) -> OpeningVoiceAudio.AudioUnitRunState = OpeningVoiceAudio.queryCoreAudioRunState
    var onLifecycleHandled: (@MainActor (OpeningAudioRecoveryPolicy.RestartTrigger) -> Void)?
    private(set) var audio: OpeningVoiceAudio!

    @MainActor func makeCapture(session: Int) throws -> OpeningVoiceCapture {
        let audio = OpeningVoiceAudio(
            session: session,
            zeroInputRecoveryEnabled: zeroInputRecoveryEnabled,
            notificationCenter: notificationCenter,
            uptime: uptime,
            sleep: sleep,
            isInputMuted: { false },
            isInBackground: { self.isInBackground },
            queryAudioUnitRunState: { self.queryAudioUnitRunState($0) },
            onLifecycleHandled: { self.onLifecycleHandled?($0) }
        )
        if startRealCapture { try audio.startCapture() }
        self.audio = audio
        return OpeningVoiceCapture(audio: audio)
    }

    @MainActor var speech: OpeningSpeech {
        OpeningSpeech(authorizationStatus: { self.speechAuthorization }, requestAuthorization: {
            self.permissionRequests += 1
            self.speechAuthorization = self.permissionAnswer
            return self.speechAuthorization
        }, transcribe: { buffer in
            guard self.speechAuthorization == .authorized else { return "" }
            let samples = Array(UnsafeBufferPointer(start: buffer.int16ChannelData![0], count: Int(buffer.frameLength)))
            self.transcriptions.append(samples)
            if self.transcriptionFails { throw VoiceError.noWebRTC }
            return self.transcribeSamples?(samples) ?? self.transcription
        }, sendText: { text in
            self.textTasks.append(text)
            return true
        }, announce: { notice in
            let before = self.sent.count
            self.feed(480, sample: 777)
            self.announceObservedCaptureStopped.append(self.sent.count == before && !self.audio.isInitialized)
            self.notices.append(notice)
        })
    }

    func feed(_ frames: Int, sample: Int16 = 0, sampleTime: AVAudioFramePosition = 0) {
        let buffer = try! makeMonoPCM16Buffer(frames: frames, value: sample)
        audio.input(buffer, at: AVAudioTime(sampleTime: sampleTime, atRate: 48_000))
    }

    var deliverRecordedData: RTCAudioDeviceDeliverRecordedDataBlock {
        { [weak self] _, timestamp, _, count, buffer, _, _ in
            guard let self else { return noErr }
            self.lock.withLock {
                self._deliveredSampleTimes.append(timestamp.pointee.mSampleTime)
                if let data = buffer?.pointee.mBuffers.mData?.assumingMemoryBound(to: Int16.self) {
                    self._sent.append(contentsOf: UnsafeBufferPointer(start: data, count: Int(count)))
                }
            }
            return noErr
        }
    }
    var getPlayoutData: RTCAudioDeviceGetPlayoutDataBlock {
        { [weak self] _, _, _, _, _ in
            self?.playoutRequests += 1
            return noErr
        }
    }
    func notifyAudioInputParametersChange() {}
    func notifyAudioOutputParametersChange() {}
    func notifyAudioInputInterrupted() {}
    func notifyAudioOutputInterrupted() {}
    func dispatchAsync(_ block: @escaping () -> Void) { block() }
    func dispatchSync(_ block: @escaping () -> Void) { block() }
}

/// Time the test moves by hand: a wait finishes once the test has advanced past its end.
@MainActor
final class FakeTime {
    var now = Date(timeIntervalSince1970: 1_000_000)
    private var waiting: [(until: Date, done: CheckedContinuation<Void, Never>)] = []

    var clock: VoiceClock {
        VoiceClock(now: { self.now }, uptimeMS: { UInt64(max(1, Int64((self.now.timeIntervalSince1970 * 1000).rounded()))) }, sleep: { duration in
            let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
            let until = self.now.addingTimeInterval(seconds)
            await withCheckedContinuation { self.waiting.append((until, $0)) }
        })
    }

    func advance(_ seconds: TimeInterval) async {
        await settle()
        now += seconds
        let due = waiting.filter { $0.until <= now }
        waiting.removeAll { $0.until <= now }
        due.forEach { $0.done.resume() }
        await settle()
    }

    /// Lets the model's own tasks (a step, a wait) run up to their next suspension.
    func settle() async { for _ in 0..<50 { await Task.yield() } }
}

@MainActor
final class FakeSubscriptionVoice: SubscriptionVoice {
    private var onEvent: ((String, [String: Any]) -> Void)?
    private var onTool: ((String, String) async -> PhoneAnswer)?
    private(set) var prepareCount = 0
    private(set) var startCount = 0
    var onPrepare: (@MainActor () async -> Void)?

    func prepare(onEvent: @escaping (String, [String: Any]) -> Void, onTool: @escaping (String, String) async -> PhoneAnswer) async throws {
        prepareCount += 1
        self.onEvent = onEvent
        self.onTool = onTool
        if let onPrepare { await onPrepare() }
    }

    func start(offer: String) async throws -> String {
        startCount += 1
        return "fixture-sdp-answer"
    }

    func stop() { onEvent = nil; onTool = nil }
    func notify(_ method: String, _ params: [String: Any]) { onEvent?(method, params) }
    func userDelta(_ text: String) { notify("thread/realtime/transcript/delta", ["role": "user", "delta": text]) }
    func userSaid(_ text: String, source: String? = nil) {
        var params: [String: Any] = ["role": "user", "text": text]
        if let source { params["source"] = source }
        notify("thread/realtime/transcript/done", params)
    }
    func callTool(_ name: String, _ arguments: String) async -> PhoneAnswer? { await onTool?(name, arguments) }
    func assertTool(_ name: String, _ arguments: String = "{}", failed: Bool, _ message: String = "",
                    file: StaticString = #filePath, line: UInt = #line) async {
        let answer = await callTool(name, arguments)
        XCTAssertEqual(answer?.failed, failed, message, file: file, line: line)
    }
}

actor VoiceRunnerTransport: HTTPTransport {
    let firstStarted: XCTestExpectation
    let firstMayFinish: AsyncStream<Void>
    private(set) var operations: [String] = []

    init(firstStarted: XCTestExpectation, firstMayFinish: AsyncStream<Void>) {
        self.firstStarted = firstStarted
        self.firstMayFinish = firstMayFinish
    }

    func send(method: String, url: URL, body: Data?, timeout: Double) async throws -> (status: Int, body: Data) {
        operations.append(url.path)
        if url.path == "/first" {
            firstStarted.fulfill()
            for await _ in firstMayFinish { break }
        }
        return (200, Data(#"{"value":{}}"#.utf8))
    }
}

final class LockedClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval
    init(_ initial: TimeInterval) { value = initial }
    var now: TimeInterval {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
    func read() -> TimeInterval { lock.withLock { value } }
}

final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ initial: Value) { value = initial }
    func get() -> Value { lock.withLock { value } }
    func set(_ newValue: Value) { lock.withLock { value = newValue } }
}

private enum WaiterRegistration<Result> { case immediate(Result), registered }

private func awaitWithTimeout<Result: Sendable>(
    timeout: Duration, timedOutValue: Result, cancelledValue: Result,
    register: (UUID, CheckedContinuation<Result, Never>) -> WaiterRegistration<Result>,
    remove: @escaping @Sendable (UUID) -> CheckedContinuation<Result, Never>?
) async -> Result {
    let id = UUID()
    let timeoutTask = Task {
        try? await Task.sleep(for: timeout)
        if !Task.isCancelled { remove(id)?.resume(returning: timedOutValue) }
    }
    let result = await withTaskCancellationHandler {
        await withCheckedContinuation { (c: CheckedContinuation<Result, Never>) in
            if case .immediate(let value) = register(id, c) { c.resume(returning: value) }
        }
    } onCancel: { remove(id)?.resume(returning: cancelledValue) }
    timeoutTask.cancel()
    return result
}

final class AsyncThresholdWaiter<Value: Comparable & Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var highest: Value?
    private var waiters: [(id: UUID, matches: (Value) -> Bool, continuation: CheckedContinuation<Value?, Never>)] = []

    func update(_ value: Value) {
        let waking: [CheckedContinuation<Value?, Never>] = lock.withLock {
            highest = highest.map { max($0, value) } ?? value
            let ready = waiters.filter { $0.matches(value) }.map(\.continuation)
            waiters.removeAll { $0.matches(value) }
            return ready
        }
        waking.forEach { $0.resume(returning: value) }
    }

    func wait(timeout: Duration = .seconds(5), description: String, where matches: @escaping (Value) -> Bool,
              file: StaticString = #filePath, line: UInt = #line) async -> Value? {
        let result = await awaitWithTimeout(timeout: timeout, timedOutValue: nil, cancelledValue: nil, register: { id, c in
            lock.withLock {
                if let current = highest, matches(current) { return .immediate(current) }
                if Task.isCancelled { return .immediate(nil) }
                waiters.append((id, matches, c)); return .registered
            }
        }, remove: { [weak self] id in
            self?.lock.withLock { self?.waiters.firstIndex(where: { $0.id == id }).map { self!.waiters.remove(at: $0).continuation } }
        })
        if result == nil { XCTFail("Timed out waiting for \(description)", file: file, line: line) }
        return result
    }
}

final class TestSignal: @unchecked Sendable {
    private enum WaitOutcome: Sendable { case signaled, timedOut, cancelled }
    private let lock = NSLock()
    private var count = 0
    private var waiters: [(id: UUID, target: Int, continuation: CheckedContinuation<WaitOutcome, Never>)] = []

    func signal() {
        let waking: [CheckedContinuation<WaitOutcome, Never>] = lock.withLock {
            count += 1
            let current = count
            let ready = waiters.filter { current >= $0.target }.map(\.continuation)
            waiters.removeAll { current >= $0.target }
            return ready
        }
        waking.forEach { $0.resume(returning: .signaled) }
    }

    func wait(count target: Int = 1, timeout: Duration = .seconds(5), allowCancellation: Bool = false,
              description: String, file: StaticString = #filePath, line: UInt = #line) async -> Bool {
        let outcome = await awaitWithTimeout(timeout: timeout, timedOutValue: .timedOut, cancelledValue: .cancelled, register: { id, c in
            lock.withLock {
                if count >= target { return .immediate(.signaled) }
                if Task.isCancelled { return .immediate(.cancelled) }
                waiters.append((id, target, c)); return .registered
            }
        }, remove: { [weak self] id in
            self?.lock.withLock { self?.waiters.firstIndex(where: { $0.id == id }).map { self!.waiters.remove(at: $0).continuation } }
        })
        switch outcome {
        case .signaled: return true
        case .timedOut: XCTFail("Timed out waiting for \(description) (target \(target))", file: file, line: line); return false
        case .cancelled:
            if !allowCancellation { XCTFail("Cancelled waiting for \(description) (target \(target))", file: file, line: line) }
            return false
        }
    }
}

final class TestEventQueue<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var buffered: [Element] = []
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Element?, Never>)] = []

    func push(_ element: Element) {
        let waiter: CheckedContinuation<Element?, Never>? = lock.withLock {
            if !waiters.isEmpty { return waiters.removeFirst().continuation }
            buffered.append(element); return nil
        }
        waiter?.resume(returning: element)
    }

    func next(timeout: Duration = .seconds(5), description: String, file: StaticString = #filePath, line: UInt = #line) async -> Element? {
        let event = await awaitWithTimeout(timeout: timeout, timedOutValue: nil, cancelledValue: nil, register: { id, c in
            lock.withLock {
                if !buffered.isEmpty { return .immediate(buffered.removeFirst()) }
                if Task.isCancelled { return .immediate(nil) }
                waiters.append((id, c)); return .registered
            }
        }, remove: { [weak self] id in
            self?.lock.withLock { self?.waiters.firstIndex(where: { $0.id == id }).map { self!.waiters.remove(at: $0).continuation } }
        })
        if event == nil { XCTFail("Timed out waiting for \(description)", file: file, line: line) }
        return event
    }
}

final class ControllableSleep: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private let startedSignal = TestSignal()
    private let cancelledSignal = TestSignal()

    func sleep(_ duration: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let alreadyCancelled: Bool = lock.withLock {
                    if Task.isCancelled { return true }
                    waiters[id] = continuation; return false
                }
                startedSignal.signal()
                if alreadyCancelled { cancelledSignal.signal(); continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: { [weak self] in
            if let waiter = self?.lock.withLock({ self?.waiters.removeValue(forKey: id) }) {
                self?.cancelledSignal.signal(); waiter.resume(throwing: CancellationError())
            }
        }
    }

    func waitForSleepStarted(count: Int = 1, timeout: Duration = .seconds(5), description: String = "controllable sleep start",
                             file: StaticString = #filePath, line: UInt = #line) async -> Bool {
        await startedSignal.wait(count: count, timeout: timeout, description: description, file: file, line: line)
    }

    func waitForSleepCancelled(count: Int = 1, timeout: Duration = .seconds(5), description: String = "controllable sleep cancellation",
                               file: StaticString = #filePath, line: UInt = #line) async -> Bool {
        await cancelledSignal.wait(count: count, timeout: timeout, description: description, file: file, line: line)
    }

    func releaseAll() {
        let pending = lock.withLock { let v = Array(waiters.values); waiters.removeAll(); return v }
        pending.forEach { $0.resume(throwing: CancellationError()) }
    }
}

func awaitTask<T: Sendable>(_ task: Task<T, Never>, timeout: Duration = .seconds(5), description: String,
                            file: StaticString = #filePath, line: UInt = #line) async -> T? {
    let done = TestSignal()
    let resultBox = LockedBox<T?>(nil)
    let watcher = Task { resultBox.set(await task.value); done.signal() }
    defer { watcher.cancel() }
    guard await done.wait(timeout: timeout, description: description, file: file, line: line) else { task.cancel(); return nil }
    return resultBox.get()
}

@MainActor
struct VoiceLogCapture {
    let marker: String
    init(_ label: String = "voice-test") { marker = "\(label)-\(UUID().uuidString)"; AppLog.shared.add("test", marker) }
    func lines() -> [String] { Array(AppLog.shared.lines.drop(while: { !$0.hasSuffix(marker) }).dropFirst()) }
    func joined() -> String { lines().joined(separator: "\n") }
}

/// One VoiceModel with its connections, fake clock, microphone hold trace, and ready cue counter.
final class VoiceHarness {
    let voice: VoiceModel
    let time: FakeTime
    private(set) var links: [FakeConnection] = []
    private(set) var microphone: [Bool] = []
    private(set) var readyCues = 0
    var link: FakeConnection { links.last! }

    @MainActor init(
        time: FakeTime? = nil, failFirstNetworkPath: Bool = false, openingAudio: OpeningAudioProbe? = nil,
        onBeforeStartOpeningCapture: (@MainActor () -> Void)? = nil,
        recentAppAudio: @escaping @MainActor () async -> AppAudioContext? = { nil },
        codex: (any SubscriptionVoice)? = nil, storage: PokiStorage, setDefaultBridge: Bool = true,
        audioNotificationCenter: NotificationCenter = .default,
        clearTap: @escaping @MainActor (String, String?, String?) async -> TapClearance = { _, _, _ in .clear },
        phoneTool: @escaping @MainActor (String, String) async -> PhoneAnswer = { _, _ in ("", false, nil) }
    ) {
        let time = time ?? FakeTime()
        self.time = time
        var made: (() -> FakeConnection)!
        var held: ((Bool) -> Void)!
        var cued: (() -> Void)!
        let uptime: @Sendable () -> TimeInterval
        if let customUptime = openingAudio?.uptime { uptime = customUptime }
        else { uptime = { ProcessInfo.processInfo.systemUptime } }
        voice = VoiceModel(
            clearTap: clearTap,
            phoneTool: { name, arguments, cancellation in
                await PhoneOperationCancellation.$current.withValue(cancellation) { await phoneTool(name, arguments) }
            },
            holdMicrophone: { held($0) }, readyCue: { cued() },
            connection: { onEvent, onClosed in let link = made(); link.onEvent = onEvent; link.onClosed = onClosed; return link },
            time: time.clock, monotonicUptime: uptime, openingSpeech: openingAudio?.speech ?? .system,
            recentAppAudio: recentAppAudio, codex: codex, storage: storage,
            audioNotificationCenter: audioNotificationCenter
        )
        made = { [unowned self] in
            let link = FakeConnection()
            link.failNetworkPath = failFirstNetworkPath && self.links.isEmpty
            link.openingAudio = openingAudio
            link.onBeforeStartOpeningCapture = onBeforeStartOpeningCapture
            self.links.append(link)
            return link
        }
        held = { [unowned self] in self.microphone.append($0) }
        cued = { [unowned self] in self.readyCues += 1 }
        if setDefaultBridge { _ = voice.setBridge(BridgeStub.address) }
        voice.onConversationEnded = { _, _ in }
    }

    @MainActor func connect() async { await voice.start() }
    @MainActor func liveTalk(address: String = BridgeStub.liveAddress) async { _ = voice.setBridge(address); await connect(); link.play(["type": "session.started"]) }
    @MainActor func talk() async { await voice.start(); link.play(["type": "session.created"]) }
    @MainActor func turn(_ said: String, _ answer: String, id: String) { link.playUserSpeech(said); link.playSpokenReply(id: id, transcript: answer) }
    @MainActor func enterBackground() { NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil) }
    @MainActor func enterForeground() { NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil) }
    @MainActor func startRemoteSpeech(duration: TimeInterval = 0.2) async { link.remoteSpeech = true; await time.advance(duration) }
    @MainActor func stopRemoteSpeech() async { link.remoteSpeech = false; for _ in 0..<3 { await time.advance(0.2) } }
    @MainActor func finishRemoteSpeech(speakDuration: TimeInterval = 0.2) async { await startRemoteSpeech(duration: speakDuration); await stopRemoteSpeech() }

    @MainActor func assertEndsInBackground(after seconds: TimeInterval, checkClosed: Bool = true, checkMicrophone: Bool = true,
                                           file: StaticString = #filePath, line: UInt = #line) async {
        await time.advance(seconds - 1)
        XCTAssertTrue(voice.isOn, file: file, line: line)
        await time.advance(1)
        XCTAssertFalse(voice.isOn, file: file, line: line)
        if checkClosed { XCTAssertTrue(link.closed, file: file, line: line) }
        if checkMicrophone { XCTAssertEqual(microphone, [true, false], file: file, line: line) }
    }

    @MainActor func assertEndedImmediatelyInBackground(checkClosed: Bool = true, checkMicrophone: Bool = true,
                                                     file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(voice.isOn, file: file, line: line)
        if checkClosed { XCTAssertTrue(link.closed, file: file, line: line) }
        if checkMicrophone { XCTAssertEqual(microphone, [true, false], file: file, line: line) }
    }

    @MainActor func assertQuietNoStallThenIdle(stallMessage: String, idleMessage: String,
                                               file: StaticString = #filePath, line: UInt = #line) async {
        XCTAssertFalse(voice.isOn, idleMessage, file: file, line: line)
        XCTAssertFalse(voice.lines.contains { $0.text.contains("The server did not answer") }, stallMessage, file: file, line: line)
        await time.advance(30)
        XCTAssertFalse(voice.lines.contains { $0.text.contains("The server did not answer") }, stallMessage, file: file, line: line)
    }
}

@MainActor
final class CodexBridgeMock {
    let threadID: String
    private(set) var sent: [[String: Any]] = []
    private(set) var startedHomePath: String?
    private var emit: (@MainActor (String) -> Void)?
    private(set) var codex: CodexVoice!

    init(
        storage: PokiStorage,
        threadID: String = "fixture-thread",
        sdpAnswer: String = "fixture-sdp-answer",
        realtimeError: [String: Any]? = nil,
        requireAccountKey: String? = nil,
        shouldFailSend: (([String: Any]) -> Bool)? = nil
    ) {
        self.threadID = threadID
        codex = CodexVoice(
            startBridge: { [weak self] homePath, next in
                self?.startedHomePath = homePath
                self?.emit = next
                return true
            },
            sendBridge: { [weak self] text in
                guard let self,
                      let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else { return false }
                self.sent.append(object)
                if let shouldFailSend, shouldFailSend(object) { return false }
                guard let method = object["method"] as? String, let id = object["id"] else { return true }
                switch method {
                case "account/read":
                    let hasAccount = requireAccountKey.map { (try? Keychain.read($0, service: storage.codexService)) != nil } ?? true
                    let accountValue: Any = hasAccount ? ["type": "chatgpt"] : NSNull()
                    self.push(["id": id, "result": ["account": accountValue]])
                case "thread/start":
                    self.push(["id": id, "result": ["thread": ["id": threadID]]])
                case "thread/realtime/start":
                    self.push(["id": id, "result": [:]])
                    if let realtimeError {
                        self.pushEvent("thread/realtime/error", realtimeError)
                        return true
                    }
                    self.push(["method": "thread/realtime/sdp", "params": ["threadId": threadID, "sdp": sdpAnswer]])
                default:
                    self.push(["id": id, "result": [:]])
                }
                return true
            },
            storage: storage
        )
    }

    func push(_ payload: [String: Any]) {
        guard let bytes = try? JSONSerialization.data(withJSONObject: payload) else { return }
        let text = String(decoding: bytes, as: UTF8.self)
        Task { @MainActor [weak self] in self?.emit?(text) }
    }

    func pushEvent(_ method: String, _ params: [String: Any] = [:], id: Any? = nil) {
        var fullParams = params
        fullParams["threadId"] = threadID
        var payload: [String: Any] = ["method": method, "params": fullParams]
        if let id { payload["id"] = id }
        push(payload)
    }

    func sentRequest(method: String) -> [String: Any]? {
        sent.first { $0["method"] as? String == method }
    }

    func replyResult(forID id: Int) -> [String: Any]? {
        sent.first { $0["id"] as? Int == id }?["result"] as? [String: Any]
    }

    func speechAppends() -> [String] {
        sent.compactMap { msg in
            guard msg["method"] as? String == "thread/realtime/appendSpeech",
                  let params = msg["params"] as? [String: Any] else { return nil }
            return params["text"] as? String
        }
    }
}

@MainActor
final class FakeNotesApp {
    var opened = 0
    var drafts: [String] = []
    var edits: [String] = []
    var sent = 0
    var looks = 0
    var draftCreations = 0
    var taps = 0
    var openedApps: [String] = []

    var useDeltaLookScreen = false
    var hollowFirstLook = false
    var unknownOnDraftCreate = false
    var draftCreateDelay: Duration?
    var returnAfterDraftCreate = false

    static let fullThreeElementScreen = """
    app: Notes   read: 2026-11-27T01:00:05Z (18 ms)
    elements (3):
     1 Button "新建备忘录" [340,800,44,44]
     2 TextView "周五" [16,120,360,400]
     3 Button "发送" [330,60,50,34]
    """

    static let deltaLookScreen = """
    app: Notes   read: 2026-11-27T01:00:05Z (19 ms)
    elements (3 on screen; only the changed are listed: + new, ~ moved; the 2 others keep their numbers, full=true lists all):
    ~2 TextView "周五" [16,130,360,400]
    """

    static func flattenActions(_ raw: [[String: Any]]) -> [[String: Any]] {
        raw.flatMap { action -> [[String: Any]] in
            if let steps = action["path"] as? [[String: Any]] { return flattenActions(steps) }
            if let path = action["path"] as? [String: Any], let steps = path["steps"] as? [[String: Any]] {
                return flattenActions(steps)
            }
            return [action]
        }
    }

    static func hitsElement(_ target: Any?, ref: Int, textContains: String, rect: CGRect) -> Bool {
        if let value = target as? Int { return value == ref }
        if let text = target as? String { return text.contains(textContains) }
        if let dict = target as? [String: Any] {
            if dict["ref"] as? Int == ref { return true }
            if let x = (dict["x"] as? NSNumber)?.doubleValue, let y = (dict["y"] as? NSNumber)?.doubleValue {
                return rect.contains(CGPoint(x: x, y: y))
            }
        }
        if let pt = target as? [NSNumber], pt.count >= 2 {
            return rect.contains(CGPoint(x: pt[0].doubleValue, y: pt[1].doubleValue))
        }
        return false
    }

    static let newNoteRect = CGRect(x: 340, y: 800, width: 44, height: 44)
    static let sendRect = CGRect(x: 330, y: 60, width: 50, height: 34)

    func screen() -> String {
        var lines = [
            "app: Notes   read: 2026-11-27T01:00:00Z (18 ms)",
            "elements (\(drafts.isEmpty ? 1 : 3)):",
            #" 1 Button "新建备忘录" [340,800,44,44]"#,
        ]
        if let latest = drafts.last {
            lines.append(#" 2 TextView "\#(latest)" [16,120,360,400]"#)
            lines.append(#" 3 Button "发送" [330,60,50,34]"#)
        }
        return lines.joined(separator: "\n")
    }

    func handle(name: String, arguments: String, sleep: (@MainActor (Duration) async -> Void)? = nil) async -> PhoneAnswer {
        let args = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any] ?? [:]
        switch name {
        case "open_app":
            opened += 1
            return (useDeltaLookScreen ? Self.fullThreeElementScreen : screen(), false, nil)
        case "look":
            looks += 1
            if hollowFirstLook, looks == 1 { return ("ok", false, nil) }
            if useDeltaLookScreen { return (Self.deltaLookScreen, false, nil) }
            return (unknownOnDraftCreate || draftCreateDelay != nil ? Self.fullThreeElementScreen : screen(), false, nil)
        case "do":
            let actions = Self.flattenActions(args["actions"] as? [[String: Any]] ?? [])
            if actions.contains(where: { $0["launch"] != nil }) {
                for action in actions {
                    if let launch = action["launch"] as? String { openedApps.append(launch) }
                }
                return (screen(), false, nil)
            }
            for action in actions {
                if action["tap"] != nil { taps += 1 }
                if Self.hitsElement(action["tap"], ref: 1, textContains: "新建", rect: Self.newNoteRect) {
                    if let delay = draftCreateDelay, let sleep { await sleep(delay) }
                    draftCreations += 1
                    if unknownOnDraftCreate {
                        return ("unknown: the bridge did not answer; the action may have run. Read the screen before trying again.", true, nil)
                    }
                    if returnAfterDraftCreate {
                        return (Self.fullThreeElementScreen, false, nil)
                    }
                    drafts.append("")
                }
                if Self.hitsElement(action["tap"], ref: 3, textContains: "发送", rect: Self.sendRect) || action["long_press"] != nil {
                    sent += 1
                }
                if let text = action["type"] as? String {
                    edits.append(text)
                    let clear = action["clear"] as? Bool ?? false
                    if drafts.isEmpty { drafts.append(text) }
                    else if clear { drafts[drafts.count - 1] = text }
                    else { drafts[drafts.count - 1] += text }
                }
            }
            return (useDeltaLookScreen ? Self.fullThreeElementScreen : screen(), false, nil)
        default:
            return ("ok", false, nil)
        }
    }
}

@MainActor
final class BackgroundTalkHereFixture {
    let clock: LockedClock
    let sleep = ControllableSleep()
    let lifecycleEvents = TestEventQueue<OpeningAudioRecoveryPolicy.RestartTrigger>()
    let audio = OpeningAudioProbe()
    let harness: VoiceHarness
    let activity = ActivityController()
    let talk: TalkActivity

    init(storage: PokiStorage, initialUptime: TimeInterval = 100.0,
         speechAuthorization: SFSpeechRecognizerAuthorizationStatus = .notDetermined,
         zeroInputRecoveryEnabled: Bool = true, startRealCapture: Bool = true,
         customSleep: (@Sendable (Duration) async throws -> Void)? = nil) {
        clock = LockedClock(initialUptime)
        audio.speechAuthorization = speechAuthorization
        audio.zeroInputRecoveryEnabled = zeroInputRecoveryEnabled
        audio.isInBackground = true
        audio.startRealCapture = startRealCapture
        audio.uptime = { [clock] in clock.read() }
        audio.sleep = customSleep ?? { [sleep] in try await sleep.sleep($0) }
        audio.onLifecycleHandled = { [lifecycleEvents] in lifecycleEvents.push($0) }
        harness = VoiceHarness(openingAudio: audio, storage: storage)
        activity.canStart = { false }
        talk = TalkActivity(voice: harness.voice, activity: activity, deviceName: { "Test iPhone" }, keepsActivity: { false })
    }

    func tearDown() { sleep.releaseAll(); harness.voice.stop(); activity.end() }

    func startLiveAndStop() async {
        await harness.liveTalk()
        harness.voice.stop()
        XCTAssertFalse(harness.voice.isOn)
    }

    func startWithGatedPermission(entered: TestSignal, released: TestSignal, allowCancellation: Bool = false,
                                  releaseDescription: String) -> Task<TalkHereOutcome, Never> {
        Task { @MainActor in
            await talk.startHere(presentSpeechPermission: { request in
                entered.signal()
                _ = await released.wait(timeout: .seconds(5), allowCancellation: allowCancellation, description: releaseDescription)
                return await request()
            })
        }
    }

    func postInterruptionEndedAndAssert(at uptime: TimeInterval, expectedLogSubstring: String, label: String, message: String,
                                        file: StaticString = #filePath, line: UInt = #line) async {
        clock.now = uptime
        let capture = VoiceLogCapture(label)
        audio.notificationCenter.post(name: AVAudioSession.interruptionNotification, object: nil,
                                      userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue])
        let trigger = await lifecycleEvents.next(timeout: .seconds(5), description: "\(label) interruption completion", file: file, line: line)
        XCTAssertEqual(trigger, .interruptionEnded, file: file, line: line)
        XCTAssertTrue(capture.lines().contains(where: { $0.contains(expectedLogSubstring) }), message, file: file, line: line)
    }
}

func makeMonoPCM16Buffer(frames: Int, value: Int16) throws -> AVAudioPCMBuffer {
    let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 1, interleaved: true))
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
    buffer.frameLength = AVAudioFrameCount(frames)
    let data = try XCTUnwrap(buffer.int16ChannelData?[0])
    data.update(repeating: value, count: frames)
    return buffer
}

func renderOpeningAudioPlayout(_ audio: OpeningVoiceAudio, frames: Int, fill: Int16 = 0) -> (status: OSStatus, samples: [Int16], silent: Bool) {
    var storage = [Int16](repeating: fill, count: frames)
    var flags: AudioUnitRenderActionFlags = []
    var timestamp = AudioTimeStamp()
    let status = storage.withUnsafeMutableBufferPointer { buffer -> OSStatus in
        var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
            mNumberChannels: 1,
            mDataByteSize: UInt32(frames * MemoryLayout<Int16>.stride),
            mData: buffer.baseAddress
        ))
        return audio.handleAudioUnitPlayout(ioActionFlags: &flags, inTimeStamp: &timestamp, inNumberFrames: UInt32(frames), ioData: &list)
    }
    return (status, storage, flags.contains(.unitRenderAction_OutputIsSilence))
}

func makeTestOversizedJPEG(width: Int, height: Int, noisy: Bool) throws -> Data {
    var pixels = [UInt8](repeating: 255, count: width * height * 4)
    if noisy {
        var state: UInt64 = 0x1234_5678_9ABC_DEF0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            pixels[index] = UInt8(truncatingIfNeeded: state >> 56)
            pixels[index + 1] = UInt8(truncatingIfNeeded: state >> 48)
            pixels[index + 2] = UInt8(truncatingIfNeeded: state >> 40)
        }
    } else {
        for y in 0..<height {
            for x in 0..<width {
                let offset = (y * width + x) * 4
                let stripe = ((x / 12) + (y / 12)) % 2 == 0
                pixels[offset] = UInt8((x * 255) / width)
                pixels[offset + 1] = UInt8((y * 255) / height)
                pixels[offset + 2] = stripe ? 220 : 40
            }
        }
    }
    let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
    let image = try XCTUnwrap(CGImage(
        width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
    ))
    return try XCTUnwrap(UIImage(cgImage: image).jpegData(compressionQuality: 1.0))
}

func withURLProtocols(_ classes: [AnyClass], _ body: () async throws -> Void) async rethrows {
    for cls in classes { URLProtocol.registerClass(cls) }
    defer { for cls in classes.reversed() { URLProtocol.unregisterClass(cls) } }
    try await body()
}

@MainActor
func withLocalization(_ language: String, _ body: () async throws -> Void) async rethrows {
    let saved = AppLocalization.shared.preference
    AppLocalization.shared.preference = language
    defer { AppLocalization.shared.preference = saved }
    try await body()
}

@MainActor
func withIsolatedAskPoki(app: AppModel, chat: ChatModel, _ body: () async throws -> Void) async rethrows {
    let originalApp = AskPoki.app
    let originalChat = AskPoki.chat
    AskPoki.install(app: app, chat: chat)
    defer {
        if let originalApp, let originalChat { AskPoki.install(app: originalApp, chat: originalChat) }
    }
    try await body()
}

@MainActor
func withSimulatorSettings(
    storage: PokiStorage,
    taskName: String,
    _ body: (AppModel, _ reactivate: () async -> Void) async throws -> Void
) async throws {
    let app = AppModel(launcher: FakeLauncher(), pairer: FakePairing(), automation: PKInProcess.shared(), storage: storage)
    let background = UIApplication.shared.beginBackgroundTask(withName: taskName)
    let prepared = await Task.detached { InProcessWDA.openThroughGate { PKInProcess.shared().prepare() } }.value
    XCTAssertEqual(prepared["ok"] as? Bool, true, "Simulator in-process automation must prepare: \(prepared)")
    app.inProcessReadyForProbe()
    let ownBundle = Bundle.main.bundleIdentifier
    var reactivated = false
    defer {
        if !reactivated, let ownBundle { _ = PKInProcess.shared().app(ownBundle, action: "activate") }
        app.stopSession()
        UIApplication.shared.endBackgroundTask(background)
    }
    let launchFailure = await Task.detached { PKInProcess.shared().app("com.apple.Preferences", action: "launch") }.value
    XCTAssertNil(launchFailure, "Settings must launch on the simulator: \(launchFailure ?? "")")
    try await body(app) {
        if let ownBundle {
            _ = await Task.detached { PKInProcess.shared().app(ownBundle, action: "activate") }.value
            reactivated = true
        }
    }
}
