import XCTest
@testable import Poki

@MainActor
private final class FakeSignerTransport {
    var statusValue: [String: Any]
    var latestValue: [String: Any]
    var prepareError: SignerError?
    var finishError: SignerError?
    var teamsError: SignerError?
    /// The next teams answer fails with teamsError, the ones after it go through.
    var teamsFailsOnce = false
    var signInError: SignerError?
    var finishClearsPendingAndRequiresReauth = false
    var holdTeams = false
    private var heldTeams: [CheckedContinuation<Void, Never>] = []
    var holdPrepare = false
    private var heldPrepares: [CheckedContinuation<Void, Never>] = []
    var onSignOut: (() -> Void)?
    var nextSignInTeamID: String?
    var preparedRequests: [[String: Any]] = []
    var installRequests: [[String: Any]] = []
    var readyRoot: URL?
    private(set) var ops: [String] = []

    init(
        signedIn: Bool = true,
        needsCode: Bool = false,
        rateLimited: Bool = false,
        latestVersion: String = "0.0.1",
        latestBuild: String = "1"
    ) {
        self.statusValue = [
            "signed_in": signedIn,
            "needs_code": needsCode,
            "rate_limited": rateLimited,
            "apple_id": "tester@example.com",
            "name": "Tester",
            "team_id": "TEAMID1234",
            "keeps_password": true,
            "anisette": "https://ani.example.com",
            "channel": "beta",
            "channels": [["id": "beta", "title": "Beta"]],
        ]
        self.latestValue = [
            "tag": "app-\(latestVersion)-beta.\(latestBuild)",
            "version": latestVersion,
            "build": latestBuild,
            "channel": "beta",
        ]
    }

    func releaseTeams() {
        let waiting = heldTeams
        heldTeams = []
        for continuation in waiting { continuation.resume() }
    }

    func releasePrepare() {
        let waiting = heldPrepares
        heldPrepares = []
        for continuation in waiting { continuation.resume() }
    }

    func send(_ request: [String: Any], _ progress: (@Sendable ([String: Any]) -> Void)?) async throws -> Data {
        let op = request["op"] as? String ?? ""
        ops.append(op)
        switch op {
        case "status":
            return try JSONSerialization.data(withJSONObject: ["v": statusValue])
        case "check_update":
            return try JSONSerialization.data(withJSONObject: ["v": latestValue])
        case "teams":
            if holdTeams {
                await withCheckedContinuation { heldTeams.append($0) }
            }
            if let teamsError {
                if teamsFailsOnce { self.teamsError = nil }
                throw teamsError
            }
            return try JSONSerialization.data(withJSONObject: [
                "v": [["team_id": "TEAMID1234", "name": "Tester", "kind": "Individual", "is_free": true]],
            ])
        case "prepare":
            preparedRequests.append(request)
            let snapAppleID = statusValue["apple_id"] as? String ?? "tester@example.com"
            let snapTeamID = statusValue["team_id"] as? String ?? "TEAMID1234"
            let kind = request["kind"] as? String ?? "update"
            let sourceBundleID = request["installed_bundle_id"] as? String ?? "nz.zheha.poki.\(snapTeamID)"
            let bundleID = kind == "update" ? "nz.zheha.poki.\(snapTeamID)" : sourceBundleID
            if holdPrepare {
                await withCheckedContinuation { heldPrepares.append($0) }
            }
            if let prepareError { throw prepareError }
            var ipaPath = "/tmp/nonexistent-poki.ipa"
            var payload: [String: Any] = [
                "kind": kind,
                "ipa": ipaPath,
                "bundle_id": bundleID,
                "source_bundle_id": sourceBundleID,
                "apple_id": snapAppleID,
                "team_id": snapTeamID,
                "version": latestValue["version"] ?? "9.9.9",
                "build": latestValue["build"] ?? "999",
                "tag": latestValue["tag"] ?? "app-9.9.9",
                "team_name": "Tester",
                "team_is_free": true,
                "profile_expires_at": 4_102_444_800,
                "prepared_at": 1_700_000_000,
            ]
            if let readyRoot {
                let dir = readyRoot.appendingPathComponent("ready/\(kind)", isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let ipaURL = dir.appendingPathComponent("Poki-signed.ipa")
                try Data("fake-ipa-\(snapTeamID)".utf8).write(to: ipaURL)
                ipaPath = ipaURL.path
                payload["ipa"] = ipaPath
                let manifestData = try JSONSerialization.data(withJSONObject: payload)
                try manifestData.write(to: dir.appendingPathComponent("manifest.json"))
            }
            return try JSONSerialization.data(withJSONObject: ["v": payload])
        case "install":
            installRequests.append(request)
            return try JSONSerialization.data(withJSONObject: ["v": ["installed": true]])
        case "sign_out":
            statusValue["signed_in"] = false
            statusValue["needs_code"] = false
            statusValue["needs_reauth"] = false
            statusValue.removeValue(forKey: "apple_id")
            statusValue.removeValue(forKey: "team_id")
            onSignOut?()
            return try JSONSerialization.data(withJSONObject: ["v": [:]])
        case "choose_team":
            if let teamID = request["team_id"] as? String {
                statusValue["team_id"] = teamID
            }
            return try JSONSerialization.data(withJSONObject: ["v": [:]])
        case "sign_in":
            if let signInError { throw signInError }
            if let id = request["apple_id"] as? String {
                statusValue["apple_id"] = id
            }
            if let nextTeam = nextSignInTeamID {
                statusValue["team_id"] = nextTeam
                nextSignInTeamID = nil
            }
            statusValue["needs_code"] = false
            statusValue["needs_reauth"] = false
            statusValue["signed_in"] = true
            return try JSONSerialization.data(withJSONObject: ["v": ["needs_code": false]])
        case "finish_sign_in":
            if let finishError {
                if finishClearsPendingAndRequiresReauth {
                    statusValue["needs_code"] = false
                    statusValue["signed_in"] = false
                    statusValue["needs_reauth"] = true
                }
                throw finishError
            }
            statusValue["needs_code"] = false
            statusValue["needs_reauth"] = false
            statusValue["signed_in"] = true
            return try JSONSerialization.data(withJSONObject: ["v": [:]])
        case "cancel_sign_in":
            statusValue["needs_code"] = false
            return try JSONSerialization.data(withJSONObject: ["v": [:]])
        case "resend_code":
            let next = Int64(Date().timeIntervalSince1970) + 60
            statusValue["resend_available_at"] = next
            return try JSONSerialization.data(withJSONObject: ["v": ["resend_available_at": next]])
        default:
            return try JSONSerialization.data(withJSONObject: ["v": NSNull()])
        }
    }
}

@MainActor
final class SelfSignerTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() async throws {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        try await super.tearDown()
    }

