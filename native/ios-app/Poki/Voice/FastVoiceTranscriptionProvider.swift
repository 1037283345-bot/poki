import AVFoundation
import Foundation
import Speech

/// The three built-in Fast Voice transcription providers.
enum FastVoiceTranscriptionProviderID: String, CaseIterable, Identifiable, Hashable, Sendable {
    case soniox
    case bailian
    case system

    var id: String { rawValue }

    var providerKey: FastVoiceTranscriptionProviderKey {
        FastVoiceTranscriptionProviderKey(builtIn: self)
    }

    var displayName: String {
        switch self {
        case .soniox:
            AppLocalization.text(LocalizedStringResource("Soniox"))
        case .bailian:
            AppLocalization.text(LocalizedStringResource("Alibaba Cloud Bailian"))
        case .system:
            AppLocalization.text(LocalizedStringResource("On-Device Dictation"))
        }
    }
}

/// Extensible registration key so new transcription providers can be added to the registry
/// without modifying the Fast Voice execution layer.
struct FastVoiceTranscriptionProviderKey: Hashable, RawRepresentable, Sendable {
    let rawValue: String

    init(rawValue: String) {
        self.rawValue = rawValue
    }

    init(builtIn: FastVoiceTranscriptionProviderID) {
        self.rawValue = builtIn.rawValue
    }

    static let soniox = FastVoiceTranscriptionProviderKey(builtIn: .soniox)
    static let bailian = FastVoiceTranscriptionProviderKey(builtIn: .bailian)
    static let system = FastVoiceTranscriptionProviderKey(builtIn: .system)

    static func custom(_ identifier: String) -> FastVoiceTranscriptionProviderKey {
        FastVoiceTranscriptionProviderKey(rawValue: identifier)
    }
}

/// Thin provider-agnostic streaming transcription contract (`partial` / `final`).
/// Consumes 16 kHz mono Int16LE PCM frames produced by the shared audio capture pipeline.
@MainActor
protocol FastVoiceTranscriptionSession: AnyObject {
    var providerKey: FastVoiceTranscriptionProviderKey { get }

    func start(
        onPartial: @escaping @MainActor (String) -> Void,
        onFinal: @escaping @MainActor (String) -> Void,
        onError: @escaping @MainActor (Error) -> Void
    ) async throws
    func append(_ pcm16LE: Data)
    func finish()
    func cancel()
}

struct FastVoiceTranscriptionRequest: Equatable, Sendable {
    let sampleRate: Double
    let languageHints: [String]
    let locale: Locale

    init(
        sampleRate: Double = BailianASRConfiguration.defaultSampleRate,
        languageHints: [String]? = nil,
        locale: Locale = .current
    ) {
        self.sampleRate = sampleRate
        self.languageHints = languageHints ?? Self.defaultLanguageHints()
        self.locale = locale
    }

    static func defaultLanguageHints() -> [String] {
        let primary = AppLocalization.language.lowercased()
        var hints: [String] = []
        if primary.hasPrefix("zh") {
            hints.append(contentsOf: ["zh", "en"])
        } else if primary.hasPrefix("en") {
            hints.append(contentsOf: ["en", "zh"])
        } else {
            let code = String(primary.prefix(2))
            if !code.isEmpty { hints.append(code) }
            hints.append(contentsOf: ["en", "zh"])
        }
        var seen = Set<String>()
        return hints.filter { seen.insert($0).inserted }
    }
}

enum FastVoiceTranscriptionFallbackReason: Equatable, Sendable {
    case missingAPIKey
}

enum FastVoiceTranscriptionRegistryError: LocalizedError, Equatable, Sendable {
    case unregisteredProvider(FastVoiceTranscriptionProviderKey)
    case missingCredentials(FastVoiceTranscriptionProviderID)
    case invalidWorkspaceID

    var errorDescription: String? {
        switch self {
        case .unregisteredProvider(let key):
            AppLocalization.text(LocalizedStringResource("No transcription provider is registered for \(key.rawValue)."))
        case .missingCredentials(let provider):
            switch provider {
            case .soniox:
                AppLocalization.text(LocalizedStringResource("Add a Soniox API key or switch to On-Device Dictation."))
            case .bailian:
                AppLocalization.text(LocalizedStringResource("Add an Alibaba Cloud Bailian API key or switch to On-Device Dictation."))
            case .system:
                AppLocalization.text(LocalizedStringResource("On-device speech recognition is not ready."))
            }
        case .invalidWorkspaceID:
            BailianASRError.invalidWorkspaceID.errorDescription
        }
    }
}

enum FastVoiceTranscriptionResolution: Equatable, Sendable {
    case use(FastVoiceTranscriptionProviderID)
    case fallbackToSystem(requested: FastVoiceTranscriptionProviderID, reason: FastVoiceTranscriptionFallbackReason)
    case misconfigured(provider: FastVoiceTranscriptionProviderID, error: FastVoiceTranscriptionRegistryError)

