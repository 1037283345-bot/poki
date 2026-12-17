import XCTest
@testable import Poki

private final class PreparedLauncher: RunnerLauncher, @unchecked Sendable {
    var configs: [LauncherConfig] = []
    var restarts = 0
    func start(config: LauncherConfig, onEvent: @escaping @Sendable (RunnerStatus) -> Void) throws {
        configs.append(config)
    }
    func restart() { restarts += 1 }
    func stop() {}
}

@MainActor
final class ComputerPreparationTests: XCTestCase {
    func testStandardSetupOnlyOffersComputerPreparation() {
        XCTAssertTrue(ComputerPreparation.enabled)
        XCTAssertEqual(StartRoute.order, [.summary])
        XCTAssertFalse(ReconnectPokiIntent.isDiscoverable)
        for (name, state) in ActivityPreview.makeSamples() {
            XCTAssertFalse(["pairing", "code", "codejust", "pairedjust"].contains(name))
            XCTAssertFalse(state.headline.localizedCaseInsensitiveContains("pairing"))
            XCTAssertFalse(state.headline.localizedCaseInsensitiveContains("loopback"))
        }
    }

    func testOldSetupLinksCannotOpenHiddenSteps() throws {
        let isolated = try IsolatedTestStorage()
        defer { try? isolated.tearDown() }
        let model = AppModel(storage: isolated.storage, computerPrepared: true)
        XCTAssertEqual(model.setupSteps, [.developerMode, .automation, .background])
        for step in ["loopback", "pairing", "runner"] {
            XCTAssertEqual(model.open(link: URL(string: "poki://setup?step=\(step)")!), .ignored)
        }
        XCTAssertEqual(model.open(link: URL(string: "poki://setup?step=automation")!), .showSetup(.automation))
    }

    func testOnlyBasicToolsBypassPhonePreparation() {
        for name in ["status", "skills", "routines", "screen_history"] {
            XCTAssertTrue(PhoneCapabilities.isBasicTool(name))
        }
        for name in ["look", "do", "unknown"] {
            XCTAssertFalse(PhoneCapabilities.isBasicTool(name))
        }
    }

    func testRevokedClientIsNotRestoredBySessionStartOrForeground() throws {
        let isolated = try IsolatedTestStorage()
        defer { try? isolated.tearDown() }
        let model = AppModel(launcher: PreparedLauncher(), imageMounted: { false },
                             storage: isolated.storage, computerPrepared: true)
        defer { model.stopSession() }
        let client = model.addConnector(name: "Fixture")
        XCTAssertTrue(model.host.accessHashes().contains(client.hash))
        model.revoke(client)
        model.startSession()
        model.wentToBackground()
        model.becameActive()
        XCTAssertFalse(model.host.accessHashes().contains(client.hash))
        XCTAssertFalse(model.capabilities.sessionAuthorized)
        XCTAssertFalse(model.capabilities.developerCompanionConnected)
    }

    func testDecliningAutomationDoesNotSuggestAConnectionOrStartAnotherLauncher() async throws {
        let isolated = try IsolatedTestStorage()
        defer { try? isolated.tearDown() }
        let automation = FakeAutomation()
        automation.holdNextOpen()
        defer { automation.answer(nil) }
        let launcher = PreparedLauncher()
        let model = AppModel(launcher: launcher, automation: automation, imageMounted: { true },
                             storage: isolated.storage, computerPrepared: true)
        defer { model.stopSession() }
        model.startSession()
        model.wakeRunner()
        model.runnerChanged(RunnerStatus(state: "running", code: "local_ddi"))
        for _ in 0..<100 where !automation.isHoldingOpen { try await Task.sleep(for: .milliseconds(10)) }
        automation.answer(["ok": false, "code": "passcode_declined", "detail": "declined"])
        for _ in 0..<100 where model.localSessionTrouble == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(try XCTUnwrap(model.localSessionTrouble).opensSetup)
        XCTAssertFalse(model.hasOpenInProcessSession)
        XCTAssertEqual(launcher.configs.count, 1)
        XCTAssertEqual(launcher.restarts, 0)
    }