    private func makeTempHome() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("poki-selfsigner-test-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeSigner(
        _ fake: FakeSignerTransport,
        home: URL? = nil,
        teamID: String? = "TEAMID1234",
        bundleID: String? = nil,
        appIdentifier: String? = nil,
        bundlePath: String = "/private/var/containers/Bundle/Application/1111/Poki.app"
    ) -> SelfSigner {
        let resolvedBundleID = bundleID ?? teamID.map { "nz.zheha.poki.\($0)" } ?? "nz.zheha.poki"
        let resolvedAppID = appIdentifier ?? teamID.map { "\($0).\(resolvedBundleID)" }
        let identity = SelfSigner.InstalledAppIdentity(
            bundleID: resolvedBundleID,
            teamID: teamID,
            appIdentifier: resolvedAppID,
            bundlePath: bundlePath
        )
        return SelfSigner(
            transport: { req, prog in try await fake.send(req, prog) },
            home: home ?? makeTempHome(),
            installedApp: identity
        )
    }

    private func settle() async {
        for _ in 0..<40 { await Task.yield() }
    }

    func testDueUpdatePreflightsAndResumesWithTheRestoredPhoneConnection() async {
        let fake = FakeSignerTransport(latestVersion: "99.0.0", latestBuild: "999")
        let signer = makeSigner(fake)
        var connected = false
        signer.phone = { connected ? ["host": "10.7.0.1"] : nil }
        signer.ensurePhoneConnection = { automatic in
            XCTAssertTrue(automatic)
            XCTAssertFalse(fake.ops.contains("prepare"), "Signing cannot start while loopback is down")
            await Task.yield()
            connected = true
            return true
        }
        await signer.reload()
        _ = await signer.checkLatest()

        XCTAssertEqual(fake.ops.filter { $0 == "prepare" }.count, 1)
        XCTAssertEqual(signer.ready["update"]?.version, "99.0.0")
        XCTAssertFalse(fake.ops.contains("install"), "Automatic preparation must not install")
    }

    func testRenewalInstallStopsWhenFreshPreflightCannotRestoreLoopback() async {
        let fake = FakeSignerTransport(latestVersion: "99.0.0", latestBuild: "999")
        let signer = makeSigner(fake)
        signer.phone = { ["host": "10.7.0.1"] }
        signer.isIdle = { true }
        await signer.reload()
        await signer.prepare(kind: "refresh")
        XCTAssertEqual(signer.next?.kind, "refresh")
        var attempts = 0
        signer.ensurePhoneConnection = { automatic in
            XCTAssertFalse(automatic)
            attempts += 1
            return false
        }
        await signer.install()

        XCTAssertEqual(attempts, 1)
        XCTAssertFalse(fake.ops.contains("install"), "A previously reachable phone is not enough to install")
        XCTAssertEqual(signer.installFinish, .idle)
    }