    var effectiveProvider: FastVoiceTranscriptionProviderID? {
        switch self {
        case .use(let provider):
            provider
        case .fallbackToSystem:
            .system
        case .misconfigured:
            nil
        }
    }
}

/// Independent Keychain credential storage and UserDefaults preferences for Fast Voice transcription.
///
/// API keys are stored strictly in dedicated Keychain accounts (never in UserDefaults or logs).
/// Non-secret preferences live under the `voice.` prefix so `SettingsVault` preserves them across re-signs.
enum FastVoiceTranscriptionStore {
    static let providerDefaultsKey = "voice.fast.stt.provider"
    static let bailianRegionDefaultsKey = "voice.fast.stt.bailian.region"
    static let bailianWorkspaceIDDefaultsKey = "voice.fast.stt.bailian.workspaceId"

    static let sonioxKeychainAccount = "voice.soniox.apiKey"
    static let bailianKeychainAccount = "voice.bailian.apiKey"

    static func keychainAccount(for provider: FastVoiceTranscriptionProviderID) -> String? {
        switch provider {
        case .soniox: sonioxKeychainAccount
        case .bailian: bailianKeychainAccount
        case .system: nil
        }
    }

    static func apiKey(for provider: FastVoiceTranscriptionProviderID, storage: PokiStorage = .live) -> String? {
        guard let account = keychainAccount(for: provider),
              let data = try? Keychain.read(account, storage: storage),
              let raw = String(data: data, encoding: .utf8) else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func hasAPIKey(for provider: FastVoiceTranscriptionProviderID, storage: PokiStorage = .live) -> Bool {
        apiKey(for: provider, storage: storage) != nil
    }

    static func saveAPIKey(_ key: String, for provider: FastVoiceTranscriptionProviderID, storage: PokiStorage = .live) throws {
        guard let account = keychainAccount(for: provider) else { return }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            removeAPIKey(for: provider, storage: storage)
            return
        }
        try Keychain.write(Data(trimmed.utf8), account: account, storage: storage)
        ModelKeys.saved += 1
    }

    static func removeAPIKey(for provider: FastVoiceTranscriptionProviderID, storage: PokiStorage = .live) {
        guard let account = keychainAccount(for: provider) else { return }
        try? Keychain.remove(account, service: storage.keychainService)
        ModelKeys.saved += 1
    }

    static func explicitSelectedProvider(in storage: PokiStorage = .live) -> FastVoiceTranscriptionProviderID? {
        storage.defaults
            .string(forKey: providerDefaultsKey)
            .flatMap(FastVoiceTranscriptionProviderID.init(rawValue:))
    }

    static func selectedProvider(in storage: PokiStorage = .live) -> FastVoiceTranscriptionProviderID {
        if let explicit = explicitSelectedProvider(in: storage) {
            return explicit
        }
        if hasAPIKey(for: .soniox, storage: storage) {
            return .soniox
        }
        if hasAPIKey(for: .bailian, storage: storage),
           BailianASREndpoint.normalizedWorkspaceID(bailianWorkspaceID(in: storage)) != nil {
            return .bailian
        }
        return .system
    }

    static func setSelectedProvider(_ provider: FastVoiceTranscriptionProviderID, in storage: PokiStorage = .live) {
        storage.defaults.set(provider.rawValue, forKey: providerDefaultsKey)
        ModelKeys.saved += 1
        if storage.defaults === UserDefaults.standard {
            SettingsVault.save()
        }
    }

    static func bailianRegion(in storage: PokiStorage = .live) -> BailianASRRegion {
        storage.defaults
            .string(forKey: bailianRegionDefaultsKey)
            .flatMap(BailianASRRegion.init(rawValue:)) ?? .beijing
    }

    static func setBailianRegion(_ region: BailianASRRegion, in storage: PokiStorage = .live) {
        storage.defaults.set(region.rawValue, forKey: bailianRegionDefaultsKey)
        ModelKeys.saved += 1
        if storage.defaults === UserDefaults.standard {
            SettingsVault.save()
        }
    }

