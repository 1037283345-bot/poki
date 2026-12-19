import XCTest
@testable import Poki

@MainActor
final class VoiceOptionsTests: XCTestCase {
    private var isolated: IsolatedTestStorage!
    private var hostLocalization: HostLocalizationSnapshot!

    override func setUp() async throws {
        isolated = try IsolatedTestStorage(prefix: "voice-options")
        hostLocalization = HostLocalizationSnapshot.capture()
    }

    override func tearDown() async throws {
        hostLocalization?.restore()
        hostLocalization?.assertUnchanged()
        try isolated?.tearDown()
    }

    private func runCodexStartVoice(in storage: PokiStorage) async throws -> String? {
        let mock = CodexBridgeMock(storage: storage, threadID: "thr-voice-test", sdpAnswer: "sdp-answer")
        defer { mock.codex.stop() }
        try await mock.codex.prepare(onEvent: { _, _ in }, onTool: { _, _ in ("ok", false, nil) })
        let sdp = try await mock.codex.start(offer: "v=0")
        XCTAssertEqual(sdp, "sdp-answer")
        let realtimeStart = try XCTUnwrap(mock.sentRequest(method: "thread/realtime/start"))
        return try XCTUnwrap(realtimeStart["params"] as? [String: Any])["voice"] as? String
    }

    private func sessionVoice(in storage: PokiStorage) -> String? {
        let session = VoiceDirect.session(in: storage)
        return ((session["audio"] as? [String: Any])?["output"] as? [String: Any])?["voice"] as? String
    }

    private func assertNoBannedSymbols(_ text: String, context: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(text.isEmpty, context, file: file, line: line)
        for symbol in ["——", "—", "§", "·", "•", "・"] {
            XCTAssertFalse(text.contains(symbol), "\(context) has \(symbol): \(text)", file: file, line: line)
        }
    }