    func testRenewalRetriesExplainTheSameOutageWithoutRelaunchingRecovery() async {
        let fake = FakeSignerTransport(latestVersion: "99.0.0", latestBuild: "999")
        let signer = makeSigner(fake)
        signer.phone = { ["host": "10.7.0.1"] }
        signer.isIdle = { true }
        await signer.reload()
        await signer.prepare(kind: "refresh")
        XCTAssertEqual(signer.next?.kind, "refresh")
        signer.phone = { nil }
        signer.whyUnreachable = { .cellular }

        var startedAt: Date?
        var launches = 0
        var alerts = 0
        let recovery = LoopbackRecovery(
            timeout: .milliseconds(25), interval: .milliseconds(2), active: { true },
            canRun: { true }, canInterrupt: { _ in true }, stillNeeded: { _ in true },
            status: { (false, startedAt) }, check: { startedAt = Date() },
            launch: { launches += 1; return {} }, onFailure: { alerts += 1 }
        )
        signer.ensurePhoneConnection = { automatic in
            await recovery.restore(for: automatic ? .automaticSigning : .signing)
        }
        signer.loopbackRecoveryAttempted = { recovery.attemptedDuringOutage }

        await signer.prepare(kind: "refresh")
        XCTAssertNil(signer.lastError, "The first timeout is reported by the recovery alert")
        XCTAssertTrue(recovery.failurePending)
        recovery.dismissFailure()
        await signer.prepare(kind: "refresh", automatic: true)
        XCTAssertNil(signer.lastError, "Automatic retries stay quiet")

        await signer.prepare(kind: "refresh")
        XCTAssertEqual(signer.shownError, LoopbackRecovery.retryHelp, "Prepare Renewal Now explains the blocked retry inline")

        let installSigner = makeSigner(fake)
        installSigner.phone = { ["host": "10.7.0.1"] }
        installSigner.isIdle = { true }
        await installSigner.reload()
        await installSigner.prepare(kind: "refresh")
        installSigner.phone = { nil }
        installSigner.whyUnreachable = signer.whyUnreachable
        installSigner.ensurePhoneConnection = signer.ensurePhoneConnection
        installSigner.loopbackRecoveryAttempted = signer.loopbackRecoveryAttempted

        await installSigner.install()
        XCTAssertEqual(installSigner.shownError, LoopbackRecovery.retryHelp, "Install Renewal explains the blocked retry inline")
        XCTAssertEqual(fake.ops.filter { $0 == "prepare" }.count, 2, "The only prepares were the two cached fixtures")
        XCTAssertFalse(fake.ops.contains("install"))
        XCTAssertEqual(launches, 1)
        XCTAssertEqual(alerts, 1)
        XCTAssertFalse(recovery.failurePending)
    }

    func testMaintainThrottlesChannelChecksEvenWhenSignedInWithLoopback() async {
        let fake = FakeSignerTransport(signedIn: true, needsCode: false, latestVersion: "0.0.1", latestBuild: "1")
        let signer = makeSigner(fake)
        signer.phone = { ["host": "10.7.0.1"] }
        await signer.reload()

        signer.maintain()
        await settle()
        XCTAssertEqual(fake.ops.filter { $0 == "check_update" }.count, 1)

        for _ in 0..<5 {
            signer.maintain()
            await settle()
        }
        XCTAssertEqual(fake.ops.filter { $0 == "check_update" }.count, 1, "repeated foreground or loopback transitions within 3 hours must not re-query the channel")
    }

    func testWaitingForVerificationCodeBlocksBackgroundSigningAndTeamLoads() async {
        let fake = FakeSignerTransport(signedIn: true, needsCode: true, latestVersion: "99.0.0", latestBuild: "999")
        let signer = makeSigner(fake)
        signer.phone = { ["host": "10.7.0.1"] }
        await signer.reload()

        signer.maintain()
        await settle()
        _ = await signer.checkLatest()
        await signer.loadTeams()

        XCTAssertFalse(fake.ops.contains("prepare"), "auto-prepare must stay quiet until the user enters the verification code")
        XCTAssertFalse(fake.ops.contains("teams"), "loading teams must not run while a verification code is pending")
    }

    func testRateLimitedAccountBlocksBackgroundSigningAndFailedAutoPrepareBacksOff() async {
        let fake = FakeSignerTransport(signedIn: true, needsCode: false, rateLimited: true, latestVersion: "99.0.0", latestBuild: "999")
        let signer = makeSigner(fake)
        signer.phone = { ["host": "10.7.0.1"] }
        await signer.reload()

        signer.maintain()
        await settle()
        _ = await signer.checkLatest()
        await signer.loadTeams()
        XCTAssertFalse(fake.ops.contains("prepare"))
        XCTAssertFalse(fake.ops.contains("teams"))

        fake.statusValue["rate_limited"] = false
        fake.prepareError = SignerError(message: "Apple has had too many sign-in attempts or codes for this Apple Account.", code: "apple_account_limit")
        await signer.reload()

        _ = await signer.checkLatest()
        XCTAssertEqual(fake.ops.filter { $0 == "prepare" }.count, 1)

        _ = await signer.checkLatest()
        signer.maintain()
        await settle()
        XCTAssertEqual(fake.ops.filter { $0 == "prepare" }.count, 1, "failed automatic prepare must back off instead of retrying on every foreground wake")
    }

