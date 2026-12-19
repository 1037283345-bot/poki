import Foundation
import PokiCore
import XCTest
@testable import Poki

/// Shared constructors for AppModel, VoiceModel, and CodexVoice test fixtures.
@MainActor
enum TestAppFactory {
    static func makeApp(
        launcher: RunnerLauncher = FakeLauncher(),
        pairer: DevicePairing = FakePairing(),
        automation: InProcessAutomation = PKInProcess.shared(),
        transport: HTTPTransport? = nil,
        requiresDiskImageCheck: Bool? = nil,
        imageMounted: @escaping () -> Bool = { AppModel.localDDIMounted },
        localVPNAvailable: Bool? = nil,
        codex: (any SubscriptionVoice)? = nil,
        storage: PokiStorage? = nil
    ) -> AppModel {
        AppModel(
            launcher: launcher,
            pairer: pairer,
            automation: automation,
            transport: transport,
            requiresDiskImageCheck: requiresDiskImageCheck,
            imageMounted: imageMounted,
            localVPNAvailable: localVPNAvailable,
            codex: codex,
            storage: storage
        )
    }

    static func makeVoice(
        phoneTool: @escaping @MainActor (String, String, PhoneOperationCancellation?) async -> PhoneAnswer = { _, _, _ in ("unused", false, nil) },
        codex: (any SubscriptionVoice)? = nil,
        transport: (any MacForwardHTTPTransport)? = nil,
        storage: PokiStorage
    ) -> VoiceModel {
        let voice = VoiceModel(
            clearTap: { _, _, _ in .clear },
            phoneTool: phoneTool,
            codex: codex,
            storage: storage
        )
        if let transport {
            voice.macForward = MacForwardRuntime(client: MacForwardClient(transport: transport))
        }
        return voice
    }

    static func makeFakeConnectionVoice(
        phoneTool: @escaping @MainActor (String, String, PhoneOperationCancellation?) async -> PhoneAnswer = { _, _, _ in ("unused", false, nil) },
        transport: (any MacForwardHTTPTransport)? = nil,
        storage: PokiStorage
    ) -> (voice: VoiceModel, time: FakeTime, link: () -> FakeConnection) {
        let time = FakeTime()
        var currentLink: FakeConnection?
        let voice = VoiceModel(
            clearTap: { _, _, _ in .clear },
            phoneTool: phoneTool,
            connection: { onEvent, onClosed in
                let link = FakeConnection()
                link.onEvent = onEvent
                link.onClosed = onClosed
                currentLink = link
                return link
            },
            time: time.clock,
            storage: storage
        )
        if let transport {
            voice.macForward = MacForwardRuntime(client: MacForwardClient(transport: transport))
        }
        return (voice, time, { currentLink! })
    }
}

/// Mock JSON-RPC bridge for `CodexVoice` lifecycle and migration tests.
@MainActor
final class CodexVoiceBridgeStub {
    private var emit: (@MainActor (String) -> Void)?
    private(set) var startCount = 0
    private(set) var sentMethods: [String] = []
    private(set) var accountRefreshRequests: [Bool] = []

    func push(_ payload: [String: Any], file: StaticString = #filePath, line: UInt = #line) {
        do {
            let text = try TestJSON.encodeString(payload)
            Task { @MainActor in self.emit?(text) }
        } catch {
            XCTFail("Failed to encode mock RPC payload: \(error)", file: file, line: line)
        }
    }

    func makeVoice(
        codexService: String? = nil,
        home: URL? = nil,
        prepareStorage: (() -> CodexAccount.StorageState)? = nil,
        onMethod: @escaping @MainActor (_ method: String, _ id: Any, _ stub: CodexVoiceBridgeStub) -> Void
    ) -> CodexVoice {
        CodexVoice(
            startBridge: { [weak self] _, next in
                self?.startCount += 1
                self?.emit = next
                return true
            },
            sendBridge: { [weak self] text in
                guard let self else { return false }
                let object: [String: Any]
                do {
                    object = try TestJSON.decodeObject(text)
                } catch {
                    XCTFail("Failed to decode sendBridge payload: \(error)")
                    return false
                }
                guard let method = object["method"] as? String,
                      let id = object["id"] else { return false }
                self.sentMethods.append(method)
                if method == "account/read", let params = object["params"] as? [String: Any],
                   let refresh = params["refreshToken"] as? Bool {
                    self.accountRefreshRequests.append(refresh)
                }
                onMethod(method, id, self)
                return true
            },
            prepareStorage: prepareStorage,
            codexService: codexService,
            home: home
        )
    }
}