    static func bailianWorkspaceID(in storage: PokiStorage = .live) -> String {
        storage.defaults.string(forKey: bailianWorkspaceIDDefaultsKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    static func setBailianWorkspaceID(_ workspaceID: String, in storage: PokiStorage = .live) {
        let trimmed = workspaceID.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            storage.defaults.removeObject(forKey: bailianWorkspaceIDDefaultsKey)
        } else {
            storage.defaults.set(trimmed, forKey: bailianWorkspaceIDDefaultsKey)
        }
        ModelKeys.saved += 1
        if storage.defaults === UserDefaults.standard {
            SettingsVault.save()
        }
    }

    /// Resolves the active transcription provider without ever sending audio across cloud vendors:
    /// - `.soniox` reads only the Soniox key and falls back only to `.system` when no key is set.
    /// - `.bailian` reads only the Bailian key and workspace ID; falls back only to `.system` when no
    ///   key is set, and fails explicitly if a key is saved without a valid workspace ID.
    /// - `.system` reads no cloud keys and stays strictly on-device.
    static func resolveProvider(in storage: PokiStorage = .live) -> FastVoiceTranscriptionResolution {
        let chosen = selectedProvider(in: storage)
        switch chosen {
        case .soniox:
            guard hasAPIKey(for: .soniox, storage: storage) else {
                return .fallbackToSystem(requested: .soniox, reason: .missingAPIKey)
            }
            return .use(.soniox)

        case .bailian:
            guard hasAPIKey(for: .bailian, storage: storage) else {
                return .fallbackToSystem(requested: .bailian, reason: .missingAPIKey)
            }
            guard BailianASREndpoint.normalizedWorkspaceID(bailianWorkspaceID(in: storage)) != nil else {
                return .misconfigured(provider: .bailian, error: .invalidWorkspaceID)
            }
            return .use(.bailian)

        case .system:
            return .use(.system)
        }
    }

    static func bailianConfiguration(
        request: FastVoiceTranscriptionRequest = FastVoiceTranscriptionRequest(),
        storage: PokiStorage = .live
    ) throws -> BailianASRConfiguration {
        guard let apiKey = apiKey(for: .bailian, storage: storage) else {
            throw BailianASRError.missingAPIKey
        }
        let workspaceID = bailianWorkspaceID(in: storage)
        guard let validWorkspaceID = BailianASREndpoint.normalizedWorkspaceID(workspaceID) else {
            throw BailianASRError.invalidWorkspaceID
        }
        return BailianASRConfiguration(
            apiKey: apiKey,
            region: bailianRegion(in: storage),
            workspaceID: validWorkspaceID,
            sampleRate: request.sampleRate,
            languageHints: request.languageHints
        )
    }
}

// MARK: - Strict On-Device Speech Support & Permissions

enum SystemOnDeviceSpeechAvailability: Equatable, Sendable {
    case available
    case microphonePermissionNotDetermined
    case microphonePermissionDenied
    case speechPermissionNotDetermined
    case speechPermissionDenied
    case speechPermissionRestricted
    case recognizerUnavailable
    case onDeviceRecognitionUnsupported(localeIdentifier: String)

    var isReadyWithoutPrompt: Bool {
        self == .available
    }
}

enum SystemOnDeviceSpeechError: LocalizedError, Equatable, Sendable {
    case microphonePermissionDenied
    case speechPermissionDenied
    case speechPermissionRestricted
    case recognizerUnavailable
    case onDeviceRecognitionUnsupported(localeIdentifier: String)
    case finalResultTimedOut

    var errorDescription: String? {
        switch self {
        case .microphonePermissionDenied:
            AppLocalization.text(LocalizedStringResource("Poki needs microphone permission for on-device dictation. Allow it in Settings › Privacy & Security › Microphone."))
        case .speechPermissionDenied:
            AppLocalization.text(LocalizedStringResource("Poki needs Speech Recognition permission for on-device dictation. Allow it in Settings › Privacy & Security › Speech Recognition."))
        case .speechPermissionRestricted:
            AppLocalization.text(LocalizedStringResource("Speech recognition is restricted on this iPhone, so on-device dictation cannot run."))
        case .recognizerUnavailable:
            AppLocalization.text(LocalizedStringResource("On-device speech recognition is not available right now."))
        case .onDeviceRecognitionUnsupported(let localeIdentifier):
            AppLocalization.text(LocalizedStringResource("This iPhone does not have an on-device speech model installed for \(localeIdentifier). Download the dictation language in iOS Settings or configure a cloud transcription key."))
        case .finalResultTimedOut:
            AppLocalization.text(LocalizedStringResource("On-device dictation did not produce a final transcript in time. Please try again."))
        }
    }
}

/// Lightweight 16 kHz mono Int16LE speech-energy detector so auto-endpoint timers do not
/// cut off active speech solely because recognition text has not updated recently.
enum PCM16SpeechActivity {
    /// Amplitude threshold (~ -30 dBFS for signed 16-bit PCM) separating active voice from
    /// silence or ambient microphone noise floor.
    static let defaultPeakThreshold: Int32 = 1_024
    /// Minimum fraction denominator of samples in a chunk that must reach `peakThreshold`
    /// (1/8 of the chunk, matching `FastVoiceTranscriber.hasSustainedEnergy`) so isolated
    /// single-sample clicks or light background noise do not keep resetting silence timers.
    static let defaultActiveSampleFractionDenominator = 8