    func testConcurrentLoadTeamsCoalescesIntoSingleBridgeCall() async {
        let fake = FakeSignerTransport(signedIn: true, needsCode: false)
        fake.holdTeams = true
        let signer = SelfSigner(transport: { req, prog in try await fake.send(req, prog) })
        await signer.reload()

        let first = Task { await signer.loadTeams() }
        await settle()
        let second = Task { await signer.loadTeams() }
        await settle()
        fake.releaseTeams()
        await first.value
        await second.value

        XCTAssertEqual(fake.ops.filter { $0 == "teams" }.count, 1)
    }

    func testExpiredAppleSessionOffersSignInAgainUntilSignedIn() async {
        let fake = FakeSignerTransport(signedIn: true)
        fake.teamsError = SignerError(message: SelfSigner.sessionExpiredMessage, code: SelfSigner.sessionExpiredCode)
        let signer = SelfSigner(transport: { req, prog in try await fake.send(req, prog) })
        await signer.reload()

        await signer.loadTeams()
        XCTAssertTrue(signer.sessionExpired, "an expired Apple session must surface Sign In Again even while an account is stored")
        XCTAssertTrue(signer.signedIn)

        fake.teamsError = nil
        await signer.signIn(appleID: "tester@example.com", password: "pw", keepPassword: true)
        XCTAssertFalse(signer.sessionExpired)
        XCTAssertNil(signer.lastError)
    }

    func testOtherSignerFailuresDoNotAskToSignInAgain() async {
        let fake = FakeSignerTransport(signedIn: true)
        fake.teamsError = SignerError(message: "This Apple ID has no developer team.", code: "message")
        let signer = SelfSigner(transport: { req, prog in try await fake.send(req, prog) })
        await signer.reload()
        await signer.loadTeams()
        XCTAssertFalse(signer.sessionExpired)
        XCTAssertNotNil(signer.lastError)
    }

    private func expiredSigner(_ fake: FakeSignerTransport) async -> SelfSigner {
        fake.teamsError = SignerError(message: SelfSigner.sessionExpiredMessage, code: SelfSigner.sessionExpiredCode)
        let signer = makeSigner(fake)
        signer.phone = { ["host": "10.7.0.1"] }
        await signer.reload()
        await signer.loadTeams()
        XCTAssertTrue(signer.sessionExpired)
        return signer
    }

    func testAFailedSignInAgainStillShowsItsError() async {
        let fake = FakeSignerTransport(signedIn: true)
        let signer = await expiredSigner(fake)
        XCTAssertEqual(signer.lastError, SelfSigner.sessionExpiredMessage)
        XCTAssertNil(signer.shownError, "the Sign In Again row says it, so Apple's sentence is not repeated under it")

        fake.signInError = SignerError(message: "Your Apple ID or password was entered incorrectly.", code: "apple")
        await signer.signIn(appleID: "tester@example.com", password: "wrong", keepPassword: false)
        XCTAssertTrue(signer.sessionExpired, "the sign-in did not go through, so Sign In Again stays")
        XCTAssertEqual(signer.shownError, "Your Apple ID or password was entered incorrectly.", "a failed Sign In Again must say why")
        XCTAssertEqual(fake.ops.filter { $0 == "teams" }.count, 1, "a sign-in that failed asks Apple for no teams")
    }

    func testATeamsCheckStillOutCannotMarkANewSignInExpired() async {
        let fake = FakeSignerTransport(signedIn: true)
        let signer = await expiredSigner(fake)

        // The Apple Account page checks again when it opens, and the person signs in before Apple answers.
        fake.teamsFailsOnce = true
        fake.holdTeams = true
        let check = Task { await signer.loadTeams() }
        await settle()
        let signIn = Task { await signer.signIn(appleID: "tester@example.com", password: "pw", keepPassword: false) }
        await settle()
        XCTAssertFalse(fake.ops.contains("sign_in"), "the sign-in waits for the check still out")

        fake.holdTeams = false
        fake.releaseTeams()
        await check.value
        await signIn.value
        XCTAssertFalse(signer.sessionExpired, "the old session's answer must not outlast the new sign-in")
        XCTAssertNil(signer.shownError)
    }

