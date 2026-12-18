import AVFoundation
import Foundation
import Speech
import XCTest
@testable import Poki

@MainActor
private final class StubStrictOnDeviceSpeechEngine: StrictOnDeviceSpeechEngine {
    var startedLocale: Locale?
    var requestedOnDeviceFlags: [Bool] = []
    var appendedChunks: [(Data, Double)] = []
    var endAudioCount = 0
    var cancelCount = 0

    private var onResult: (@MainActor (String, Bool) -> Void)?
    private var onError: (@MainActor (Error) -> Void)?

    func start(
        locale: Locale,
        requiresOnDeviceRecognition: Bool,
        onResult: @escaping @MainActor (String, Bool) -> Void,
        onError: @escaping @MainActor (Error) -> Void
    ) throws {
        startedLocale = locale
        requestedOnDeviceFlags.append(requiresOnDeviceRecognition)
        self.onResult = onResult
        self.onError = onError
    }

    func appendPCM16(_ data: Data, sampleRate: Double) {
        appendedChunks.append((data, sampleRate))
    }

    func endAudio() {
        endAudioCount += 1
    }

    func cancel() {
        cancelCount += 1
    }

    func emit(_ text: String, isFinal: Bool = false) {
        onResult?(text, isFinal)
    }

    func emitError(_ error: Error) {
        onError?(error)
    }
}

@MainActor
private final class CustomTestTranscriptionSession: FastVoiceTranscriptionSession {
    let providerKey: FastVoiceTranscriptionProviderKey
    var receivedChunks: [Data] = []
    var finishCount = 0
    var cancelCount = 0
    private var onPartial: (@MainActor (String) -> Void)?
    private var onFinal: (@MainActor (String) -> Void)?
    private var emittedFinal = false
    private var cancelled = false

    init(providerKey: FastVoiceTranscriptionProviderKey) {
        self.providerKey = providerKey
    }

    func start(
        onPartial: @escaping @MainActor (String) -> Void,
        onFinal: @escaping @MainActor (String) -> Void,
        onError: @escaping @MainActor (Error) -> Void
    ) async throws {
        self.onPartial = onPartial
        self.onFinal = onFinal
    }

    func append(_ pcm16LE: Data) {
        receivedChunks.append(pcm16LE)
    }

    func finish() {
        finishCount += 1
    }

    func cancel() {
        cancelled = true
        cancelCount += 1
        onPartial = nil
        onFinal = nil
    }

    func simulatePartial(_ text: String) {
        guard !cancelled, !emittedFinal else { return }
        onPartial?(text)
    }

    func simulateFinal(_ text: String) {
        guard !cancelled, !emittedFinal else { return }
        emittedFinal = true
        onFinal?(text)
    }
}

final class FastVoiceTranscriptionProviderTests: XCTestCase {
    private var createdSuiteNames: [String] = []
    private var createdKeychainServices: [String] = []