    static func containsSpeech(
        _ pcm16LE: Data,
        peakThreshold: Int32 = defaultPeakThreshold,
        minimumActiveFractionDenominator: Int = defaultActiveSampleFractionDenominator
    ) -> Bool {
        let sampleCount = pcm16LE.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else { return false }
        let denominator = max(1, minimumActiveFractionDenominator)
        let requiredSamples = max(1, sampleCount / denominator)
        return pcm16LE.withUnsafeBytes { bytes in
            var activeSamples = 0
            for i in 0..<sampleCount {
                let lo = UInt16(bytes[i * 2])
                let hi = UInt16(bytes[i * 2 + 1]) << 8
                let sample = Int16(bitPattern: lo | hi)
                if abs(Int32(sample)) >= peakThreshold {
                    activeSamples += 1
                    if activeSamples >= requiredSamples {
                        return true
                    }
                }
            }
            return false
        }
    }
}

struct SystemOnDeviceSpeechCapabilitySnapshot: Equatable, Sendable {
    let microphonePermission: AVAudioApplication.recordPermission
    let speechAuthorization: SFSpeechRecognizerAuthorizationStatus
    let isRecognizerAvailable: Bool
    let supportsOnDeviceRecognition: Bool
    let localeIdentifier: String

    func evaluate() -> SystemOnDeviceSpeechAvailability {
        switch microphonePermission {
        case .denied:
            return .microphonePermissionDenied
        case .undetermined:
            return .microphonePermissionNotDetermined
        case .granted:
            break
        @unknown default:
            return .microphonePermissionDenied
        }

        switch speechAuthorization {
        case .denied:
            return .speechPermissionDenied
        case .restricted:
            return .speechPermissionRestricted
        case .notDetermined:
            return .speechPermissionNotDetermined
        case .authorized:
            break
        @unknown default:
            return .speechPermissionDenied
        }

        guard isRecognizerAvailable else {
            return .recognizerUnavailable
        }
        guard supportsOnDeviceRecognition else {
            return .onDeviceRecognitionUnsupported(localeIdentifier: localeIdentifier)
        }
        return .available
    }
}

/// Checks microphone permission, Speech Recognition permission, recognizer availability,
/// and strict on-device recognition support (`supportsOnDeviceRecognition`).
@MainActor
struct SystemOnDeviceSpeechChecker {
    let microphonePermission: @MainActor () -> AVAudioApplication.recordPermission
    let requestMicrophonePermission: @MainActor () async -> Bool
    let speechAuthorization: @MainActor () -> SFSpeechRecognizerAuthorizationStatus
    let requestSpeechAuthorization: @MainActor () async -> SFSpeechRecognizerAuthorizationStatus
    let inspectRecognizer: @MainActor (Locale) -> (isAvailable: Bool, supportsOnDevice: Bool, localeIdentifier: String)

    static let live = SystemOnDeviceSpeechChecker(
        microphonePermission: { AVAudioApplication.shared.recordPermission },
        requestMicrophonePermission: { await AVAudioApplication.requestRecordPermission() },
        speechAuthorization: { SFSpeechRecognizer.authorizationStatus() },
        requestSpeechAuthorization: { await OpeningSpeech.requestSpeechAuthorization() },
        inspectRecognizer: { locale in
            guard let recognizer = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer() else {
                return (false, false, locale.identifier)
            }
            return (recognizer.isAvailable, recognizer.supportsOnDeviceRecognition, recognizer.locale.identifier)
        }
    )

    func checkAvailability(locale: Locale = .current) -> SystemOnDeviceSpeechAvailability {
        let info = inspectRecognizer(locale)
        let snapshot = SystemOnDeviceSpeechCapabilitySnapshot(
            microphonePermission: microphonePermission(),
            speechAuthorization: speechAuthorization(),
            isRecognizerAvailable: info.isAvailable,
            supportsOnDeviceRecognition: info.supportsOnDevice,
            localeIdentifier: info.localeIdentifier
        )
        return snapshot.evaluate()
    }