    func testAGoodRenewalClearsSignInAgain() async {
        let fake = FakeSignerTransport(signedIn: true)
        let signer = await expiredSigner(fake)
        await signer.prepare(kind: "refresh")
        XCTAssertFalse(signer.sessionExpired, "a renewal went through Apple's developer service, so its sign-in works again")
        XCTAssertNil(signer.lastError)
    }

    func testCancelSignInClearsPendingAndAllowsSwitchingAppleAccount() async {
        let fake = FakeSignerTransport(signedIn: false, needsCode: true)
        fake.finishError = SignerError(
            message: "That verification code is incorrect. Check the 6-digit code and enter the newest code you received.",
            code: "needs_person"
        )
        let signer = SelfSigner(transport: { req, prog in try await fake.send(req, prog) })
        await signer.reload()
        signer.presentCodeSheet()

        await signer.finishSignIn(code: "000000")
        XCTAssertTrue(signer.needsCode)
        XCTAssertNotNil(signer.lastError)

        await signer.cancelSignIn()
        XCTAssertTrue(fake.ops.contains("cancel_sign_in"))
        XCTAssertFalse(signer.needsCode, "cancelling sign-in must clear needsCode so user can switch Apple Accounts")
        XCTAssertFalse(signer.signedIn)
        XCTAssertFalse(signer.needsCodeSheet)
        XCTAssertNil(signer.lastError)
    }

    func testResendCodeEnforcesSixtySecondCooldownAndRateLimitWaitDisplay() async {
        let fake = FakeSignerTransport(signedIn: false, needsCode: true)
        let signer = SelfSigner(transport: { req, prog in try await fake.send(req, prog) })
        await signer.reload()

        let start = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(signer.canResendCode(at: start))

        await signer.resendCode(now: start)
        XCTAssertEqual(fake.ops.filter { $0 == "resend_code" }.count, 1)

        fake.statusValue["resend_available_at"] = Int64(start.timeIntervalSince1970) + 60
        await signer.reload()

        let tenSecondsLater = start.addingTimeInterval(10)
        XCTAssertFalse(signer.canResendCode(at: tenSecondsLater))
        XCTAssertEqual(signer.resendCooldownSeconds(at: tenSecondsLater), 50)
        await signer.resendCode(now: tenSecondsLater)
        XCTAssertEqual(fake.ops.filter { $0 == "resend_code" }.count, 1, "must not resend during 60s cooldown")

        fake.statusValue["rate_limited"] = true
        fake.statusValue["rate_limited_until"] = Int64(start.timeIntervalSince1970) + 2700
        await signer.reload()
        XCTAssertFalse(signer.canResendCode(at: start.addingTimeInterval(120)))
        let label = signer.resendButtonTitle(at: start)
        XCTAssertTrue(label.contains("45"), "rate-limited resend button must display remaining wait minutes, got: \(label)")
    }

    func testLocalizedWrongAndExpiredCodeMessagesAreDistinct() {
        let previous = AppLocalization.shared.preference
        defer { AppLocalization.shared.preference = previous }

        let wrong = "That verification code is incorrect. Check the 6-digit code and enter the newest code you received."
        let expired = "That verification code has expired. Enter the newest 6-digit code, or request a new code."
        let incomplete = "Apple verified the code, but did not finish opening the session. Sign in again to start a fresh session."

        AppLocalization.shared.preference = "zh-Hans"
        let zhWrong = SelfSigner.localizedErrorText(wrong)
        let zhExpired = SelfSigner.localizedErrorText(expired)
        let zhIncomplete = SelfSigner.localizedErrorText(incomplete)
        XCTAssertTrue(zhWrong.contains("验证码不对"), zhWrong)
        XCTAssertFalse(zhWrong.contains("已过期"), zhWrong)
        XCTAssertTrue(zhExpired.contains("已过期") && zhExpired.contains("最新"), zhExpired)
        XCTAssertTrue(zhIncomplete.contains("重新登录"), zhIncomplete)
        XCTAssertNotEqual(zhWrong, zhExpired)
        XCTAssertNotEqual(zhWrong, zhIncomplete)
    }