    func testChatGPTAppendsTypedInputToTheActiveSubscriptionThread() async throws {
        try isolated.seedCodexCredential()
        let mock = CodexBridgeMock(storage: isolated.storage, threadID: "thr-text", sdpAnswer: "answer")
        defer { mock.codex.stop() }
        try await mock.codex.prepare(onEvent: { _, _ in }, onTool: { _, _ in ("ok", false, nil) })
        _ = try await mock.codex.start(offer: "v=0")
        try await mock.codex.appendUserText("Hello")
        let request = try XCTUnwrap(mock.sentRequest(method: "thread/realtime/appendText"))
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["threadId"] as? String, "thr-text")
        XCTAssertEqual(params["role"] as? String, "user")
        XCTAssertEqual(params["text"] as? String, "Hello")
    }

    func testOpenAIVoiceDefaultsAndSavedChoices() {
        let storage = isolated.storage
        let ids = ["gpt-live-1.2", "gpt-live-1.1", "gpt-realtime-2.1"]
        XCTAssertEqual(ModelCatalog.voiceModelID(for: .openai, storage: storage), ids[0])
        XCTAssertEqual(ModelCatalog.voiceChoices(for: .openai, storage: storage).map(\.id), ids)
        storage.defaults.set(ids + ["gpt-live-other"], forKey: "models.listed.voice")
        XCTAssertEqual(ModelCatalog.voiceChoices(for: .openai, storage: storage).map(\.id), ids + ["gpt-live-other"])
        for id in ids.dropFirst() {
            ModelCatalog.setVoiceModelID(id, for: .openai, storage: storage)
            XCTAssertEqual(ModelCatalog.voiceModelID(for: .openai, storage: storage), id)
        }
        storage.defaults.set(["gpt-live-1.1"], forKey: "models.enabled.voice")
        XCTAssertEqual(ModelCatalog.voiceModelID(for: .openai, storage: storage), "gpt-live-1.1")
    }

    func testRealtimeAPIOfficialVoicesMatchSpecification() {
        XCTAssertEqual(
            LiveVoiceRoute.realtimeAPI.options.map(\.rawValue),
            ["marin", "cedar", "alloy", "ash", "ballad", "coral", "echo", "sage", "shimmer", "verse"]
        )
        XCTAssertEqual(LiveVoiceRoute.realtimeAPI.defaultVoice, .marin)
    }

    func testChatGPTOfficialVoicesMatchCodexV3Specification() {
        XCTAssertEqual(
            LiveVoiceRoute.chatgpt.options.map(\.rawValue),
            ["cove", "juniper", "maple", "spruce", "ember", "vale", "breeze", "arbor", "sol"]
        )
        XCTAssertEqual(LiveVoiceRoute.chatgpt.defaultVoice, .cove)
    }

    func testLocalizedVoiceNamesAndPersonalitiesCoverAllLanguagesWithoutBannedPunctuation() {
        let uiKeys: [String.LocalizationValue] = [
            "Speaking Voice",
            "Choose Voice",
            "Changes apply to your next voice conversation.",
            "Poki uses this ChatGPT sign-in for live voice when ChatGPT is selected as your chat account. Choose from ChatGPT’s official voices.",
        ]

        var englishNames: [LiveVoiceOption: String] = [:]
        var englishTraits: [LiveVoiceOption: String] = [:]
        AppLocalization.shared.preference = "en"
        XCTAssertEqual(AppLocalization.text("Speaking Voice"), "Voice")
        XCTAssertEqual(AppLocalization.text("Choose Voice"), "Choose Voice")
        for option in LiveVoiceOption.allCases {
            englishNames[option] = option.displayName
            englishTraits[option] = option.personality
            assertNoBannedSymbols(option.displayName, context: "\(option.rawValue) en name")
            assertNoBannedSymbols(option.personality, context: "\(option.rawValue) en trait")
        }
        for key in uiKeys { assertNoBannedSymbols(AppLocalization.text(LocalizedStringResource(key)), context: "en UI key") }

        for language in ["zh-Hans", "zh-Hant"] {
            AppLocalization.shared.preference = language
            XCTAssertEqual(AppLocalization.text("Speaking Voice"), "音色", language)
            XCTAssertEqual(AppLocalization.text("Voice"), language == "zh-Hans" ? "语音" : "語音", "existing Voice key must remain unchanged")
            XCTAssertEqual(LiveVoiceOption.ember.displayName, language == "zh-Hans" ? "余烬（Ember）" : "餘燼（Ember）", language)
            for option in LiveVoiceOption.allCases {
                let name = option.displayName
                let trait = option.personality
                let englishName = englishNames[option] ?? ""
                let englishTrait = englishTraits[option] ?? ""
                assertNoBannedSymbols(name, context: "\(option.rawValue) \(language) name")
                assertNoBannedSymbols(trait, context: "\(option.rawValue) \(language) trait")
                XCTAssertNotEqual(name, englishName, "\(option.rawValue) \(language) name should be localized")
                XCTAssertTrue(name.contains(englishName), "\(option.rawValue) \(language) name should keep official name \(englishName): \(name)")
                XCTAssertNotEqual(trait, englishTrait, "\(option.rawValue) \(language) personality should be localized")
            }
            for key in uiKeys { assertNoBannedSymbols(AppLocalization.text(LocalizedStringResource(key)), context: "\(language) UI key") }
        }
    }

    func testVoiceSelectionPersistsPerRouteAndSurvivesSettingsVaultRestoration() throws {
        let storage = isolated.storage
        XCTAssertEqual(VoiceCatalog.voice(for: .realtimeAPI, in: storage), .marin)
        XCTAssertEqual(VoiceCatalog.voice(for: .chatgpt, in: storage), .cove)

        VoiceCatalog.setVoice(.coral, for: .realtimeAPI, in: storage)
        VoiceCatalog.setVoice(.juniper, for: .chatgpt, in: storage)
        XCTAssertEqual(VoiceCatalog.voice(for: .realtimeAPI, in: storage), .coral)
        XCTAssertEqual(VoiceCatalog.voice(for: .chatgpt, in: storage), .juniper)
        XCTAssertEqual(storage.defaults.string(forKey: LiveVoiceRoute.realtimeAPI.storageKey), "coral")
        XCTAssertEqual(storage.defaults.string(forKey: LiveVoiceRoute.chatgpt.storageKey), "juniper")

        let vaultBackup = try Keychain.read("settings.v1")
        let origRealtime = UserDefaults.standard.object(forKey: LiveVoiceRoute.realtimeAPI.storageKey)
        let origChatGPT = UserDefaults.standard.object(forKey: LiveVoiceRoute.chatgpt.storageKey)
        defer {
            UserDefaults.standard.set(origRealtime, forKey: LiveVoiceRoute.realtimeAPI.storageKey)
            UserDefaults.standard.set(origChatGPT, forKey: LiveVoiceRoute.chatgpt.storageKey)
            if let vaultBackup { try? Keychain.write(vaultBackup, account: "settings.v1") }
            else { Keychain.delete("settings.v1") }
        }

        VoiceCatalog.setVoice(.sage, for: .realtimeAPI, in: .live)
        VoiceCatalog.setVoice(.maple, for: .chatgpt, in: .live)
        SettingsVault.save()
        UserDefaults.standard.removeObject(forKey: LiveVoiceRoute.realtimeAPI.storageKey)
        UserDefaults.standard.removeObject(forKey: LiveVoiceRoute.chatgpt.storageKey)
        SettingsVault.restore()
        XCTAssertEqual(VoiceCatalog.voice(for: .realtimeAPI, in: .live), .sage)
        XCTAssertEqual(VoiceCatalog.voice(for: .chatgpt, in: .live), .maple)
    }

    func testInvalidOrCrossRouteValuesFallBackSmoothlyToValidRouteDefaults() {
        let storage = isolated.storage
        let resolveCases: [(String?, LiveVoiceRoute, LiveVoiceOption)] = [
            ("  CORAL ", .realtimeAPI, .coral), (" Juniper ", .chatgpt, .juniper),
            ("cove", .realtimeAPI, .marin), ("onyx", .realtimeAPI, .marin), ("", .realtimeAPI, .marin), (nil, .realtimeAPI, .marin),
            ("marin", .chatgpt, .cove), ("coral", .chatgpt, .cove), ("legacy-invalid", .chatgpt, .cove), (nil, .chatgpt, .cove),
        ]
        for (raw, route, expected) in resolveCases {
            XCTAssertEqual(VoiceCatalog.resolve(raw, for: route), expected)
        }
        for bad in ["cove", "juniper", "onyx", "fable", ""] {
            storage.defaults.set(bad, forKey: LiveVoiceRoute.realtimeAPI.storageKey)
            XCTAssertEqual(VoiceCatalog.voice(for: .realtimeAPI, in: storage), .marin, bad)
        }
        for bad in ["marin", "alloy", "coral", "nova", ""] {
            storage.defaults.set(bad, forKey: LiveVoiceRoute.chatgpt.storageKey)
            XCTAssertEqual(VoiceCatalog.voice(for: .chatgpt, in: storage), .cove, bad)
        }

        VoiceCatalog.setVoice(.juniper, for: .realtimeAPI, in: storage)
        XCTAssertEqual(storage.defaults.string(forKey: LiveVoiceRoute.realtimeAPI.storageKey), "marin")
        VoiceCatalog.setVoice(.coral, for: .chatgpt, in: storage)
        XCTAssertEqual(storage.defaults.string(forKey: LiveVoiceRoute.chatgpt.storageKey), "cove")
    }

    func testSwitchingAuthMethodsRoutesAndEmitsIsolatedVoices() async throws {
        let storage = isolated.storage
        try ModelKeys.save("sk-openai-test", for: .openai, storage: storage)
        ModelKeys.setSelectedProvider(.openai, in: storage)
        VoiceDirect.set(.openai, on: true, storage: storage)
        VoiceCatalog.setVoice(.coral, for: .realtimeAPI, in: storage)

        let voiceModel = VoiceModel(clearTap: { _, _, _ in .clear }, phoneTool: { _, _, _ in ("", false, nil) },
                                    codex: CodexVoice(storage: storage), storage: storage)
        XCTAssertFalse(voiceModel.usesChatGPTSubscription)
        XCTAssertEqual(VoiceDirect.account(in: storage), .openai)
        XCTAssertEqual(sessionVoice(in: storage), "coral")

        let custom = CustomProvider(name: "Gateway", endpoints: [CustomEndpoint(url: "https://example.com/v1")], model: "gpt-realtime-2.1", liveVoice: true)
        CustomProviders.upsert(custom, storage: storage)
        VoiceDirect.set(.custom(custom.id), on: true, storage: storage)
        XCTAssertFalse(voiceModel.usesChatGPTSubscription)
        XCTAssertEqual(VoiceDirect.account(in: storage), .custom(custom.id))
        XCTAssertEqual(sessionVoice(in: storage), "coral")

        try isolated.seedCodexCredential()
        ModelKeys.setSelectedProvider(.chatgpt, in: storage)
        XCTAssertTrue(voiceModel.usesChatGPTSubscription)
        let initialVoice = try await runCodexStartVoice(in: storage)
        XCTAssertEqual(initialVoice, "cove")

        VoiceCatalog.setVoice(.breeze, for: .chatgpt, in: storage)
        let updatedVoice = try await runCodexStartVoice(in: storage)
        XCTAssertEqual(updatedVoice, "breeze")

        ModelKeys.setSelectedProvider(.openai, in: storage)
        XCTAssertFalse(voiceModel.usesChatGPTSubscription)
        XCTAssertEqual(sessionVoice(in: storage), "coral")
    }

    func testVoiceDirectSessionUsesSelectedVoiceAndFallsBackWhenInvalid() throws {
        let storage = isolated.storage
        try ModelKeys.save("sk-openai-test", for: .openai, storage: storage)
        VoiceDirect.set(.openai, on: true, storage: storage)
        XCTAssertEqual(sessionVoice(in: storage), "marin")

        VoiceCatalog.setVoice(.ballad, for: .realtimeAPI, in: storage)
        XCTAssertEqual(sessionVoice(in: storage), "ballad")

        let custom = CustomProvider(name: "CustomRT", endpoints: [CustomEndpoint(url: "https://custom.example.com/v1")], model: "gpt-realtime-2.1", liveVoice: true)
        CustomProviders.upsert(custom, storage: storage)
        VoiceDirect.set(.custom(custom.id), on: true, storage: storage)
        XCTAssertEqual(sessionVoice(in: storage), "ballad")

        storage.defaults.set("juniper", forKey: LiveVoiceRoute.realtimeAPI.storageKey)
        XCTAssertEqual(sessionVoice(in: storage), "marin")
    }

    func testExchangeLiveOfferSendsSelectedVoiceAndSanitizesUnsupportedValues() async throws {
        try await withURLProtocols([OpenAIStub.self]) {
            let storage = isolated.storage
            let cases: [(apply: () -> Void, expected: String)] = [
                ({}, "marin"),
                ({ VoiceCatalog.setVoice(.sage, for: .realtimeAPI, in: storage) }, "sage"),
                ({ storage.defaults.set("cove", forKey: LiveVoiceRoute.realtimeAPI.storageKey) }, "marin"),
                ({ storage.defaults.set("onyx", forKey: LiveVoiceRoute.realtimeAPI.storageKey) }, "marin"),
            ]
            for entry in cases {
                entry.apply()
                _ = try await VoiceDirect.exchangeLiveOffer("offer", model: ModelCatalog.voiceDefault, apiKey: "sk-test", storage: storage)
                let voice = ((OpenAIStub.session?["audio"] as? [String: Any])?["output"] as? [String: Any])?["voice"] as? String
                XCTAssertEqual(voice, entry.expected)
            }
        }
    }

    func testCodexVoiceStartSendsSelectedChatGPTVoiceAndSanitizesUnsupportedValues() async throws {
        let storage = isolated.storage
        try isolated.seedCodexCredential()
        let cases: [(apply: () -> Void, expected: String)] = [
            ({}, "cove"),
            ({ VoiceCatalog.setVoice(.juniper, for: .chatgpt, in: storage) }, "juniper"),
            ({ storage.defaults.set("marin", forKey: LiveVoiceRoute.chatgpt.storageKey) }, "cove"),
        ]
        for entry in cases {
            entry.apply()
            let voice = try await runCodexStartVoice(in: storage)
            XCTAssertEqual(voice, entry.expected)
        }
    }
}