    func testCachedInventoryDoesNotBecomeFreshWhenTheAppRestarts() throws {
        let isolated = try IsolatedTestStorage()
        defer { try? isolated.tearDown() }
        let file = isolated.pairingDirectory.appendingPathComponent("inventory.json")
        try JSONEncoder().encode([InstalledApps.App(id: "fixture")]).write(to: file)
        let apps = InstalledApps(cacheFile: file)
        guard case .cached(let date) = apps.inventoryAge else { return XCTFail("Expected disk snapshot") }
        apps.now = { date.addingTimeInterval(InstalledApps.cacheMaxAge + 1) }
        XCTAssertEqual(apps.inventoryAge, .unknown)
    }

    func testClientWithoutImageDoesNotAcquireDeveloperAuthorityOrRunDeferredInput() throws {
        let isolated = try IsolatedTestStorage()
        defer { try? isolated.tearDown() }
        let launcher = PreparedLauncher()
        var mounted = false
        let model = AppModel(launcher: launcher, imageMounted: { mounted }, storage: isolated.storage, computerPrepared: true)
        defer { model.stopSession() }
        model.startSession()
        XCTAssertTrue(model.sessionOn)
        XCTAssertFalse(model.capabilities.developerCompanionConnected)
        model.wakeRunner()
        XCTAssertEqual(model.runner.code, "ddi_not_mounted")
        XCTAssertEqual(SetupIssueHint.runnerIssue(model: model)?.message, AppModel.preparationNeeded)
        XCTAssertTrue(Issue.current(model).contains { $0.id == "image" })
        XCTAssertFalse(Issue.current(model).contains { ["proxy", "loopback", "pairing"].contains($0.id) })
        XCTAssertTrue(launcher.configs.isEmpty)
        mounted = true
        model.restartRunner()
        XCTAssertTrue(model.runnerPaused)
        XCTAssertTrue(launcher.configs.isEmpty)
        model.wakeRunner()
        XCTAssertEqual(launcher.configs.count, 1)
    }