    /// Requests undetermined permissions as needed, then verifies strict on-device support.
    /// Throws explicitly whenever local-only recognition is unavailable so audio is never uploaded to Apple's servers.
    func ensureReadyForOnDeviceRecognition(locale: Locale = .current) async throws {
        switch microphonePermission() {
        case .granted:
            break
        case .undetermined:
            let granted = await requestMicrophonePermission()
            guard granted else { throw SystemOnDeviceSpeechError.microphonePermissionDenied }
        case .denied:
            throw SystemOnDeviceSpeechError.microphonePermissionDenied
        @unknown default:
            throw SystemOnDeviceSpeechError.microphonePermissionDenied
        }

        let resolvedSpeechStatus: SFSpeechRecognizerAuthorizationStatus
        if speechAuthorization() == .notDetermined {
            resolvedSpeechStatus = await requestSpeechAuthorization()
        } else {
            resolvedSpeechStatus = speechAuthorization()
        }

        switch resolvedSpeechStatus {
        case .authorized:
            break
        case .restricted:
            throw SystemOnDeviceSpeechError.speechPermissionRestricted
        case .denied, .notDetermined:
            throw SystemOnDeviceSpeechError.speechPermissionDenied
        @unknown default:
            throw SystemOnDeviceSpeechError.speechPermissionDenied
        }

        let info = inspectRecognizer(locale)
        guard info.isAvailable else {
            throw SystemOnDeviceSpeechError.recognizerUnavailable
        }
        guard info.supportsOnDevice else {
            throw SystemOnDeviceSpeechError.onDeviceRecognitionUnsupported(localeIdentifier: info.localeIdentifier)
        }
    }
}

@MainActor
protocol StrictOnDeviceSpeechEngine: AnyObject {
    func start(
        locale: Locale,
        requiresOnDeviceRecognition: Bool,
        onResult: @escaping @MainActor (_ text: String, _ isFinal: Bool) -> Void,
        onError: @escaping @MainActor (Error) -> Void
    ) throws
    func appendPCM16(_ data: Data, sampleRate: Double)
    func endAudio()
    func cancel()
}

@MainActor
final class AppleStrictOnDeviceSpeechEngine: StrictOnDeviceSpeechEngine {
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var cachedFormat: AVAudioFormat?

    func start(
        locale: Locale,
        requiresOnDeviceRecognition: Bool,
        onResult: @escaping @MainActor (_ text: String, _ isFinal: Bool) -> Void,
        onError: @escaping @MainActor (Error) -> Void
    ) throws {
        cancel()
        guard let recognizer = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer(),
              recognizer.isAvailable else {
            throw SystemOnDeviceSpeechError.recognizerUnavailable
        }
        guard !requiresOnDeviceRecognition || recognizer.supportsOnDeviceRecognition else {
            throw SystemOnDeviceSpeechError.onDeviceRecognitionUnsupported(localeIdentifier: recognizer.locale.identifier)
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = requiresOnDeviceRecognition
        self.request = request
        self.recognitionTask = Self.startRecognitionTask(
            recognizer: recognizer,
            request: request,
            onResult: onResult,
            onError: onError
        )
    }

    func appendPCM16(_ data: Data, sampleRate: Double) {
        guard let request, !data.isEmpty else { return }
        let frameCount = data.count / MemoryLayout<Int16>.size
        guard frameCount > 0 else { return }
        let format: AVAudioFormat
        if let existing = cachedFormat, existing.sampleRate == sampleRate {
            format = existing
        } else if let created = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: true
        ) {
            cachedFormat = created
            format = created
        } else {
            return
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
              let dest = buffer.int16ChannelData?[0] else {
            return
        }
        buffer.frameLength = AVAudioFrameCount(frameCount)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            memcpy(dest, base, frameCount * MemoryLayout<Int16>.size)
        }
        request.append(buffer)
    }

    func endAudio() {
        request?.endAudio()
    }

    func cancel() {
        request?.endAudio()
        request = nil
        recognitionTask?.cancel()
        recognitionTask = nil
    }

    nonisolated private static func startRecognitionTask(
        recognizer: SFSpeechRecognizer,
        request: SFSpeechAudioBufferRecognitionRequest,
        onResult: @escaping @MainActor (_ text: String, _ isFinal: Bool) -> Void,
        onError: @escaping @MainActor (Error) -> Void
    ) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            if let result {
                let text = result.bestTranscription.formattedString
                let isFinal = result.isFinal
                Task { @MainActor in onResult(text, isFinal) }
            }
            if let error {
                Task { @MainActor in onError(error) }
            }
        }
    }
}

/// Strict on-device fallback session for Fast Voice (`no-key` fallback).
/// Always enforces `requiresOnDeviceRecognition = true`, checks permissions + local model support,
/// reuses 16 kHz mono Int16LE PCM without opening a microphone, emits partial previews only,
/// waits for an authoritative `isFinal` utterance after `finish()` (failing safely on timeout
/// rather than executing an unfinalized partial), resets silence auto-endpoint on active speech PCM,
/// finalizes or errors at most once, and discards late callbacks after completion or cancellation.
@MainActor
final class StrictOnDeviceSpeechSession: FastVoiceTranscriptionSession {
    static let defaultSilenceDebounce: Duration = .milliseconds(650)
    nonisolated static let defaultPartialStabilityTimeout: Duration = .milliseconds(1_800)
    static let defaultFinalResultTimeout: Duration = .seconds(3)
    static let maxPreStartBufferedBytes = BailianStreamingTranscriber.maxPreStartBufferedBytes