    func testIncompleteSessionAfterVerificationRequiresManualSignInAndBlocksTeamsAndRenewal() async {
        let fake = FakeSignerTransport(signedIn: true, needsCode: true, latestVersion: "99.0.0", latestBuild: "999")
        fake.finishError = SignerError(
            message: "Apple verified the code, but did not finish opening the session. Sign in again to start a fresh session.",
            code: "needs_person"
        )
        fake.finishClearsPendingAndRequiresReauth = true

        let signer = SelfSigner(transport: { req, prog in try await fake.send(req, prog) })
        signer.phone = { ["host": "10.7.0.1"] }
        await signer.reload()
        signer.presentCodeSheet()

        await signer.finishSignIn(code: "654321")
        await signer.loadTeams()
        signer.maintain()
        await settle()
        _ = await signer.checkLatest()

        XCTAssertEqual(fake.ops.filter { $0 == "teams" }.count, 0, "loadTeams must not run after keyless 409 verification")
        XCTAssertEqual(fake.ops.filter { $0 == "prepare" }.count, 0, "background renewal must not prepare after keyless 409 verification")
        XCTAssertFalse(signer.signedIn, "UI must not present account as signed in when manual re-login is required")
        XCTAssertFalse(signer.needsCodeSheet, "consumed verification code sheet must close")
        XCTAssertTrue(signer.lastError?.lowercased().contains("sign in again") == true)

        let relaunched = SelfSigner(transport: { req, prog in try await fake.send(req, prog) })
        relaunched.phone = { ["host": "10.7.0.1"] }
        await relaunched.reload()
        await relaunched.loadTeams()
        relaunched.maintain()
        await settle()

        XCTAssertFalse(relaunched.signedIn, "relaunched UI must still treat account as requiring manual sign-in")
        XCTAssertEqual(fake.ops.filter { $0 == "teams" }.count, 0)
        XCTAssertEqual(fake.ops.filter { $0 == "prepare" }.count, 0)

        await relaunched.signIn(appleID: "tester@example.com", password: "pw", keepPassword: true)
        XCTAssertTrue(relaunched.signedIn)
        XCTAssertEqual(fake.ops.filter { $0 == "teams" }.count, 1)
    }