    func testStopDuringAuthorizationRejectsALateOpen() async throws {
        let isolated = try IsolatedTestStorage()
        defer { try? isolated.tearDown() }
        let automation = FakeAutomation()
        automation.holdNextOpen()
        defer { automation.answer(nil) }
        let model = AppModel(launcher: PreparedLauncher(), automation: automation, imageMounted: { true },
                             storage: isolated.storage, computerPrepared: true)
        model.startSession()
        model.wakeRunner()
        model.runnerChanged(RunnerStatus(state: "running", code: "local_ddi"))
        for _ in 0..<100 where !automation.isHoldingOpen { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(automation.isHoldingOpen)
        model.stopSession()
        automation.answer(nil)
        for _ in 0..<100 where automation.closes == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(automation.closes, 1)
        XCTAssertFalse(model.capabilities.sessionAuthorized)
        XCTAssertFalse(automation.isOpen)
    }

    func testIncompatibleImageNeverFallsBackToPairing() async throws {
        let isolated = try IsolatedTestStorage()
        defer { try? isolated.tearDown() }
        let automation = FakeAutomation()
        automation.holdNextOpen()
        defer { automation.answer(nil) }
        let launcher = PreparedLauncher()
        let model = AppModel(launcher: launcher, automation: automation, imageMounted: { true },
                             storage: isolated.storage, computerPrepared: true)
        defer { model.stopSession() }
        model.startSession()
        model.wakeRunner()
        model.runnerChanged(RunnerStatus(state: "running", code: "local_ddi"))
        for _ in 0..<100 where !automation.isHoldingOpen { try await Task.sleep(for: .milliseconds(10)) }
        automation.answer(["ok": false, "code": "developer_framework_unavailable", "detail": "fixture"])
        for _ in 0..<100 where model.localSessionTrouble == nil { try await Task.sleep(for: .milliseconds(10)) }
        let trouble = try XCTUnwrap(model.localSessionTrouble)
        XCTAssertFalse(trouble.text.lowercased().contains("loopback"))
        XCTAssertFalse(model.hasOpenInProcessSession)
        XCTAssertNil(model.pairingVerifiedAt)
        XCTAssertEqual(launcher.restarts, 0)
    }

    func testNoImageLeavesBasicToolsAvailableAndDoesNotPreparePhoneServices() async throws {
        let isolated = try IsolatedTestStorage()
        defer { try? isolated.tearDown() }
        let launcher = PreparedLauncher()
        let monitor = LoopbackMonitor(probe: { _, _, _ in
            XCTFail("A prepared phone must not probe developer services")
            return ProbeResult(label: "unexpected", target: "", outcome: "failed", milliseconds: 0)
        }, observeNetwork: false)
        let model = AppModel(launcher: launcher, requiresDiskImageCheck: true, imageMounted: { false },
                             storage: isolated.storage, loopback: monitor, computerPrepared: true)
        model.becameActive()
        model.prepareForTask()
        model.startSigner()
        monitor.check()
        let status = await model.runTool("status", arguments: "{}")
        XCTAssertFalse(status.isError)
        let read = await model.runTool("look", arguments: "{}")
        XCTAssertTrue(read.isError)
        XCTAssertTrue(read.text.contains("not_sent"))
        XCTAssertFalse(model.sessionOn)
        XCTAssertFalse(model.capabilities.canAttemptAutomation)
        XCTAssertTrue(model.setupReadyForUse)
        XCTAssertFalse(model.isDone(.pairing))
        XCTAssertFalse(model.isDone(.loopback))
        XCTAssertFalse(model.canStartTasks)
        XCTAssertFalse(model.capabilities.canCollect)
        XCTAssertEqual(model.capabilities.installRoute, .computer)
        XCTAssertNil(model.signer.phone())
        XCTAssertNil(model.pairingPath)
        XCTAssertTrue(launcher.configs.isEmpty)
        model.wentToBackground()
        await Task.yield()
        XCTAssertNil(monitor.probeStartedAt)
    }

    func testMountedImageHandsOffWithoutOpeningAutomationOrVerifyingPairing() async throws {
        let isolated = try IsolatedTestStorage()
        defer { try? isolated.tearDown() }
        let launcher = PreparedLauncher()
        let automation = FakeAutomation()
        let model = AppModel(launcher: launcher, automation: automation, requiresDiskImageCheck: true,
                             imageMounted: { true }, storage: isolated.storage, computerPrepared: true)
        defer { model.stopSession() }
        XCTAssertTrue(model.canStartFromHome)
        model.startSession()
        XCTAssertTrue(model.sessionOn)
        XCTAssertFalse(model.capabilities.sessionAuthorized)
        XCTAssertTrue(launcher.configs.isEmpty)
        model.wakeRunner()
        let config = try XCTUnwrap(launcher.configs.first)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as? [String: Any])
        XCTAssertEqual(json["mounted_only"] as? Bool, true)
        XCTAssertEqual(json["in_process"] as? Bool, true)
        XCTAssertEqual(json["ddi_marker"] as? String, AppModel.ddiMarker)
        XCTAssertNil(json["pairing_file"])
        XCTAssertNil(json["device_address"])
        XCTAssertFalse(model.capabilities.sessionAuthorized)
        model.runnerChanged(RunnerStatus(state: "running", code: "local_ddi"))
        for _ in 0..<100 where !model.hasOpenInProcessSession { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(model.capabilities.sessionAuthorized)
        XCTAssertNil(model.pairingVerifiedAt)
        model.stopSession()
        XCTAssertFalse(model.capabilities.sessionAuthorized)
        XCTAssertFalse(model.sessionOn)
    }

    func testPreparedModeDoesNotReplacePairingOrOpenReconnectPaths() async throws {
        let isolated = try IsolatedTestStorage()
        defer { try? isolated.tearDown() }
        let saved = Data("unchanged".utf8)
        try saved.write(to: isolated.pairingFileURL)
        isolated.defaults.set(true, forKey: "wantsOn")
        let model = AppModel(storage: isolated.storage, computerPrepared: true)
        XCTAssertFalse(model.wantsOn)
        model.stopSession()
        XCTAssertTrue(isolated.defaults.bool(forKey: "wantsOn"))
        let started = await model.startPairing()
        XCTAssertFalse(started)
        let reconnected = await HistoryCollector.shared.reconnect(model, by: "test")
        XCTAssertFalse(reconnected)
        if case .ignored = model.open(link: isolated.pairingFileURL) {} else { XCTFail("Unexpected import") }
        XCTAssertEqual(try Data(contentsOf: isolated.pairingFileURL), saved)
        XCTAssertNil(model.pairingVerifiedAt)
    }
}