    let providerKey: FastVoiceTranscriptionProviderKey = .system

    private let requestConfig: FastVoiceTranscriptionRequest
    private let checker: SystemOnDeviceSpeechChecker
    private let engineFactory: @MainActor () -> StrictOnDeviceSpeechEngine
    private let silenceDebounce: Duration
    private let partialStabilityTimeout: Duration
    private let finalResultTimeout: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private let now: @Sendable () -> ContinuousClock.Instant

    private var engine: StrictOnDeviceSpeechEngine?
    private var onPartial: (@MainActor (String) -> Void)?
    private var onFinal: (@MainActor (String) -> Void)?
    private var onError: (@MainActor (Error) -> Void)?

    private var started = false
    private var ready = false
    private var finishRequested = false
    private var emittedFinal = false
    private var terminated = false
    private var cancelled = false

    private var preStartBuffer: [Data] = []
    private var preStartBufferedBytes = 0
    private var latestPartial = ""
    private var partialStableSince: ContinuousClock.Instant?
    private var debounceTask: Task<Void, Never>?
    private var finalTimeoutTask: Task<Void, Never>?

    init(
        request: FastVoiceTranscriptionRequest = FastVoiceTranscriptionRequest(),
        checker: SystemOnDeviceSpeechChecker = .live,
        silenceDebounce: Duration = StrictOnDeviceSpeechSession.defaultSilenceDebounce,
        partialStabilityTimeout: Duration = StrictOnDeviceSpeechSession.defaultPartialStabilityTimeout,
        finalResultTimeout: Duration = StrictOnDeviceSpeechSession.defaultFinalResultTimeout,
        engineFactory: @escaping @MainActor () -> StrictOnDeviceSpeechEngine = {
            AppleStrictOnDeviceSpeechEngine()
        },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.requestConfig = request
        self.checker = checker
        self.silenceDebounce = silenceDebounce
        self.partialStabilityTimeout = partialStabilityTimeout
        self.finalResultTimeout = finalResultTimeout
        self.engineFactory = engineFactory
        self.sleep = sleep
        self.now = now
    }

    func start(
        onPartial: @escaping @MainActor (String) -> Void,
        onFinal: @escaping @MainActor (String) -> Void,
        onError: @escaping @MainActor (Error) -> Void
    ) async throws {
        guard !started, !cancelled, !terminated else { return }
        started = true
        self.onPartial = onPartial
        self.onFinal = onFinal
        self.onError = onError

        do {
            try await checker.ensureReadyForOnDeviceRecognition(locale: requestConfig.locale)
            guard !cancelled, !terminated else {
                teardownWithoutCallbacks()
                return
            }
            let engine = engineFactory()
            self.engine = engine
            try engine.start(
                locale: requestConfig.locale,
                requiresOnDeviceRecognition: true,
                onResult: { [weak self] text, isFinal in
                    self?.handleResult(text: text, isFinal: isFinal)
                },
                onError: { [weak self] error in
                    self?.handleError(error)
                }
            )
            guard !cancelled, !terminated else {
                teardownWithoutCallbacks()
                return
            }
        } catch {
            terminated = true
            teardownWithoutCallbacks()
            throw error
        }

        ready = true
        let buffered = preStartBuffer
        preStartBuffer.removeAll()
        preStartBufferedBytes = 0
        for chunk in buffered {
            engine?.appendPCM16(chunk, sampleRate: requestConfig.sampleRate)
        }
        if finishRequested {
            engine?.endAudio()
            armFinalResultTimeout()
        }
    }

    func append(_ pcm16LE: Data) {
        guard !cancelled, !terminated, !emittedFinal, !finishRequested, !pcm16LE.isEmpty else { return }
        if ready {
            engine?.appendPCM16(pcm16LE, sampleRate: requestConfig.sampleRate)
            if !latestPartial.isEmpty, PCM16SpeechActivity.containsSpeech(pcm16LE) {
                armSilenceDebounce()
            }
        } else {
            preStartBuffer.append(pcm16LE)
            preStartBufferedBytes += pcm16LE.count
            while preStartBufferedBytes > Self.maxPreStartBufferedBytes, !preStartBuffer.isEmpty {
                let dropped = preStartBuffer.removeFirst()
                preStartBufferedBytes -= dropped.count
            }
        }
    }