    func testSwitchingAppleAccountAndTeamInvalidatesPreparedUpdateCache() async throws {
        let home = makeTempHome()
        let fake = FakeSignerTransport(signedIn: true, latestVersion: "99.0.0", latestBuild: "3043")
        fake.readyRoot = home
        fake.statusValue["apple_id"] = "account-b@example.com"
        fake.statusValue["team_id"] = "TEAMSHARED"
        let signer = makeSigner(fake, home: home, teamID: "TEAMSHARED")
        signer.phone = { ["device_address": "10.7.0.1", "pairing_file": "/tmp/p.plist"] }
        signer.isIdle = { true }
        await signer.reload()
        _ = await signer.lookUp()

        // 1. Prepare update under Account B -> writes ready/update/manifest.json on disk.
        await signer.prepare(kind: "update")
        let manifestURL = home.appendingPathComponent("ready/update/manifest.json")
        XCTAssertEqual(signer.ready["update"]?.apple_id, "account-b@example.com")
        XCTAssertEqual(signer.ready["update"]?.team_id, "TEAMSHARED")
        XCTAssertEqual(signer.ready["update"]?.source_bundle_id, "nz.zheha.poki.TEAMSHARED")
        XCTAssertTrue(FileManager.default.fileExists(atPath: manifestURL.path))
        XCTAssertFalse(signer.updateNotReady)
        XCTAssertEqual(signer.updateStep, .install)

        // 2. Sign out and switch back to Account A: memory & disk cache must be invalidated immediately.
        await signer.signOut()
        XCTAssertNil(signer.ready["update"], "signOut must clear cached prepared update")
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("ready").path), "signOut must delete <home>/ready/")
        XCTAssertTrue(signer.updateNotReady)

        fake.nextSignInTeamID = "TEAMSHARED"
        await signer.signIn(appleID: "account-a@example.com", password: "pw", keepPassword: true)
        XCTAssertNil(signer.ready["update"], "signing in as Account A must not reuse Account B's cached update")
        XCTAssertTrue(signer.updateNotReady)
        XCTAssertEqual(signer.updateStep, .download)

        // downloadAndInstallUpdate must prepare again for Account A before installing (and install A's manifest).
        await signer.downloadAndInstallUpdate()
        XCTAssertEqual(fake.ops.filter { $0 == "prepare" }.count, 2, "must re-prepare for Account A instead of reusing Account B")
        XCTAssertEqual(fake.ops.filter { $0 == "install" }.count, 1)
        let installedManifestData = try Data(contentsOf: manifestURL)
        let installedManifest = try JSONDecoder().decode(SelfSigner.Prepared.self, from: installedManifestData)
        XCTAssertEqual(installedManifest.apple_id, "account-a@example.com")

        // 3. Direct account switch without signOut and choose(team:) must also clear memory and disk cache.
        let directSigner = makeSigner(fake, home: home, teamID: "TEAMSHARED")
        directSigner.phone = { ["device_address": "10.7.0.1", "pairing_file": "/tmp/p.plist"] }
        await directSigner.reload()
        _ = await directSigner.lookUp()
        XCTAssertEqual(directSigner.ready["update"]?.apple_id, "account-a@example.com")

        fake.nextSignInTeamID = "TEAMSHARED"
        await directSigner.signIn(appleID: "account-c@example.com", password: "pw", keepPassword: true)
        XCTAssertNil(directSigner.ready["update"], "direct account switch without signOut must clear cached update")
        XCTAssertFalse(FileManager.default.fileExists(atPath: manifestURL.path))

        await directSigner.prepare(kind: "update")
        XCTAssertFalse(directSigner.updateNotReady)
        await directSigner.choose(team: SelfSigner.Team(team_id: "TEAMOTHER1", name: "Other Team", kind: "Individual", is_free: true))
        XCTAssertNil(directSigner.ready["update"], "choose(team:) must invalidate cached prepared update")
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("ready").path))
        XCTAssertTrue(directSigner.updateNotReady)
    }

    func testRelaunchRejectsDifferentAccountAndLegacyPreparedManifests() async throws {
        let home = makeTempHome()
        let fake = FakeSignerTransport(signedIn: true, latestVersion: "99.0.0", latestBuild: "3043")
        fake.statusValue["apple_id"] = "account-a@example.com"
        fake.statusValue["team_id"] = "TEAMA12345"

        func writeDiskManifest(_ fields: [String: Any]) throws -> URL {
            let dir = home.appendingPathComponent("ready/update", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let ipa = dir.appendingPathComponent("Poki-signed.ipa")
            try Data("fake-ipa".utf8).write(to: ipa)
            var manifest = fields
            manifest["ipa"] = ipa.path
            let url = dir.appendingPathComponent("manifest.json")
            try JSONSerialization.data(withJSONObject: manifest).write(to: url)
            return url
        }

        // 1. Pre-existing disk manifest from Account B / TEAMB must be rejected on reload for Account A / TEAMA.
        let otherAccountURL = try writeDiskManifest([
            "kind": "update",
            "bundle_id": "nz.zheha.poki.TEAMB12345",
            "source_bundle_id": "nz.zheha.poki.TEAMB12345",
            "apple_id": "account-b@example.com",
            "team_id": "TEAMB12345",
            "version": "99.0.0",
            "build": "3043",
            "tag": "app-99.0.0",
            "team_name": "Team B",
            "team_is_free": true,
            "profile_expires_at": 4_102_444_800,
            "prepared_at": 1_700_000_000,
        ])
        let signerA = makeSigner(fake, home: home, teamID: "TEAMA12345")
        await signerA.reload()
        _ = await signerA.lookUp()
        XCTAssertNil(signerA.ready["update"], "mismatched account/team disk cache must be rejected on launch")
        XCTAssertTrue(signerA.updateNotReady)
        XCTAssertFalse(FileManager.default.fileExists(atPath: otherAccountURL.path))

        // 2. Legacy disk manifest missing apple_id and source_bundle_id must be rejected and never installed.
        let legacyURL = try writeDiskManifest([
            "kind": "update",
            "bundle_id": "nz.zheha.poki.TEAMA12345",
            "team_id": "TEAMA12345",
            "version": "99.0.0",
            "build": "3043",
            "tag": "app-99.0.0",
            "team_name": "Team A",
            "team_is_free": true,
            "profile_expires_at": 4_102_444_800,
            "prepared_at": 1_700_000_000,
        ])
        let signerLegacy = makeSigner(fake, home: home, teamID: "TEAMA12345")
        signerLegacy.phone = { ["device_address": "10.7.0.1", "pairing_file": "/tmp/p.plist"] }
        signerLegacy.isIdle = { true }
        await signerLegacy.reload()
        _ = await signerLegacy.lookUp()
        XCTAssertNil(signerLegacy.ready["update"], "legacy manifest without apple_id/source_bundle_id must be rejected")
        XCTAssertTrue(signerLegacy.updateNotReady)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyURL.path))
        await signerLegacy.install()
        XCTAssertFalse(fake.ops.contains("install"))

        // 3. Matching manifest with complete identity fields is loaded normally.
        _ = try writeDiskManifest([
            "kind": "update",
            "bundle_id": "nz.zheha.poki.TEAMA12345",
            "source_bundle_id": "nz.zheha.poki.TEAMA12345",
            "apple_id": "account-a@example.com",
            "team_id": "TEAMA12345",
            "version": "99.0.0",
            "build": "3043",
            "tag": "app-99.0.0",
            "team_name": "Team A",
            "team_is_free": true,
            "profile_expires_at": 4_102_444_800,
            "prepared_at": 1_700_000_000,
        ])
        let signerValid = makeSigner(fake, home: home, teamID: "TEAMA12345")
        await signerValid.reload()
        _ = await signerValid.lookUp()
        XCTAssertEqual(signerValid.ready["update"]?.apple_id, "account-a@example.com")
        XCTAssertFalse(signerValid.updateNotReady)
    }

    func testLatePrepareFromPreviousAccountIsDiscardedAfterAccountSwitch() async {
        let home = makeTempHome()
        let fake = FakeSignerTransport(signedIn: true, latestVersion: "99.0.0", latestBuild: "3043")
        fake.readyRoot = home
        fake.statusValue["apple_id"] = "account-b@example.com"
        fake.statusValue["team_id"] = "TEAMSHARED"
        fake.holdPrepare = true
        let signer = makeSigner(fake, home: home, teamID: "TEAMSHARED")
        signer.phone = { ["device_address": "10.7.0.1", "pairing_file": "/tmp/p.plist"] }
        await signer.reload()
        _ = await signer.lookUp()

        let inFlightB = Task { await signer.prepare(kind: "update") }
        await settle()
        XCTAssertEqual(fake.ops.filter { $0 == "prepare" }.count, 1)

        // Switch from Account B to Account A while Account B's prepare is still in flight.
        await signer.signOut()
        fake.nextSignInTeamID = "TEAMSHARED"
        await signer.signIn(appleID: "account-a@example.com", password: "pw", keepPassword: true)

        // Late Account B prepare now completes (even writing to disk): must be discarded and pruned.
        fake.holdPrepare = false
        fake.releasePrepare()
        await inFlightB.value

        XCTAssertNil(signer.ready["update"], "late prepare from previous account must not overwrite ready cache")
        XCTAssertTrue(signer.updateNotReady)
        XCTAssertNil(signer.lastError)
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("ready/update/manifest.json").path),
                       "late prepare from previous account must not leave stale manifest on disk")
    }

    func testTargetIdentityGuardBlocksLiveContainerMismatchedBundleTeamAndUncertainInstall() async throws {
        let home = makeTempHome()
        let userData = home.appendingPathComponent("chats.sqlite")
        try Data("keep-existing-chats".utf8).write(to: userData)

        let cases: [(name: String, teamID: String?, bundleID: String, bundlePath: String, expectedError: String)] = [
            (
                "LiveContainer bundle ID",
                "TEAMA12345",
                "com.kdt.livecontainer",
                "/private/var/containers/Bundle/Application/1111/LiveContainer.app",
                SelfSigner.containerMismatchMessage
            ),
            (
                "LiveContainer swizzled Data container path",
                "TEAMA12345",
                "nz.zheha.poki.TEAMA12345",
                "/var/mobile/Containers/Data/Application/AAAA/Documents/Applications/Poki.app",
                SelfSigner.containerMismatchMessage
            ),
            (
                "Custom bundle ID",
                "TEAMA12345",
                "com.custom.poki",
                "/private/var/containers/Bundle/Application/1111/Poki.app",
                SelfSigner.bundleMismatchMessage
            ),
            (
                "Different signing team",
                "TEAMB12345",
                "nz.zheha.poki.TEAMB12345",
                "/private/var/containers/Bundle/Application/1111/Poki.app",
                SelfSigner.teamMismatchMessage
            ),
            (
                "Uncertain identity without embedded profile",
                nil,
                "nz.zheha.poki",
                "/private/var/containers/Bundle/Application/1111/Poki.app",
                SelfSigner.targetUncertainMessage
            ),
        ]

        for entry in cases {
            let fake = FakeSignerTransport(signedIn: true, latestVersion: "99.0.0", latestBuild: "3043")
            fake.statusValue["apple_id"] = "account-a@example.com"
            fake.statusValue["team_id"] = "TEAMA12345"
            let signer = makeSigner(
                fake,
                home: home,
                teamID: entry.teamID,
                bundleID: entry.bundleID,
                bundlePath: entry.bundlePath
            )
            signer.phone = { ["device_address": "10.7.0.1", "pairing_file": "/tmp/p.plist"] }
            signer.isIdle = { true }
            await signer.reload()
            _ = await signer.lookUp()

            await signer.downloadAndInstallUpdate()
            XCTAssertEqual(signer.lastError, entry.expectedError, entry.name)
            XCTAssertFalse(fake.ops.contains("prepare"), "\(entry.name): must stop before preparing")
            XCTAssertFalse(fake.ops.contains("install"), "\(entry.name): must stop before installing")
            XCTAssertEqual(signer.installFinish, .idle, entry.name)
        }

        XCTAssertEqual(try Data(contentsOf: userData), Data("keep-existing-chats".utf8), "stopped updates must never delete existing data")

        let previousLang = AppLocalization.shared.preference
        defer { AppLocalization.shared.preference = previousLang }
        AppLocalization.shared.preference = "zh-Hans"
        for msg in [
            SelfSigner.containerMismatchMessage,
            SelfSigner.teamMismatchMessage,
            SelfSigner.bundleMismatchMessage,
            SelfSigner.targetUncertainMessage,
            SelfSigner.staleCacheMessage,
        ] {
            let localized = SelfSigner.localizedErrorText(msg)
            XCTAssertNotEqual(localized, msg, "must localize error message into zh-Hans: \(msg)")
        }
    }
}