    override func tearDown() {
        for service in createdKeychainServices {
            Keychain.delete(FastVoiceTranscriptionStore.sonioxKeychainAccount, service: service)
            Keychain.delete(FastVoiceTranscriptionStore.bailianKeychainAccount, service: service)
        }
        createdKeychainServices.removeAll()
        for suite in createdSuiteNames {
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
        createdSuiteNames.removeAll()
        super.tearDown()
    }

    private func makeIsolatedStorage() -> PokiStorage {
        let token = UUID().uuidString
        let suite = "nz.zheha.poki.tests.fastvoice.\(token)"
        let service = "nz.zheha.poki.tests.keychain.\(token)"
        createdSuiteNames.append(suite)
        createdKeychainServices.append(service)
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return PokiStorage(
            defaults: defaults,
            appGroupDefaults: defaults,
            keychainService: service,
            codexService: "\(service).codex",
            codexHome: FileManager.default.temporaryDirectory.appendingPathComponent(token),
            pairingFileURL: FileManager.default.temporaryDirectory.appendingPathComponent("\(token)-pairing.plist")
        )
    }

    func testKeychainCredentialStoreIsolatesProvidersAndNeverWritesSecretsToUserDefaults() throws {
        let storage = makeIsolatedStorage()
        let sonioxKey = "test-soniox-111"
        let bailianKey = "test-bailian-222"

        XCTAssertNil(FastVoiceTranscriptionStore.apiKey(for: .soniox, storage: storage))
        XCTAssertNil(FastVoiceTranscriptionStore.apiKey(for: .bailian, storage: storage))

        try FastVoiceTranscriptionStore.saveAPIKey(sonioxKey, for: .soniox, storage: storage)
        try FastVoiceTranscriptionStore.saveAPIKey(bailianKey, for: .bailian, storage: storage)

        XCTAssertEqual(FastVoiceTranscriptionStore.apiKey(for: .soniox, storage: storage), sonioxKey)
        XCTAssertEqual(FastVoiceTranscriptionStore.apiKey(for: .bailian, storage: storage), bailianKey)
        XCTAssertNil(FastVoiceTranscriptionStore.apiKey(for: .system, storage: storage))

        // API keys must never be stored in UserDefaults.
        let defaultsDump = storage.defaults.dictionaryRepresentation().values.map { "\($0)" }.joined(separator: "\n")
        XCTAssertFalse(defaultsDump.contains(sonioxKey))
        XCTAssertFalse(defaultsDump.contains(bailianKey))

        // Removing Soniox key must leave Bailian key untouched.
        FastVoiceTranscriptionStore.removeAPIKey(for: .soniox, storage: storage)
        XCTAssertNil(FastVoiceTranscriptionStore.apiKey(for: .soniox, storage: storage))
        XCTAssertEqual(FastVoiceTranscriptionStore.apiKey(for: .bailian, storage: storage), bailianKey)

        // Saving whitespace clears the key cleanly.
        try FastVoiceTranscriptionStore.saveAPIKey("   ", for: .bailian, storage: storage)
        XCTAssertNil(FastVoiceTranscriptionStore.apiKey(for: .bailian, storage: storage))
    }

    @MainActor
    func testProviderResolutionNeverSendsAudioAcrossCloudVendors() throws {
        let storage = makeIsolatedStorage()
        var sonioxFactoryCalls = 0
        var bailianTransportCalls = 0
        var onDeviceEngineCalls = 0

        let registry = FastVoiceTranscriptionRegistry.makeDefault(
            sonioxFactory: { _, _ in
                sonioxFactoryCalls += 1
                return CustomTestTranscriptionSession(providerKey: .soniox)
            },
            bailianTransportFactory: {
                bailianTransportCalls += 1
                return URLSessionBailianWebSocketTransport()
            },
            onDeviceChecker: makeReadyChecker(),
            onDeviceEngineFactory: {
                onDeviceEngineCalls += 1
                return StubStrictOnDeviceSpeechEngine()
            }
        )

        // 1. User chooses Soniox with NO Soniox key while Bailian IS configured:
        //    must fall back to on-device (.system), NEVER cross-cloud to Bailian.
        try FastVoiceTranscriptionStore.saveAPIKey("test-bailian-only", for: .bailian, storage: storage)
        FastVoiceTranscriptionStore.setBailianRegion(.beijing, in: storage)
        FastVoiceTranscriptionStore.setBailianWorkspaceID("llm-valid01", in: storage)
        FastVoiceTranscriptionStore.setSelectedProvider(.soniox, in: storage)

        let sonioxMissingResult = try registry.makeSessionForCurrentSelection(storage: storage)
        XCTAssertEqual(
            sonioxMissingResult.resolution,
            .fallbackToSystem(requested: .soniox, reason: .missingAPIKey)
        )
        XCTAssertEqual(sonioxMissingResult.session.providerKey, .system)
        XCTAssertEqual(sonioxFactoryCalls, 0)
        XCTAssertEqual(bailianTransportCalls, 0)

        // 2. User chooses Bailian with NO Bailian key while Soniox IS configured:
        //    must fall back to on-device (.system), NEVER cross-cloud to Soniox.
        FastVoiceTranscriptionStore.removeAPIKey(for: .bailian, storage: storage)
        try FastVoiceTranscriptionStore.saveAPIKey("test-soniox-only", for: .soniox, storage: storage)
        FastVoiceTranscriptionStore.setSelectedProvider(.bailian, in: storage)

        let bailianMissingResult = try registry.makeSessionForCurrentSelection(storage: storage)
        XCTAssertEqual(
            bailianMissingResult.resolution,
            .fallbackToSystem(requested: .bailian, reason: .missingAPIKey)
        )
        XCTAssertEqual(bailianMissingResult.session.providerKey, .system)
        XCTAssertEqual(sonioxFactoryCalls, 0)

        // 3. User chooses Bailian with key but invalid workspace ID while Soniox IS configured:
        //    must fail explicitly with .invalidWorkspaceID, NEVER cross-cloud to Soniox.
        try FastVoiceTranscriptionStore.saveAPIKey("test-bailian-valid", for: .bailian, storage: storage)
        FastVoiceTranscriptionStore.setBailianWorkspaceID("evil.example.com", in: storage)

        XCTAssertThrowsError(try registry.makeSessionForCurrentSelection(storage: storage)) { error in
            XCTAssertEqual(error as? FastVoiceTranscriptionRegistryError, .invalidWorkspaceID)
        }
        XCTAssertEqual(sonioxFactoryCalls, 0)
        XCTAssertEqual(bailianTransportCalls, 0)

        // 4. User chooses On-Device Dictation while both cloud keys exist:
        //    stays strictly on-device and never invokes cloud factories.
        FastVoiceTranscriptionStore.setBailianWorkspaceID("llm-valid01", in: storage)
        FastVoiceTranscriptionStore.setSelectedProvider(.system, in: storage)
        let systemOnlyResult = try registry.makeSessionForCurrentSelection(storage: storage)
        XCTAssertEqual(systemOnlyResult.resolution, .use(.system))
        XCTAssertEqual(systemOnlyResult.session.providerKey, .system)
        XCTAssertEqual(sonioxFactoryCalls, 0)
        XCTAssertEqual(bailianTransportCalls, 0)

        // 5. User chooses Bailian with valid key + workspace ID: resolves to Bailian session only.
        FastVoiceTranscriptionStore.setSelectedProvider(.bailian, in: storage)
        let bailianValidResult = try registry.makeSessionForCurrentSelection(storage: storage)
        XCTAssertEqual(bailianValidResult.resolution, .use(.bailian))
        XCTAssertEqual(bailianValidResult.session.providerKey, .bailian)
        XCTAssertEqual(sonioxFactoryCalls, 0)
        XCTAssertEqual(onDeviceEngineCalls, 0)
    }

    @MainActor
    func testRegistrySupportsAddingCustomProviderWithoutModifyingExecutionLayer() async throws {
        let storage = makeIsolatedStorage()
        let registry = FastVoiceTranscriptionRegistry.makeDefault(onDeviceChecker: makeReadyChecker())
        let customKey = FastVoiceTranscriptionProviderKey.custom("acme-streaming")
        let createdSession = CustomTestTranscriptionSession(providerKey: customKey)

        registry.register(customKey) { _, _ in createdSession }
        XCTAssertTrue(registry.isRegistered(customKey))

        // Generic consumer interacts only through FastVoiceTranscriptionSession.
        let session: FastVoiceTranscriptionSession = try registry.makeSession(for: customKey, storage: storage)
        var partials: [String] = []
        var executedFinals: [String] = []
        var errors: [Error] = []

        try await session.start(
            onPartial: { partials.append($0) },
            onFinal: { executedFinals.append($0) },
            onError: { errors.append($0) }
        )

        let pcm = Data(repeating: 0x07, count: 640)
        session.append(pcm)
        createdSession.simulatePartial("打开")
        // Partial must update preview only and never trigger execution.
        XCTAssertEqual(partials, ["打开"])
        XCTAssertTrue(executedFinals.isEmpty)

        createdSession.simulateFinal("打开备忘录")
        createdSession.simulateFinal("重复终稿必须丢弃")
        XCTAssertEqual(executedFinals, ["打开备忘录"])
        XCTAssertEqual(createdSession.receivedChunks, [pcm])
        XCTAssertTrue(errors.isEmpty)
    }

    @MainActor
    func testSystemOnDeviceCheckerAndSessionEnforcePermissionsAndStrictOnDeviceRecognition() async throws {
        let locale = Locale(identifier: "zh_CN")

        // 1. Denied microphone permission fails before touching speech recognizer.
        let micDeniedChecker = SystemOnDeviceSpeechChecker(
            microphonePermission: { .denied },
            requestMicrophonePermission: { false },
            speechAuthorization: { .authorized },
            requestSpeechAuthorization: { .authorized },
            inspectRecognizer: { _ in (true, true, locale.identifier) }
        )
        XCTAssertEqual(micDeniedChecker.checkAvailability(locale: locale), .microphonePermissionDenied)
        let micDeniedEngine = StubStrictOnDeviceSpeechEngine()
        let micDeniedSession = StrictOnDeviceSpeechSession(
            request: FastVoiceTranscriptionRequest(locale: locale),
            checker: micDeniedChecker,
            engineFactory: { micDeniedEngine }
        )
        do {
            try await micDeniedSession.start(onPartial: { _ in }, onFinal: { _ in }, onError: { _ in })
            XCTFail("Expected microphonePermissionDenied")
        } catch let error as SystemOnDeviceSpeechError {
            XCTAssertEqual(error, .microphonePermissionDenied)
        }
        XCTAssertTrue(micDeniedEngine.requestedOnDeviceFlags.isEmpty)

        // 2. Denied and restricted speech permissions fail explicitly.
        let speechDeniedChecker = SystemOnDeviceSpeechChecker(
            microphonePermission: { .granted },
            requestMicrophonePermission: { true },
            speechAuthorization: { .denied },
            requestSpeechAuthorization: { .denied },
            inspectRecognizer: { _ in (true, true, locale.identifier) }
        )
        XCTAssertEqual(speechDeniedChecker.checkAvailability(locale: locale), .speechPermissionDenied)

        let speechRestrictedChecker = SystemOnDeviceSpeechChecker(
            microphonePermission: { .granted },
            requestMicrophonePermission: { true },
            speechAuthorization: { .restricted },
            requestSpeechAuthorization: { .restricted },
            inspectRecognizer: { _ in (true, true, locale.identifier) }
        )
        XCTAssertEqual(speechRestrictedChecker.checkAvailability(locale: locale), .speechPermissionRestricted)

        // 3. When device lacks on-device speech model (supportsOnDevice == false), MUST fail instead of
        //    silently uploading audio to Apple's cloud speech servers.
        let noOnDeviceChecker = SystemOnDeviceSpeechChecker(
            microphonePermission: { .granted },
            requestMicrophonePermission: { true },
            speechAuthorization: { .authorized },
            requestSpeechAuthorization: { .authorized },
            inspectRecognizer: { _ in (true, false, locale.identifier) }
        )
        XCTAssertEqual(
            noOnDeviceChecker.checkAvailability(locale: locale),
            .onDeviceRecognitionUnsupported(localeIdentifier: locale.identifier)
        )
        let blockedEngine = StubStrictOnDeviceSpeechEngine()
        let blockedSession = StrictOnDeviceSpeechSession(
            request: FastVoiceTranscriptionRequest(locale: locale),
            checker: noOnDeviceChecker,
            engineFactory: { blockedEngine }
        )
        do {
            try await blockedSession.start(onPartial: { _ in }, onFinal: { _ in }, onError: { _ in })
            XCTFail("Expected onDeviceRecognitionUnsupported")
        } catch let error as SystemOnDeviceSpeechError {
            XCTAssertEqual(error, .onDeviceRecognitionUnsupported(localeIdentifier: locale.identifier))
        }
        XCTAssertTrue(blockedEngine.requestedOnDeviceFlags.isEmpty)

        // 4. Ready on-device environment strictly forces requiresOnDeviceRecognition == true,
        //    reuses 16 kHz Int16LE PCM, emits final once, and discards late callbacks after cancel.
        let readyEngine = StubStrictOnDeviceSpeechEngine()
        let readySession = StrictOnDeviceSpeechSession(
            request: FastVoiceTranscriptionRequest(sampleRate: 16_000, locale: locale),
            checker: makeReadyChecker(localeIdentifier: locale.identifier),
            engineFactory: { readyEngine },
            sleep: { _ in try await Task.sleep(for: .seconds(60)) }
        )
        var partials: [String] = []
        var finals: [String] = []
        var errors: [Error] = []

        let preStartPCM = Data([0x01, 0x02, 0x03, 0x04])
        readySession.append(preStartPCM)

        try await readySession.start(
            onPartial: { partials.append($0) },
            onFinal: { finals.append($0) },
            onError: { errors.append($0) }
        )

        XCTAssertEqual(readyEngine.requestedOnDeviceFlags, [true])
        XCTAssertEqual(readyEngine.startedLocale, locale)
        XCTAssertEqual(readyEngine.appendedChunks.count, 1)
        XCTAssertEqual(readyEngine.appendedChunks.first?.0, preStartPCM)
        XCTAssertEqual(readyEngine.appendedChunks.first?.1, 16_000)

        readyEngine.emit("打开日历", isFinal: false)
        XCTAssertEqual(partials, ["打开日历"])
        XCTAssertTrue(finals.isEmpty)

        readyEngine.emit("打开日历看明天日程", isFinal: true)
        readyEngine.emit("迟到重复终稿", isFinal: true)
        XCTAssertEqual(finals, ["打开日历看明天日程"])
        XCTAssertTrue(errors.isEmpty)
        XCTAssertGreaterThanOrEqual(readyEngine.cancelCount, 1)

        // 5. Cancel discards late results and errors.
        let cancelEngine = StubStrictOnDeviceSpeechEngine()
        let cancelSession = StrictOnDeviceSpeechSession(
            request: FastVoiceTranscriptionRequest(sampleRate: 16_000, locale: locale),
            checker: makeReadyChecker(localeIdentifier: locale.identifier),
            engineFactory: { cancelEngine },
            sleep: { _ in try await Task.sleep(for: .seconds(60)) }
        )
        var cancelledFinals: [String] = []
        var cancelledErrors: [Error] = []
        try await cancelSession.start(
            onPartial: { _ in },
            onFinal: { cancelledFinals.append($0) },
            onError: { cancelledErrors.append($0) }
        )
        cancelSession.cancel()
        cancelEngine.emit("迟到结果", isFinal: true)
        cancelEngine.emitError(NSError(domain: "test", code: 1))
        XCTAssertTrue(cancelledFinals.isEmpty)
        XCTAssertTrue(cancelledErrors.isEmpty)

        // 6. Manual finish waits for authoritative isFinal ("打开" -> finish -> "打开设置") and times out safely otherwise.
        let finishEngine = StubStrictOnDeviceSpeechEngine()
        var finishPartials: [String] = []
        var finishFinals: [String] = []
        var finishErrors: [Error] = []
        var finishSleeps: [(Duration, CheckedContinuation<Void, Error>)] = []
        let finishSession = StrictOnDeviceSpeechSession(
            request: FastVoiceTranscriptionRequest(sampleRate: 16_000, locale: locale),
            checker: makeReadyChecker(localeIdentifier: locale.identifier),
            silenceDebounce: .milliseconds(650),
            finalResultTimeout: .seconds(3),
            engineFactory: { finishEngine },
            sleep: { duration in
                try await withCheckedThrowingContinuation { continuation in
                    Task { @MainActor in finishSleeps.append((duration, continuation)) }
                }
            }
        )
        try await finishSession.start(
            onPartial: { finishPartials.append($0) },
            onFinal: { finishFinals.append($0) },
            onError: { finishErrors.append($0) }
        )
        finishEngine.emit("打开", isFinal: false)
        finishSession.finish()
        XCTAssertEqual(finishEngine.endAudioCount, 1)
        XCTAssertTrue(finishFinals.isEmpty, "StrictOnDeviceSpeechSession must wait for isFinal instead of committing partial")
        finishEngine.emit("打开设置", isFinal: true)
        finishEngine.emit("重复终稿", isFinal: true)
        XCTAssertEqual(finishPartials, ["打开"])
        XCTAssertEqual(finishFinals, ["打开设置"])
        XCTAssertTrue(finishErrors.isEmpty)

        // 7. Manual finish without authoritative isFinal fails safely on timeout instead of executing partial.
        let timeoutEngine = StubStrictOnDeviceSpeechEngine()
        var timeoutFinals: [String] = []
        var timeoutErrors: [Error] = []
        var timeoutSleeps: [(Duration, CheckedContinuation<Void, Error>)] = []
        let timeoutSession = StrictOnDeviceSpeechSession(
            request: FastVoiceTranscriptionRequest(sampleRate: 16_000, locale: locale),
            checker: makeReadyChecker(localeIdentifier: locale.identifier),
            silenceDebounce: .milliseconds(650),
            finalResultTimeout: .seconds(3),
            engineFactory: { timeoutEngine },
            sleep: { duration in
                try await withCheckedThrowingContinuation { continuation in
                    Task { @MainActor in timeoutSleeps.append((duration, continuation)) }
                }
            }
        )
        try await timeoutSession.start(
            onPartial: { _ in },
            onFinal: { timeoutFinals.append($0) },
            onError: { timeoutErrors.append($0) }
        )
        timeoutEngine.emit("打开", isFinal: false)
        while timeoutSleeps.count < 1 { await Task.yield() }
        timeoutSession.finish()
        while timeoutSleeps.count < 2 { await Task.yield() }
        timeoutSleeps[1].1.resume()
        while timeoutErrors.isEmpty { await Task.yield() }
        XCTAssertTrue(timeoutFinals.isEmpty)
        XCTAssertEqual(timeoutErrors.count, 1)
        XCTAssertEqual(timeoutErrors.first as? SystemOnDeviceSpeechError, .finalResultTimedOut)
    }

    @MainActor
    func testStrictOnDeviceSessionAutoFinishesUnderAmbientAndSustainedNoiseAfterPartialStabilizes() async throws {
        let locale = Locale(identifier: "zh_CN")

        // 1. Light ambient noise (amplitude 450, above legacy 320 peak threshold) and isolated single-sample
        //    clicks must not keep resetting silence debounce once speech stops.
        let ambientEngine = StubStrictOnDeviceSpeechEngine()
        var ambientFinals: [String] = []
        var ambientErrors: [Error] = []
        let ambientSession = StrictOnDeviceSpeechSession(
            request: FastVoiceTranscriptionRequest(sampleRate: 16_000, locale: locale),
            checker: makeReadyChecker(localeIdentifier: locale.identifier),
            silenceDebounce: .milliseconds(120),
            finalResultTimeout: .seconds(1),
            engineFactory: { ambientEngine }
        )
        defer { ambientSession.cancel() }

        try await ambientSession.start(
            onPartial: { _ in },
            onFinal: { ambientFinals.append($0) },
            onError: { ambientErrors.append($0) }
        )
        ambientEngine.emit("打开设置", isFinal: false)

        let ambientNoisePCM = makePCM16Chunk(amplitude: 450, sampleCount: 320)
        var clickNoisePCM = makePCM16Chunk(amplitude: 0, sampleCount: 320)
        clickNoisePCM[0] = 0xC4 // 2500 little-endian single-sample click
        clickNoisePCM[1] = 0x09

        for step in 0..<15 {
            if ambientEngine.endAudioCount > 0 { break }
            ambientSession.append(step.isMultiple(of: 2) ? ambientNoisePCM : clickNoisePCM)
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertEqual(
            ambientEngine.endAudioCount,
            1,
            "Ambient floor noise and isolated clicks must not block silence debounce from calling endAudio()"
        )
        ambientEngine.emit("打开设置", isFinal: true)
        XCTAssertEqual(ambientFinals, ["打开设置"])
        XCTAssertTrue(ambientErrors.isEmpty)

        // 2. Even under continuous loud background noise (amplitude 2000, above speech threshold),
        //    once latestPartial stops changing, the independent stability timeout must trigger finish()/endAudio()
        //    so onFinal still delivers instead of stalling indefinitely.
        let loudNoiseEngine = StubStrictOnDeviceSpeechEngine()
        var loudNoiseFinals: [String] = []
        var loudNoiseErrors: [Error] = []
        let loudNoiseSession = StrictOnDeviceSpeechSession(
            request: FastVoiceTranscriptionRequest(sampleRate: 16_000, locale: locale),
            checker: makeReadyChecker(localeIdentifier: locale.identifier),
            silenceDebounce: .milliseconds(120),
            finalResultTimeout: .seconds(1),
            engineFactory: { loudNoiseEngine }
        )
        defer { loudNoiseSession.cancel() }

        try await loudNoiseSession.start(
            onPartial: { _ in },
            onFinal: { loudNoiseFinals.append($0) },
            onError: { loudNoiseErrors.append($0) }
        )
        loudNoiseEngine.emit("打开日历", isFinal: false)

        let loudNoisePCM = makePCM16Chunk(amplitude: 2_000, sampleCount: 320)
        for _ in 0..<60 {
            if loudNoiseEngine.endAudioCount > 0 { break }
            loudNoiseSession.append(loudNoisePCM)
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertEqual(
            loudNoiseEngine.endAudioCount,
            1,
            "Stable partial transcript under continuous loud noise must still trigger finish()/endAudio()"
        )
        loudNoiseEngine.emit("打开日历", isFinal: true)
        XCTAssertEqual(loudNoiseFinals, ["打开日历"])
        XCTAssertTrue(loudNoiseErrors.isEmpty)
    }

    private func makePCM16Chunk(amplitude: Int16, sampleCount: Int) -> Data {
        var data = Data(capacity: sampleCount * MemoryLayout<Int16>.size)
        var little = amplitude.littleEndian
        for _ in 0..<sampleCount {
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        return data
    }

    @MainActor
    private func makeReadyChecker(localeIdentifier: String = "en_US") -> SystemOnDeviceSpeechChecker {
        SystemOnDeviceSpeechChecker(
            microphonePermission: { .granted },
            requestMicrophonePermission: { true },
            speechAuthorization: { .authorized },
            requestSpeechAuthorization: { .authorized },
            inspectRecognizer: { _ in (true, true, localeIdentifier) }
        )
    }
}