    func finish() {
        guard !cancelled, !terminated, !emittedFinal, !finishRequested else { return }
        finishRequested = true
        debounceTask?.cancel()
        debounceTask = nil
        if ready {
            engine?.endAudio()
            armFinalResultTimeout()
        }
    }

    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        terminated = true
        teardownWithoutCallbacks()
    }

    private func handleResult(text: String, isFinal: Bool) {
        guard !cancelled, !terminated, !emittedFinal else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)

        if isFinal {
            debounceTask?.cancel()
            debounceTask = nil
            finalTimeoutTask?.cancel()
            finalTimeoutTask = nil
            if !trimmed.isEmpty {
                if trimmed != latestPartial {
                    latestPartial = trimmed
                }
                emitFinalOnce(trimmed)
            } else {
                emitErrorOnce(SystemOnDeviceSpeechError.finalResultTimedOut)
            }
            return
        }

        if !trimmed.isEmpty, trimmed != latestPartial {
            latestPartial = trimmed
            partialStableSince = now()
            onPartial?(trimmed)
        }

        guard !finishRequested, !trimmed.isEmpty else { return }
        armSilenceDebounce()
    }

    private func armSilenceDebounce() {
        let waitDuration: Duration
        if let since = partialStableSince {
            let elapsed = since.duration(to: now())
            let remaining = partialStabilityTimeout - elapsed
            if remaining <= .zero {
                finish()
                return
            }
            waitDuration = min(silenceDebounce, remaining)
        } else {
            partialStableSince = now()
            waitDuration = min(silenceDebounce, partialStabilityTimeout)
        }

        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self, sleep, waitDuration] in
            do {
                try await sleep(waitDuration)
            } catch {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  !self.cancelled,
                  !self.terminated,
                  !self.emittedFinal,
                  !self.finishRequested,
                  !self.latestPartial.isEmpty else {
                return
            }
            self.finish()
        }
    }

    private func armFinalResultTimeout() {
        finalTimeoutTask?.cancel()
        finalTimeoutTask = Task { @MainActor [weak self, sleep, finalResultTimeout] in
            do {
                try await sleep(finalResultTimeout)
            } catch {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  !self.cancelled,
                  !self.terminated,
                  !self.emittedFinal else {
                return
            }
            self.emitErrorOnce(SystemOnDeviceSpeechError.finalResultTimedOut)
        }
    }

    private func handleError(_ error: Error) {
        guard !cancelled, !terminated, !emittedFinal else { return }
        emitErrorOnce(error)
    }

    private func emitFinalOnce(_ text: String) {
        guard !cancelled, !terminated, !emittedFinal else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        emittedFinal = true
        terminated = true
        let callback = onFinal
        teardownWithoutCallbacks()
        callback?(trimmed)
    }

    private func emitErrorOnce(_ error: Error) {
        guard !cancelled, !terminated, !emittedFinal else { return }
        terminated = true
        let callback = onError
        teardownWithoutCallbacks()
        callback?(error)
    }

    private func teardownWithoutCallbacks() {
        ready = false
        onPartial = nil
        onFinal = nil
        onError = nil
        preStartBuffer.removeAll()
        preStartBufferedBytes = 0
        partialStableSince = nil
        debounceTask?.cancel()
        debounceTask = nil
        finalTimeoutTask?.cancel()
        finalTimeoutTask = nil
        engine?.cancel()
        engine = nil
    }
}

// MARK: - Soniox Session Adapter

/// Thin `FastVoiceTranscriptionSession` wrapper around the existing Soniox `stt-rt-v6` path
/// in `FastVoiceTranscriber`, keeping Soniox registered independently without coupling it to
/// Bailian or the execution layer.
@MainActor
final class FastVoiceSonioxSession: FastVoiceTranscriptionSession {
    let providerKey: FastVoiceTranscriptionProviderKey = .soniox

    func takeNextUtterancePCM() -> Data? {
        transcriber?.takeNextUtterancePCM()
    }

    private let apiKey: String
    private let requestConfig: FastVoiceTranscriptionRequest
    private let webSocketFactory: @MainActor () -> FastVoiceWebSocketTransport
    private var transcriber: FastVoiceTranscriber?
    private var preStartChunks: [Data] = []
    private var finishPending = false
    private var cancelled = false

    init(
        apiKey: String,
        request: FastVoiceTranscriptionRequest = FastVoiceTranscriptionRequest(),
        webSocketFactory: @escaping @MainActor () -> FastVoiceWebSocketTransport = {
            SystemFastVoiceWebSocketTransport()
        }
    ) {
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.requestConfig = request
        self.webSocketFactory = webSocketFactory
    }

    func start(
        onPartial: @escaping @MainActor (String) -> Void,
        onFinal: @escaping @MainActor (String) -> Void,
        onError: @escaping @MainActor (Error) -> Void
    ) async throws {
        guard !cancelled, transcriber == nil else { return }
        guard !apiKey.isEmpty else {
            throw FastVoiceTranscriptionRegistryError.missingCredentials(.soniox)
        }
        let inner = FastVoiceTranscriber(
            apiKey: apiKey,
            sampleRate: requestConfig.sampleRate,
            languageHints: requestConfig.languageHints,
            locale: requestConfig.locale,
            webSocketFactory: webSocketFactory,
            onPartial: onPartial,
            onFinal: onFinal,
            onError: onError
        )
        transcriber = inner
        for chunk in preStartChunks {
            inner.append(chunk)
        }
        preStartChunks.removeAll()
        if finishPending {
            inner.finish()
        }
        try await inner.start()
    }

    func append(_ pcm16LE: Data) {
        guard !cancelled, !pcm16LE.isEmpty else { return }
        if let transcriber {
            transcriber.append(pcm16LE)
        } else {
            preStartChunks.append(pcm16LE)
        }
    }

    func finish() {
        guard !cancelled else { return }
        finishPending = true
        transcriber?.finish()
    }

    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        preStartChunks.removeAll()
        transcriber?.cancel()
        transcriber = nil
    }
}

// MARK: - Provider Registry

/// Independent provider registry for Fast Voice transcription.
/// Adding a new provider registers a factory under a `FastVoiceTranscriptionProviderKey` without
/// changing the execution pipeline.
@MainActor
final class FastVoiceTranscriptionRegistry {
    typealias SessionFactory = @MainActor (FastVoiceTranscriptionRequest, PokiStorage) throws -> FastVoiceTranscriptionSession

    private var factories: [FastVoiceTranscriptionProviderKey: SessionFactory] = [:]

    init() {}

    static func makeDefault(
        sonioxFactory: SessionFactory? = nil,
        sonioxWebSocketFactory: @escaping @MainActor () -> FastVoiceWebSocketTransport = {
            SystemFastVoiceWebSocketTransport()
        },
        bailianTransportFactory: @escaping @MainActor () -> BailianWebSocketTransport = {
            URLSessionBailianWebSocketTransport()
        },
        onDeviceChecker: SystemOnDeviceSpeechChecker = .live,
        onDeviceEngineFactory: @escaping @MainActor () -> StrictOnDeviceSpeechEngine = {
            AppleStrictOnDeviceSpeechEngine()
        }
    ) -> FastVoiceTranscriptionRegistry {
        let registry = FastVoiceTranscriptionRegistry()
        if let sonioxFactory {
            registry.register(.soniox, factory: sonioxFactory)
        } else {
            registry.register(.soniox) { request, storage in
                guard let key = FastVoiceTranscriptionStore.apiKey(for: .soniox, storage: storage) else {
                    throw FastVoiceTranscriptionRegistryError.missingCredentials(.soniox)
                }
                return FastVoiceSonioxSession(
                    apiKey: key,
                    request: request,
                    webSocketFactory: sonioxWebSocketFactory
                )
            }
        }
        registry.register(.bailian) { request, storage in
            let config = try FastVoiceTranscriptionStore.bailianConfiguration(
                request: request,
                storage: storage
            )
            return BailianStreamingTranscriber(
                configuration: config,
                transportFactory: bailianTransportFactory
            )
        }
        registry.register(.system) { request, _ in
            StrictOnDeviceSpeechSession(
                request: request,
                checker: onDeviceChecker,
                engineFactory: onDeviceEngineFactory
            )
        }
        return registry
    }

    func register(
        _ key: FastVoiceTranscriptionProviderKey,
        factory: @escaping SessionFactory
    ) {
        factories[key] = factory
    }

    func unregister(_ key: FastVoiceTranscriptionProviderKey) {
        factories.removeValue(forKey: key)
    }

    func isRegistered(_ key: FastVoiceTranscriptionProviderKey) -> Bool {
        factories[key] != nil
    }

    func makeSession(
        for key: FastVoiceTranscriptionProviderKey,
        request: FastVoiceTranscriptionRequest = FastVoiceTranscriptionRequest(),
        storage: PokiStorage = .live
    ) throws -> FastVoiceTranscriptionSession {
        guard let factory = factories[key] else {
            throw FastVoiceTranscriptionRegistryError.unregisteredProvider(key)
        }
        return try factory(request, storage)
    }

    func makeSessionForCurrentSelection(
        request: FastVoiceTranscriptionRequest = FastVoiceTranscriptionRequest(),
        storage: PokiStorage = .live
    ) throws -> (session: FastVoiceTranscriptionSession, resolution: FastVoiceTranscriptionResolution) {
        let resolution = FastVoiceTranscriptionStore.resolveProvider(in: storage)
        switch resolution {
        case .use(let provider):
            let session = try makeSession(for: provider.providerKey, request: request, storage: storage)
            return (session, resolution)
        case .fallbackToSystem:
            let session = try makeSession(for: .system, request: request, storage: storage)
            return (session, resolution)
        case .misconfigured(_, let error):
            throw error
        }
    }
}
