import Foundation
import PiSwiftAI
import Security
import XCTest
@testable import Poki

@MainActor
final class CodexKeychainMigrationTests: XCTestCase {
    private var createdServices: [String] = []
    private var createdDirectories: [URL] = []

    override func tearDownWithError() throws {
        var firstError: Error?
        for service in createdServices {
            do {
                try TestKeychain.deleteAll(in: service)
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        createdServices.removeAll()
        for dir in createdDirectories {
            do {
                if FileManager.default.fileExists(atPath: dir.path(percentEncoded: false)) {
                    try FileManager.default.removeItem(at: dir)
                }
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        createdDirectories.removeAll()
        try super.tearDownWithError()
        if let firstError {
            throw firstError
        }
    }

    func testPrepareStorageMigratesLegacyContainerCredentialAndRemovesOldKey() throws {
        let service = makeTestService()
        defer { TestKeychain.assertCleanedUp(service) }
        let root = try makeTempDirectory()
        let realTarget = root.appendingPathComponent("real-container", isDirectory: true)
        try FileManager.default.createDirectory(at: realTarget, withIntermediateDirectories: true)
        let symlinkParent = root.appendingPathComponent("symlink-container", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkParent, withDestinationURL: realTarget)

        // New home does not exist yet and goes through a symlink, mirroring /var -> /private/var before directory creation.
        let newHome = symlinkParent.appendingPathComponent("CodexVoice", isDirectory: true)
        let oldHome = root.appendingPathComponent("old-container/CodexVoice", isDirectory: true)
        try FileManager.default.createDirectory(at: oldHome, withIntermediateDirectories: true)

        let oldAccount = try IsolatedTestStorage.codexAccountKey(for: oldHome)
        let secretAccess = "tok-migration-secret-\(UUID().uuidString)"
        let secretRefresh = "ref-migration-secret-\(UUID().uuidString)"
        let secretID = try TestKeychain.makeJWT(exp: 4_100_000_000, subject: "id-migration-secret")
        let rawCredential = try TestKeychain.makeCodexCredentialData(
            accessToken: secretAccess,
            refreshToken: secretRefresh,
            idToken: secretID,
            lastRefresh: "2026-11-20T08:30:00Z"
        )
        let unrelatedData = Data("keep-me".utf8)

        TestKeychain.addRaw(
            service: service,
            account: oldAccount,
            data: rawCredential,
            accessible: kSecAttrAccessibleWhenUnlocked
        )
        TestKeychain.addRaw(
            service: service,
            account: "other|keep",
            data: unrelatedData,
            accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        )

        let logMarker = UUID().uuidString
        AppLog.shared.add("test", logMarker)
        CodexAccount.prepareStorage(service: service, home: newHome)

        XCTAssertTrue(FileManager.default.fileExists(atPath: newHome.path(percentEncoded: false)))
        let newAccount = try IsolatedTestStorage.codexAccountKey(for: newHome)
        XCTAssertNotEqual(oldAccount, newAccount)

        let migrated = try XCTUnwrap(Keychain.readWithAttributes(newAccount, service: service))
        XCTAssertEqual(migrated.data, rawCredential)
        XCTAssertNotNil(migrated.modified)
        XCTAssertEqual(migrated.accessible, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        XCTAssertNil(try Keychain.read(oldAccount, service: service))
        XCTAssertEqual(try Keychain.read("other|keep", service: service), unrelatedData)
        XCTAssertEqual(CodexAccount.readAccessToken(service: service, home: newHome), secretAccess)

        let addedLogs = Array(AppLog.shared.lines.drop(while: { !$0.hasSuffix(logMarker) }).dropFirst())
        XCTAssertFalse(addedLogs.isEmpty, "Migration must record a voice log entry")
        for line in addedLogs {
            XCTAssertFalse(line.contains(secretAccess), "AppLog must never include access_token")
            XCTAssertFalse(line.contains(secretRefresh), "AppLog must never include refresh_token")
            XCTAssertFalse(line.contains(secretID), "AppLog must never include id_token")
        }

        // Running prepareStorage again must be idempotent.
        CodexAccount.prepareStorage(service: service, home: newHome)
        let afterRepeat = try XCTUnwrap(Keychain.readWithAttributes(newAccount, service: service))
        XCTAssertEqual(afterRepeat.data, rawCredential)
        XCTAssertEqual(afterRepeat.accessible, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
    }

    func testPrepareStorageSelectsNewestCredentialByLastRefreshThenJWTExpiry() throws {
        // 1) last_refresh (fractional vs non-fractional ISO-8601) takes precedence over JWT exp,
        // and replaces a corrupt current-container item.
        let serviceA = makeTestService()
        defer { TestKeychain.assertCleanedUp(serviceA) }
        let homeA = try makeTempDirectory().appendingPathComponent("CodexVoice", isDirectory: true)
        try FileManager.default.createDirectory(at: homeA, withIntermediateDirectories: true)
        let currentA = try IsolatedTestStorage.codexAccountKey(for: homeA)

        TestKeychain.addRaw(
            service: serviceA,
            account: currentA,
            data: Data("{corrupt-json".utf8),
            accessible: kSecAttrAccessibleWhenUnlocked
        )

        let olderRefreshHigherExp = try TestKeychain.makeCodexCredentialData(
            accessToken: TestKeychain.makeJWT(exp: 4_000_000_000, subject: "older-refresh"),
            lastRefresh: "2026-11-20T10:00:00Z"
        )
        let newerFractionalRefresh = try TestKeychain.makeCodexCredentialData(
            accessToken: TestKeychain.makeJWT(exp: 2_000_000_000, subject: "newer-fractional"),
            lastRefresh: "2026-11-20T10:00:00.500Z"
        )
        let nonChatGPT = try TestJSON.encodeObject([
            "auth_mode": "api_key",
            "last_refresh": "2026-12-31T23:59:59Z",
            "tokens": [
                "access_token": TestKeychain.makeJWT(exp: 9_000_000_000, subject: "ignored"),
                "refresh_token": "ref-ignored",
                "id_token": TestKeychain.makeJWT(exp: 9_000_000_000, subject: "id-ignored")
            ]
        ])

        TestKeychain.addRaw(service: serviceA, account: "cli|1111111111111111", data: olderRefreshHigherExp, accessible: kSecAttrAccessibleWhenUnlocked)
        TestKeychain.addRaw(service: serviceA, account: "cli|2222222222222222", data: newerFractionalRefresh, accessible: kSecAttrAccessibleWhenUnlocked)
        TestKeychain.addRaw(service: serviceA, account: "cli|3333333333333333", data: nonChatGPT, accessible: kSecAttrAccessibleWhenUnlocked)

        CodexAccount.prepareStorage(service: serviceA, home: homeA)

        let pickedA = try XCTUnwrap(Keychain.readWithAttributes(currentA, service: serviceA))
        XCTAssertEqual(pickedA.data, newerFractionalRefresh)
        XCTAssertEqual(pickedA.accessible, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        XCTAssertEqual(
            try Keychain.read("cli|1111111111111111", service: serviceA),
            olderRefreshHigherExp,
            "Unselected legacy cli|* records must remain untouched after migration"
        )
        XCTAssertNil(try Keychain.read("cli|2222222222222222", service: serviceA))
        XCTAssertEqual(try Keychain.read("cli|3333333333333333", service: serviceA), nonChatGPT)

        // 2) Equal last_refresh breaks ties by JWT exp.
        let serviceB = makeTestService()
        defer { TestKeychain.assertCleanedUp(serviceB) }
        let homeB = try makeTempDirectory().appendingPathComponent("CodexVoice", isDirectory: true)
        try FileManager.default.createDirectory(at: homeB, withIntermediateDirectories: true)
        let currentB = try IsolatedTestStorage.codexAccountKey(for: homeB)

        let lowerExp = try TestKeychain.makeCodexCredentialData(
            accessToken: TestKeychain.makeJWT(exp: 3_800_000_000, subject: "lower-exp"),
            lastRefresh: "2026-11-20T10:00:00Z"
        )
        let higherExp = try TestKeychain.makeCodexCredentialData(
            accessToken: TestKeychain.makeJWT(exp: 3_900_000_000, subject: "higher-exp"),
            lastRefresh: "2026-11-20T10:00:00Z"
        )
        TestKeychain.addRaw(service: serviceB, account: "cli|aaaaaaaaaaaaaaaa", data: lowerExp, accessible: kSecAttrAccessibleWhenUnlocked)
        TestKeychain.addRaw(service: serviceB, account: "cli|bbbbbbbbbbbbbbbb", data: higherExp, accessible: kSecAttrAccessibleWhenUnlocked)

        CodexAccount.prepareStorage(service: serviceB, home: homeB)

        let pickedB = try XCTUnwrap(Keychain.readWithAttributes(currentB, service: serviceB))
        XCTAssertEqual(pickedB.data, higherExp)
        XCTAssertEqual(
            try Keychain.read("cli|aaaaaaaaaaaaaaaa", service: serviceB),
            lowerExp,
            "Unselected legacy cli|* records must remain untouched after migration"
        )
        XCTAssertNil(try Keychain.read("cli|bbbbbbbbbbbbbbbb", service: serviceB))
    }

    func testPrepareStorageBreaksTiesByRealKeychainModificationDate() throws {
        let service = makeTestService()
        defer { TestKeychain.assertCleanedUp(service) }
        let home = try makeTempDirectory().appendingPathComponent("CodexVoice", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let current = try IsolatedTestStorage.codexAccountKey(for: home)

        let olderData = try TestKeychain.makeCodexCredentialData(accessToken: "opaque-older", lastRefresh: nil)
        let newerData = try TestKeychain.makeCodexCredentialData(accessToken: "opaque-newer", lastRefresh: nil)

        TestKeychain.addRaw(
            service: service,
            account: "cli|cccccccccccccccc",
            data: olderData,
            accessible: kSecAttrAccessibleWhenUnlocked
        )
        let olderItem = try XCTUnwrap(Keychain.readWithAttributes("cli|cccccccccccccccc", service: service))
        let olderModified = try XCTUnwrap(olderItem.modified)

        // Advance past Keychain's modification timestamp resolution so the second real write has a strictly newer mdate.
        TestKeychain.addRaw(
            service: service,
            account: "cli|dddddddddddddddd",
            data: newerData,
            accessible: kSecAttrAccessibleWhenUnlocked
        )
        var newerModified = try XCTUnwrap(Keychain.readWithAttributes("cli|dddddddddddddddd", service: service)?.modified)
        if newerModified <= olderModified {
            Thread.sleep(forTimeInterval: 1.1)
            let status = SecItemUpdate(
                [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: service,
                    kSecAttrAccount as String: "cli|dddddddddddddddd"
                ] as CFDictionary,
                [kSecValueData as String: newerData] as CFDictionary
            )
            XCTAssertEqual(status, errSecSuccess)
            newerModified = try XCTUnwrap(Keychain.readWithAttributes("cli|dddddddddddddddd", service: service)?.modified)
        }
        XCTAssertGreaterThan(newerModified, olderModified)

        CodexAccount.prepareStorage(service: service, home: home)

        let picked = try XCTUnwrap(Keychain.readWithAttributes(current, service: service))
        XCTAssertEqual(picked.data, newerData)
        XCTAssertEqual(
            try Keychain.read("cli|cccccccccccccccc", service: service),
            olderData,
            "Unselected legacy cli|* records must remain untouched after migration"
        )
        XCTAssertNil(try Keychain.read("cli|dddddddddddddddd", service: service))
    }

    func testPrepareStorageRejectsIncompleteNewerRecordAndPreservesValidAndInvalidRecordsSafely() throws {
        let service = makeTestService()
        defer { TestKeychain.assertCleanedUp(service) }
        let home = try makeTempDirectory().appendingPathComponent("CodexVoice", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let current = try IsolatedTestStorage.codexAccountKey(for: home)

        let validOlder = try TestKeychain.makeCodexCredentialData(
            accessToken: TestKeychain.makeJWT(exp: 4_000_000_000, subject: "valid-older"),
            refreshToken: "ref-valid-older",
            lastRefresh: "2026-11-20T08:00:00Z"
        )
        let missingRefreshNewer = try TestJSON.encodeObject([
            "auth_mode": "chatgpt",
            "last_refresh": "2026-11-22T12:00:00Z",
            "tokens": [
                "access_token": TestKeychain.makeJWT(exp: 4_500_000_000, subject: "no-refresh"),
                "id_token": TestKeychain.makeJWT(exp: 4_500_000_000, subject: "id-no-refresh")
            ]
        ])
        let invalidIDTokenNewer = try TestJSON.encodeObject([
            "auth_mode": "chatgpt",
            "last_refresh": "2026-11-23T12:00:00Z",
            "tokens": [
                "access_token": TestKeychain.makeJWT(exp: 4_600_000_000, subject: "bad-id"),
                "refresh_token": "ref-bad-id",
                "id_token": "not-a-three-part-jwt"
            ]
        ])
        let nonObjectIDTokenPayload = try TestJSON.encodeObject([
            "auth_mode": "chatgpt",
            "last_refresh": "2026-11-24T12:00:00Z",
            "tokens": [
                "access_token": TestKeychain.makeJWT(exp: 4_700_000_000, subject: "array-id"),
                "refresh_token": "ref-array-id",
                "id_token": "\(Data("{}".utf8).base64URL).\(Data("[1,2]".utf8).base64URL).sig"
            ]
        ])

        TestKeychain.addRaw(service: service, account: "cli|1000000000000001", data: validOlder, accessible: kSecAttrAccessibleWhenUnlocked)
        TestKeychain.addRaw(service: service, account: "cli|1000000000000002", data: missingRefreshNewer, accessible: kSecAttrAccessibleWhenUnlocked)
        TestKeychain.addRaw(service: service, account: "cli|1000000000000003", data: invalidIDTokenNewer, accessible: kSecAttrAccessibleWhenUnlocked)
        TestKeychain.addRaw(service: service, account: "cli|1000000000000004", data: nonObjectIDTokenPayload, accessible: kSecAttrAccessibleWhenUnlocked)

        CodexAccount.prepareStorage(service: service, home: home)

        let migrated = try XCTUnwrap(Keychain.readWithAttributes(current, service: service))
        XCTAssertEqual(migrated.data, validOlder, "Incomplete newer entries must be rejected in favor of a complete AuthDotJson")
        XCTAssertNil(try Keychain.read("cli|1000000000000001", service: service), "Migrated valid legacy copy should be removed after verification")
        // Unverified / incomplete legacy records must never be deleted by migration cleanup.
        XCTAssertEqual(try Keychain.read("cli|1000000000000002", service: service), missingRefreshNewer)
        XCTAssertEqual(try Keychain.read("cli|1000000000000003", service: service), invalidIDTokenNewer)
        XCTAssertEqual(try Keychain.read("cli|1000000000000004", service: service), nonObjectIDTokenPayload)
    }

    func testPrepareStorageRejectsMalformedLastRefreshAndInvalidIdClaimsAndRecoversValidLegacy() throws {
        // 1) Legacy entries with malformed last_refresh or invalid Rust IdClaims field types
        // must be rejected without deletion, while a valid older legacy record is recovered.
        let serviceA = makeTestService()
        defer { TestKeychain.assertCleanedUp(serviceA) }
        let homeA = try makeTempDirectory().appendingPathComponent("CodexVoice", isDirectory: true)
        try FileManager.default.createDirectory(at: homeA, withIntermediateDirectories: true)
        let currentA = try IsolatedTestStorage.codexAccountKey(for: homeA)

        let validOlder = try TestKeychain.makeCodexCredentialData(
            accessToken: TestKeychain.makeJWT(exp: 4_000_000_000, subject: "valid-older-m1"),
            refreshToken: "ref-valid-older-m1",
            idToken: TestKeychain.makeJWT(payload: [
                "sub": "user-valid",
                "email": "valid@example.com",
                "https://api.openai.com/profile": ["email": "profile@example.com"],
                "https://api.openai.com/auth": [
                    "chatgpt_plan_type": "plus",
                    "chatgpt_user_id": "user-1",
                    "chatgpt_account_id": "acct-1",
                    "chatgpt_account_is_fedramp": false
                ]
            ]),
            lastRefresh: "2026-11-20T08:00:00Z"
        )
        let malformedLastRefresh = try TestKeychain.makeCodexCredentialData(
            accessToken: TestKeychain.makeJWT(exp: 4_900_000_000, subject: "bad-date"),
            lastRefresh: "not-a-valid-rfc3339-date"
        )
        let trailingGarbageLastRefresh = try TestKeychain.makeCodexCredentialData(
            accessToken: TestKeychain.makeJWT(exp: 4_900_000_000, subject: "trailing-date"),
            lastRefresh: "2026-11-24T10:00:00Z trailing"
        )
        let badEmailClaim = try TestKeychain.makeCodexCredentialData(
            accessToken: TestKeychain.makeJWT(exp: 4_900_000_000, subject: "bad-email"),
            idToken: TestKeychain.makeJWT(payload: ["email": 123]),
            lastRefresh: "2026-11-24T10:00:00Z"
        )
        let badProfileClaim = try TestKeychain.makeCodexCredentialData(
            accessToken: TestKeychain.makeJWT(exp: 4_900_000_000, subject: "bad-profile"),
            idToken: TestKeychain.makeJWT(payload: ["https://api.openai.com/profile": ["email": 456]]),
            lastRefresh: "2026-11-24T10:00:00Z"
        )
        let nonObjectAuthClaim = try TestKeychain.makeCodexCredentialData(
            accessToken: TestKeychain.makeJWT(exp: 4_900_000_000, subject: "bad-auth-obj"),
            idToken: TestKeychain.makeJWT(payload: ["https://api.openai.com/auth": "not-an-object"]),
            lastRefresh: "2026-11-24T10:00:00Z"
        )
        let badPlanTypeClaim = try TestKeychain.makeCodexCredentialData(
            accessToken: TestKeychain.makeJWT(exp: 4_900_000_000, subject: "bad-plan-type"),
            idToken: TestKeychain.makeJWT(payload: ["https://api.openai.com/auth": ["chatgpt_plan_type": 99]]),
            lastRefresh: "2026-11-24T10:00:00Z"
        )
        let badAccountIdClaim = try TestKeychain.makeCodexCredentialData(
            accessToken: TestKeychain.makeJWT(exp: 4_900_000_000, subject: "bad-account-id"),
            idToken: TestKeychain.makeJWT(payload: ["https://api.openai.com/auth": ["chatgpt_account_id": 42]]),
            lastRefresh: "2026-11-24T10:00:00Z"
        )
        let badFedrampTypeClaim = try TestKeychain.makeCodexCredentialData(
            accessToken: TestKeychain.makeJWT(exp: 4_900_000_000, subject: "bad-fedramp-type"),
            idToken: TestKeychain.makeJWT(payload: ["https://api.openai.com/auth": ["chatgpt_account_is_fedramp": "yes"]]),
            lastRefresh: "2026-11-24T10:00:00Z"
        )
        let nullFedrampClaim = try TestKeychain.makeCodexCredentialData(
            accessToken: TestKeychain.makeJWT(exp: 4_900_000_000, subject: "null-fedramp"),
            idToken: TestKeychain.makeJWT(payload: ["https://api.openai.com/auth": ["chatgpt_account_is_fedramp": NSNull()]]),
            lastRefresh: "2026-11-24T10:00:00Z"
        )

        let invalidLegacy: [(String, Data)] = [
            ("cli|6000000000000002", malformedLastRefresh),
            ("cli|6000000000000003", trailingGarbageLastRefresh),
            ("cli|6000000000000004", badEmailClaim),
            ("cli|6000000000000005", badProfileClaim),
            ("cli|6000000000000006", nonObjectAuthClaim),
            ("cli|6000000000000007", badPlanTypeClaim),
            ("cli|6000000000000008", badAccountIdClaim),
            ("cli|6000000000000009", badFedrampTypeClaim),
            ("cli|600000000000000a", nullFedrampClaim),
        ]
        TestKeychain.addRaw(service: serviceA, account: "cli|6000000000000001", data: validOlder, accessible: kSecAttrAccessibleWhenUnlocked)
        for (account, data) in invalidLegacy {
            TestKeychain.addRaw(service: serviceA, account: account, data: data, accessible: kSecAttrAccessibleWhenUnlocked)
        }

        XCTAssertEqual(CodexAccount.prepareStorage(service: serviceA, home: homeA), .migrated)
        XCTAssertEqual(try Keychain.read(currentA, service: serviceA), validOlder)
        XCTAssertNil(try Keychain.read("cli|6000000000000001", service: serviceA))
        for (account, expectedData) in invalidLegacy {
            XCTAssertEqual(
                try Keychain.read(account, service: serviceA),
                expectedData,
                "Invalid legacy entry \(account) must not be selected or deleted"
            )
        }

        // 2) Current key failing strict last_refresh or IdClaims validation must NOT be treated as .ready
        // and must fall back to recovering a valid legacy record.
        for (label, badCurrent) in [
            ("malformed last_refresh", malformedLastRefresh),
            ("invalid IdClaims email", badEmailClaim),
            ("null chatgpt_account_is_fedramp", nullFedrampClaim),
        ] {
            let serviceB = makeTestService()
            defer { TestKeychain.assertCleanedUp(serviceB) }
            let homeB = try makeTempDirectory().appendingPathComponent("CodexVoice", isDirectory: true)
            try FileManager.default.createDirectory(at: homeB, withIntermediateDirectories: true)
            let currentB = try IsolatedTestStorage.codexAccountKey(for: homeB)

            TestKeychain.addRaw(service: serviceB, account: currentB, data: badCurrent, accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
            TestKeychain.addRaw(service: serviceB, account: "cli|7000000000000001", data: validOlder, accessible: kSecAttrAccessibleWhenUnlocked)

            XCTAssertEqual(
                CodexAccount.prepareStorage(service: serviceB, home: homeB),
                .migrated,
                "Current key with \(label) must not be accepted as .ready"
            )
            XCTAssertEqual(try Keychain.read(currentB, service: serviceB), validOlder, "Expected legacy recovery for \(label)")
            XCTAssertNil(try Keychain.read("cli|7000000000000001", service: serviceB))
        }

        // 3) Explicit null last_refresh, fractional nanosecond RFC 3339, and unknown PlanType strings remain valid.
        let serviceC = makeTestService()
        defer { TestKeychain.assertCleanedUp(serviceC) }
        let homeC = try makeTempDirectory().appendingPathComponent("CodexVoice", isDirectory: true)
        try FileManager.default.createDirectory(at: homeC, withIntermediateDirectories: true)
        let currentC = try IsolatedTestStorage.codexAccountKey(for: homeC)

        let nullLastRefreshData = try TestJSON.encodeObject([
            "auth_mode": "chatgpt",
            "last_refresh": NSNull(),
            "tokens": [
                "access_token": TestKeychain.makeJWT(exp: 4_100_000_000, subject: "null-refresh"),
                "refresh_token": "ref-null-refresh",
                "id_token": TestKeychain.makeJWT(payload: [
                    "https://api.openai.com/auth": [
                        "chatgpt_plan_type": "future_custom_plan",
                        "user_id": "legacy-user-id"
                    ]
                ])
            ]
        ])
        TestKeychain.addRaw(service: serviceC, account: currentC, data: nullLastRefreshData, accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
        XCTAssertEqual(CodexAccount.prepareStorage(service: serviceC, home: homeC), .ready)

        let nanoLastRefreshData = try TestKeychain.makeCodexCredentialData(
            accessToken: TestKeychain.makeJWT(exp: 4_100_000_000, subject: "nano-refresh"),
            lastRefresh: "2026-11-23T10:00:00.123456789Z"
        )
        try Keychain.write(nanoLastRefreshData, account: currentC, service: serviceC)
        XCTAssertEqual(CodexAccount.prepareStorage(service: serviceC, home: homeC), .ready)
    }

    func testPrepareStorageScansLegacyWhenCurrentKeyIsIncomplete() throws {
        let service = makeTestService()
        defer { TestKeychain.assertCleanedUp(service) }
        let home = try makeTempDirectory().appendingPathComponent("CodexVoice", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let current = try IsolatedTestStorage.codexAccountKey(for: home)

        let incompleteCurrent = try TestJSON.encodeObject([
            "auth_mode": "chatgpt",
            "last_refresh": "2026-11-23T12:00:00Z",
            "tokens": [
                "access_token": TestKeychain.makeJWT(exp: 4_500_000_000, subject: "incomplete-current")
            ]
        ])
        let validLegacy = try TestKeychain.makeCodexCredentialData(
            accessToken: TestKeychain.makeJWT(exp: 4_100_000_000, subject: "valid-legacy"),
            refreshToken: "ref-valid-legacy",
            lastRefresh: "2026-11-20T09:00:00Z"
        )

        TestKeychain.addRaw(service: service, account: current, data: incompleteCurrent, accessible: kSecAttrAccessibleWhenUnlocked)
        TestKeychain.addRaw(service: service, account: "cli|2000000000000001", data: validLegacy, accessible: kSecAttrAccessibleWhenUnlocked)

        CodexAccount.prepareStorage(service: service, home: home)

        let recovered = try XCTUnwrap(Keychain.readWithAttributes(current, service: service))
        XCTAssertEqual(recovered.data, validLegacy, "An incomplete current key must not block recovery from legacy keys")
        XCTAssertNil(try Keychain.read("cli|2000000000000001", service: service))
    }

    func testPrepareStoragePrefersUnexpiredCredentialOverNewerExpiredCredential() throws {
        let service = makeTestService()
        defer { TestKeychain.assertCleanedUp(service) }
        let home = try makeTempDirectory().appendingPathComponent("CodexVoice", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let current = try IsolatedTestStorage.codexAccountKey(for: home)

        let now = Int(Date().timeIntervalSince1970)
        let validUnexpired = try TestKeychain.makeCodexCredentialData(
            accessToken: TestKeychain.makeJWT(exp: now + 3600, subject: "unexpired"),
            lastRefresh: "2026-11-20T08:00:00Z"
        )
        let expiredNewer = try TestKeychain.makeCodexCredentialData(
            accessToken: TestKeychain.makeJWT(exp: now - 300, subject: "expired-newer"),
            lastRefresh: "2026-11-23T08:00:00Z"
        )

        TestKeychain.addRaw(service: service, account: "cli|3000000000000001", data: validUnexpired, accessible: kSecAttrAccessibleWhenUnlocked)
        TestKeychain.addRaw(service: service, account: "cli|3000000000000002", data: expiredNewer, accessible: kSecAttrAccessibleWhenUnlocked)

        CodexAccount.prepareStorage(service: service, home: home)

        let picked = try XCTUnwrap(Keychain.readWithAttributes(current, service: service))
        XCTAssertEqual(picked.data, validUnexpired, "An unexpired complete credential must win over an expired newer one")
        XCTAssertNil(try Keychain.read("cli|3000000000000001", service: service))
        XCTAssertEqual(
            try Keychain.read("cli|3000000000000002", service: service),
            expiredNewer,
            "Unselected legacy cli|* records must remain untouched after migration"
        )
    }

    func testEnsureAfterFirstUnlockAndPrepareStorageUpgradeWhenUnlockedItem() throws {
        // 1) ensureAfterFirstUnlock upgrades a freshly written WhenUnlocked item.
        let service1 = makeTestService()
        defer { TestKeychain.assertCleanedUp(service1) }
        let home1 = try makeTempDirectory().appendingPathComponent("CodexVoice", isDirectory: true)
        try FileManager.default.createDirectory(at: home1, withIntermediateDirectories: true)
        let account1 = try IsolatedTestStorage.codexAccountKey(for: home1)
        let data1 = try TestKeychain.makeCodexCredentialData(accessToken: "tok-upgrade-ensure", lastRefresh: "2026-11-20T12:00:00Z")

        TestKeychain.addRaw(service: service1, account: account1, data: data1, accessible: kSecAttrAccessibleWhenUnlocked)
        let before1 = try XCTUnwrap(Keychain.readWithAttributes(account1, service: service1))
        XCTAssertEqual(before1.accessible, kSecAttrAccessibleWhenUnlocked as String)

        CodexAccount.ensureAfterFirstUnlock(service: service1, home: home1)

        let after1 = try XCTUnwrap(Keychain.readWithAttributes(account1, service: service1))
        XCTAssertEqual(after1.data, data1)
        XCTAssertEqual(after1.accessible, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)

        // 2) prepareStorage also upgrades an existing valid current-container WhenUnlocked item in place.
        let service2 = makeTestService()
        defer { TestKeychain.assertCleanedUp(service2) }
        let home2 = try makeTempDirectory().appendingPathComponent("CodexVoice", isDirectory: true)
        try FileManager.default.createDirectory(at: home2, withIntermediateDirectories: true)
        let account2 = try IsolatedTestStorage.codexAccountKey(for: home2)
        let data2 = try TestKeychain.makeCodexCredentialData(accessToken: "tok-upgrade-prepare", lastRefresh: "2026-11-20T12:05:00Z")

        TestKeychain.addRaw(service: service2, account: account2, data: data2, accessible: kSecAttrAccessibleWhenUnlocked)
        CodexAccount.prepareStorage(service: service2, home: home2)

        let after2 = try XCTUnwrap(Keychain.readWithAttributes(account2, service: service2))
        XCTAssertEqual(after2.data, data2)
        XCTAssertEqual(after2.accessible, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
    }

    func testClearStoredCredentialsRemovesCurrentAndLegacyItemsAndPreventsRevival() throws {
        let service = makeTestService()
        defer { TestKeychain.assertCleanedUp(service) }
        let home = try makeTempDirectory().appendingPathComponent("CodexVoice", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let currentAccount = try IsolatedTestStorage.codexAccountKey(for: home)

        let currentData = try TestKeychain.makeCodexCredentialData(accessToken: "tok-current", lastRefresh: "2026-11-20T14:00:00Z")
        let legacyData1 = try TestKeychain.makeCodexCredentialData(accessToken: "tok-legacy-1", lastRefresh: "2026-11-19T14:00:00Z")
        let legacyData2 = try TestKeychain.makeCodexCredentialData(accessToken: "tok-legacy-2", lastRefresh: "2026-11-18T14:00:00Z")
        let unrelatedData = Data("non-cli-entry".utf8)

        TestKeychain.addRaw(service: service, account: currentAccount, data: currentData, accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
        TestKeychain.addRaw(service: service, account: "cli|deadbeef00000001", data: legacyData1, accessible: kSecAttrAccessibleWhenUnlocked)
        TestKeychain.addRaw(service: service, account: "cli|deadbeef00000002", data: legacyData2, accessible: kSecAttrAccessibleWhenUnlocked)
        TestKeychain.addRaw(service: service, account: "other|keep", data: unrelatedData, accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)

        try CodexAccount.clearStoredCredentials(service: service)

        XCTAssertNil(try Keychain.read(currentAccount, service: service))
        XCTAssertNil(try Keychain.read("cli|deadbeef00000001", service: service))
        XCTAssertNil(try Keychain.read("cli|deadbeef00000002", service: service))
        XCTAssertEqual(try Keychain.read("other|keep", service: service), unrelatedData)

        // Subsequent prepareStorage and readAccessToken must not revive any signed-out credentials.
        CodexAccount.prepareStorage(service: service, home: home)
        XCTAssertNil(CodexAccount.readAccessToken(service: service, home: home))
        let remainingCLI = try Keychain.readAll(service: service).filter { $0.account.hasPrefix("cli|") }
        XCTAssertTrue(remainingCLI.isEmpty)
    }

    func testReconnectRenewsSharedGrantBeforeStartingBrowserOrDeviceLogin() async throws {
        let service = makeTestService()
        let home = try makeTempDirectory()
        let account = try IsolatedTestStorage.codexAccountKey(for: home)
        for method in [CodexVoice.LoginMethod.browser { _ in XCTFail("Unexpected browser login") }, .deviceCode] {
            let expired = try TestKeychain.makeJWT(exp: 1, subject: "original")
            let renewed = try TestKeychain.makeJWT(exp: 4_100_000_000, subject: "renewed")
            try Keychain.write(TestKeychain.makeCodexCredentialData(accessToken: expired), account: account, service: service)
            let rotated = try TestKeychain.makeCodexCredentialData(accessToken: renewed)
            let bridge = CodexVoiceBridgeStub()
            let voice = bridge.makeVoice(codexService: service, home: home) { method, id, stub in
                if method == "account/read" {
                    do { try Keychain.write(rotated, account: account, service: service) }
                    catch { XCTFail("Could not persist renewed credential") }
                }
                stub.push(["id": id, "result": ["account": ["type": "chatgpt"]]])
            }
            defer { voice.stop() }

            try await voice.authorize(method)
            XCTAssertEqual(bridge.accountRefreshRequests, [true])
            XCTAssertFalse(bridge.sentMethods.contains("account/login/start"))
            XCTAssertTrue(CodexAccount.readAccessToken(service: service, home: home) == renewed)
        }
    }

    func testCachedAccountWithoutRotatedTokenStillOffersInteractiveLogin() async throws {
        let service = makeTestService()
        let home = try makeTempDirectory()
        let account = try IsolatedTestStorage.codexAccountKey(for: home)
        let stale = try TestKeychain.makeJWT(exp: 4_100_000_000, subject: "rejected")
        try Keychain.write(TestKeychain.makeCodexCredentialData(accessToken: stale), account: account, service: service)
        let bridge = CodexVoiceBridgeStub()
        let voice = bridge.makeVoice(codexService: service, home: home) { method, id, stub in
            if method == "account/login/start" {
                stub.push(["id": id, "result": [
                    "loginId": "fixture",
                    "authUrl": "https://auth.openai.com/oauth/authorize?redirect_uri=http://127.0.0.1:1455/auth/callback&originator=poki"
                ]])
            } else {
                stub.push(["id": id, "result": ["account": ["type": "chatgpt"]]])
            }
        }
        defer { voice.stop() }
        var opened = false
        do {
            try await voice.authorize(.browser { _ in
                opened = true
                throw CancellationError()
            })
            XCTFail("A cached account is not proof of renewal")
        } catch is CancellationError {}
        XCTAssertTrue(opened)
        XCTAssertTrue(CodexAccount.readAccessToken(service: service, home: home) == stale)
    }

    func testVoiceRequireAccountReloadsRuntimeCacheWhenStoredCredentialIsReady() async throws {
        let service = makeTestService()
        defer { TestKeychain.assertCleanedUp(service) }
        let home = try makeTempDirectory().appendingPathComponent("CodexVoice", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let account = try IsolatedTestStorage.codexAccountKey(for: home)
        let validData = try TestKeychain.makeCodexCredentialData(
            accessToken: TestKeychain.makeJWT(exp: Int(Date().timeIntervalSince1970) + 3600, subject: "voice-reload"),
            lastRefresh: "2026-11-23T10:00:00Z"
        )
        TestKeychain.addRaw(
            service: service,
            account: account,
            data: validData,
            accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        )

        var reloaded = false
        let bridge = CodexVoiceBridgeStub()
        let voice = bridge.makeVoice(codexService: service, home: home) { method, id, stub in
            switch method {
            case "account/read":
                stub.push(["id": id, "result": reloaded ? ["account": ["type": "chatgpt"]] : [:]])
            case "poki/account/reload":
                reloaded = true
                stub.push(["id": id, "result": [:]])
            case "thread/start":
                stub.push(["id": id, "result": ["thread": ["id": "reloaded-thread"]]])
            default:
                stub.push(["id": id, "result": [:]])
            }
        }
        defer { voice.stop() }

        try await voice.prepare(onEvent: { _, _ in }, onTool: { _, _ in ("", false, nil) })
        XCTAssertTrue(reloaded, "CodexVoice must reload the runtime account cache when Keychain has a valid credential")
        XCTAssertTrue(bridge.sentMethods.contains("poki/account/reload"), "Expected poki/account/reload, got \(bridge.sentMethods)")
    }

    func testKeychainUpdateAccessibilityPreservesValueData() throws {
        let service = makeTestService()
        defer { TestKeychain.assertCleanedUp(service) }
        let account = "cli|acc-upgrade-only"
        let original = try TestKeychain.makeCodexCredentialData(accessToken: "tok-original-bytes", lastRefresh: "2026-11-23T09:00:00Z")

        TestKeychain.addRaw(
            service: service,
            account: account,
            data: original,
            accessible: kSecAttrAccessibleWhenUnlocked
        )
        let before = try XCTUnwrap(Keychain.readWithAttributes(account, service: service))
        XCTAssertEqual(before.accessible, kSecAttrAccessibleWhenUnlocked as String)

        try Keychain.updateAccessibility(
            account,
            service: service,
            accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        )

        let after = try XCTUnwrap(Keychain.readWithAttributes(account, service: service))
        XCTAssertEqual(after.accessible, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        XCTAssertEqual(after.data, original, "updateAccessibility must preserve kSecValueData verbatim")

        XCTAssertThrowsError(
            try Keychain.updateAccessibility(
                "cli|missing-item",
                service: service,
                accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            )
        ) { error in
            XCTAssertEqual((error as NSError).code, Int(errSecItemNotFound))
        }
    }

    func testVoiceStartRuntimeBlocksOnLockedStorageAndRetriesAfterUnlock() async throws {
        var storageState: CodexAccount.StorageState = .locked
        let bridge = CodexVoiceBridgeStub()
        let voice = bridge.makeVoice(prepareStorage: { storageState }) { method, id, stub in
            switch method {
            case "account/read":
                stub.push(["id": id, "result": ["account": ["type": "chatgpt"]]])
            case "thread/start":
                stub.push(["id": id, "result": ["thread": ["id": "unlocked-thread"]]])
            default:
                stub.push(["id": id, "result": [:]])
            }
        }
        defer { voice.stop() }

        do {
            try await voice.prepare(onEvent: { _, _ in }, onTool: { _, _ in ("", false, nil) })
            XCTFail("Locked Keychain storage must reject runtime startup with Failure.unavailable")
        } catch let error as CodexVoice.Failure {
            XCTAssertEqual(error, .unavailable)
        }
        XCTAssertEqual(bridge.startCount, 0, "poki_codex_start must never be called while storage is .locked")

        storageState = .migrated
        try await voice.prepare(onEvent: { _, _ in }, onTool: { _, _ in ("", false, nil) })
        XCTAssertEqual(bridge.startCount, 1, "Unlocking storage must allow a subsequent startup attempt")
    }

    func testVoiceReloadsAccountCacheWhenMigratedWhileAlreadyRunning() async throws {
        var storageState: CodexAccount.StorageState = .empty
        var reloaded = false
        let bridge = CodexVoiceBridgeStub()
        let voice = bridge.makeVoice(prepareStorage: {
            let current = storageState
            if current == .migrated {
                storageState = .ready
            }
            return current
        }) { method, id, stub in
            switch method {
            case "account/read":
                stub.push(["id": id, "result": reloaded ? ["account": ["type": "chatgpt"]] : [:]])
            case "poki/account/reload":
                reloaded = true
                stub.push(["id": id, "result": [:]])
            case "thread/start":
                stub.push(["id": id, "result": ["thread": ["id": "migrated-while-running-thread"]]])
            default:
                stub.push(["id": id, "result": [:]])
            }
        }
        defer { voice.stop() }

        // First call starts runtime while Keychain has no credentials yet.
        do {
            try await voice.prepare(onEvent: { _, _ in }, onTool: { _, _ in ("", false, nil) })
            XCTFail("Empty storage with no account must fail with Failure.signIn")
        } catch let error as CodexVoice.Failure {
            XCTAssertEqual(error, .signIn)
        }
        voice.stop()

        // Runtime is now running; next prepare observes .migrated and must reload before reading account.
        storageState = .migrated
        try await voice.prepare(onEvent: { _, _ in }, onTool: { _, _ in ("", false, nil) })
        XCTAssertTrue(reloaded)
        let reloadIndex = try XCTUnwrap(bridge.sentMethods.firstIndex(of: "poki/account/reload"))
        let lastReadIndex = try XCTUnwrap(bridge.sentMethods.lastIndex(of: "account/read"))
        XCTAssertLessThan(reloadIndex, lastReadIndex)
    }

    func testSignOutGateSuppressesMigrationAndReadAccessToken() throws {
        let service = makeTestService()
        defer { TestKeychain.assertCleanedUp(service) }
        let home = try makeTempDirectory().appendingPathComponent("CodexVoice", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let current = try IsolatedTestStorage.codexAccountKey(for: home)

        let legacyData = try TestKeychain.makeCodexCredentialData(
            accessToken: TestKeychain.makeJWT(exp: 4_100_000_000, subject: "gated-legacy"),
            lastRefresh: "2026-11-23T08:00:00Z"
        )
        TestKeychain.addRaw(
            service: service,
            account: "cli|4000000000000001",
            data: legacyData,
            accessible: kSecAttrAccessibleWhenUnlocked
        )

        var activeGates = 0
        defer {
            while activeGates > 0 {
                CodexAccount.endSignOut()
                activeGates -= 1
            }
        }
        CodexAccount.beginSignOut(); activeGates += 1
        CodexAccount.beginSignOut(); activeGates += 1

        XCTAssertEqual(CodexAccount.prepareStorage(service: service, home: home), .empty)
        XCTAssertNil(CodexAccount.readAccessToken(service: service, home: home))
        XCTAssertNil(try Keychain.read(current, service: service), "Migration write must be suppressed during sign-out")
        XCTAssertEqual(try Keychain.read("cli|4000000000000001", service: service), legacyData)

        // Nested sign-out must stay gated until the final endSignOut().
        CodexAccount.endSignOut(); activeGates -= 1
        XCTAssertEqual(CodexAccount.prepareStorage(service: service, home: home), .empty)
        XCTAssertNil(try Keychain.read(current, service: service))

        // After the outermost sign-out finishes, migration works normally again.
        CodexAccount.endSignOut(); activeGates -= 1
        XCTAssertEqual(CodexAccount.prepareStorage(service: service, home: home), .migrated)
        XCTAssertEqual(try Keychain.read(current, service: service), legacyData)
        XCTAssertNil(try Keychain.read("cli|4000000000000001", service: service))
    }

    func testSignOutIncludingVoicePreservesCurrentKeyForRemoteRevokeGatesMigrationAndClearsAllCredentials() async throws {
        let codexService = makeTestService()
        defer { TestKeychain.assertCleanedUp(codexService) }
        let modelKeysService = makeTestModelKeysService()
        defer { TestKeychain.assertCleanedUp(modelKeysService) }
        let home = try makeTempDirectory().appendingPathComponent("CodexVoice", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let current = try IsolatedTestStorage.codexAccountKey(for: home)
        let legacyAccount = "cli|5000000000000001"
        let concurrentLegacyAccount = "cli|5000000000000002"

        let currentData = try TestKeychain.makeCodexCredentialData(accessToken: "tok-active-signout", lastRefresh: "2026-11-23T11:00:00Z")
        let legacyData = try TestKeychain.makeCodexCredentialData(accessToken: "tok-legacy-signout", lastRefresh: "2026-11-20T11:00:00Z")
        TestKeychain.addRaw(service: codexService, account: current, data: currentData, accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
        TestKeychain.addRaw(service: codexService, account: legacyAccount, data: legacyData, accessible: kSecAttrAccessibleWhenUnlocked)
        try ChatGPTAccount.save(
            OAuthCredentials(
                refresh: "legacy-oauth-refresh",
                access: "legacy-oauth-access",
                expires: Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000,
                clientId: "fixture-client"
            ),
            service: modelKeysService
        )
        XCTAssertNotNil(try Keychain.read("model-key.chatgpt", service: modelKeysService))

        var logoutObservedCurrentBeforeDelete: Data?
        var logoutObservedLegacyBeforeDelete: Data?
        var gatePrepareState: CodexAccount.StorageState?
        var gateReadToken: String?
        var currentAfterGatedProbe: Data?
        var legacyAfterGatedProbe: Data?
        var logoutHookError: Error?

        let bridge = CodexVoiceBridgeStub()
        let voice = bridge.makeVoice(codexService: codexService, home: home) { method, id, stub in
            switch method {
            case "account/read":
                stub.push(["id": id, "result": ["account": ["type": "chatgpt"]]])
            case "thread/start":
                stub.push(["id": id, "result": ["thread": ["id": "signout-thread"]]])
            case "account/logout":
                do {
                    logoutObservedCurrentBeforeDelete = try Keychain.read(current, service: codexService)
                    logoutObservedLegacyBeforeDelete = try Keychain.read(legacyAccount, service: codexService)
                    try Keychain.remove(current, service: codexService)
                    TestKeychain.addRaw(
                        service: codexService,
                        account: concurrentLegacyAccount,
                        data: legacyData,
                        accessible: kSecAttrAccessibleWhenUnlocked
                    )
                    gatePrepareState = CodexAccount.prepareStorage(service: codexService, home: home)
                    gateReadToken = CodexAccount.readAccessToken(service: codexService, home: home)
                    currentAfterGatedProbe = try Keychain.read(current, service: codexService)
                    legacyAfterGatedProbe = try Keychain.read(concurrentLegacyAccount, service: codexService)
                } catch {
                    logoutHookError = error
                }
                stub.push(["id": id, "result": [:]])
            default:
                stub.push(["id": id, "result": [:]])
            }
        }
        defer { voice.stop() }

        try await voice.prepare(onEvent: { _, _ in }, onTool: { _, _ in ("", false, nil) })
        try await ChatGPTAccount.signOutIncludingVoice(
            voice: voice,
            codexService: codexService,
            codexHome: home,
            modelKeysService: modelKeysService
        )

        XCTAssertNil(logoutHookError, "Unexpected Keychain error inside account/logout hook: \(String(describing: logoutHookError))")
        XCTAssertEqual(bridge.sentMethods, ["account/read", "thread/start", "thread/realtime/stop", "account/logout"])
        XCTAssertEqual(
            logoutObservedCurrentBeforeDelete,
            currentData,
            "Current cli|<current> credential must remain intact when account/logout starts so Rust can revoke tokens remotely"
        )
        XCTAssertNil(
            logoutObservedLegacyBeforeDelete,
            "Legacy cli|<old> credentials must be cleared before voice.signOut() runs"
        )
        XCTAssertEqual(gatePrepareState, .empty, "Sign-out gate must suppress migration during account/logout")
        XCTAssertTrue(gateReadToken == nil, "Sign-out gate must block readAccessToken during account/logout")
        XCTAssertNil(currentAfterGatedProbe, "Sign-out gate must prevent migrating cli|<old> back into cli|<current>")
        XCTAssertEqual(legacyAfterGatedProbe, legacyData, "Gated probe must not modify or remove cli|<old>")

        XCTAssertNil(try Keychain.read(current, service: codexService))
        XCTAssertNil(try Keychain.read(legacyAccount, service: codexService))
        XCTAssertNil(try Keychain.read(concurrentLegacyAccount, service: codexService))
        let remainingAfterSignOut = try Keychain.readAll(service: codexService).filter { $0.account.hasPrefix("cli|") }
        XCTAssertTrue(remainingAfterSignOut.isEmpty)
        XCTAssertNil(try Keychain.read("model-key.chatgpt", service: modelKeysService))
        XCTAssertTrue(
            ModelKeys.key(.chatgpt, service: modelKeysService) == nil,
            "Legacy model-key.chatgpt must be cleared after sign-out"
        )
        XCTAssertEqual(CodexAccount.prepareStorage(service: codexService, home: home), .empty)
        XCTAssertTrue(
            CodexAccount.readAccessToken(service: codexService, home: home) == nil,
            "CodexAccount.readAccessToken must stay nil after sign-out"
        )
    }

    func testSignOutFailureAfterCurrentKeyDeletionDoesNotReviveLegacyCredential() async throws {
        let codexService = makeTestService()
        defer { TestKeychain.assertCleanedUp(codexService) }
        let modelKeysService = makeTestModelKeysService()
        defer { TestKeychain.assertCleanedUp(modelKeysService) }
        let home = try makeTempDirectory().appendingPathComponent("CodexVoice", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let current = try IsolatedTestStorage.codexAccountKey(for: home)
        let legacyAccount = "cli|6000000000000001"

        let currentData = try TestKeychain.makeCodexCredentialData(accessToken: "tok-current-before-failed-logout", lastRefresh: "2026-11-23T12:00:00Z")
        let legacyData = try TestKeychain.makeCodexCredentialData(accessToken: "tok-legacy-must-not-revive", lastRefresh: "2026-11-20T12:00:00Z")
        TestKeychain.addRaw(
            service: codexService,
            account: current,
            data: currentData,
            accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        )
        TestKeychain.addRaw(
            service: codexService,
            account: legacyAccount,
            data: legacyData,
            accessible: kSecAttrAccessibleWhenUnlocked
        )
        try ChatGPTAccount.save(
            OAuthCredentials(
                refresh: "legacy-oauth-refresh-fail",
                access: "legacy-oauth-access-fail",
                expires: Date().addingTimeInterval(3600).timeIntervalSince1970 * 1000,
                clientId: "fixture-client-fail"
            ),
            service: modelKeysService
        )

        var logoutObservedCurrentBeforeDelete: Data?
        var logoutHookError: Error?
        let bridge = CodexVoiceBridgeStub()
        let voice = bridge.makeVoice(codexService: codexService, home: home) { method, id, stub in
            switch method {
            case "account/read":
                stub.push(["id": id, "result": ["account": ["type": "chatgpt"]]])
            case "thread/start":
                stub.push(["id": id, "result": ["thread": ["id": "signout-fail-thread"]]])
            case "account/logout":
                do {
                    logoutObservedCurrentBeforeDelete = try Keychain.read(current, service: codexService)
                    try Keychain.remove(current, service: codexService)
                } catch {
                    logoutHookError = error
                }
                stub.push(["id": id, "error": ["code": -32000, "message": "logout rpc failed"]])
            default:
                stub.push(["id": id, "result": [:]])
            }
        }
        defer { voice.stop() }

        try await voice.prepare(onEvent: { _, _ in }, onTool: { _, _ in ("", false, nil) })

        try await CodexAccount.$defaultService.withValue(codexService) {
            try await CodexAccount.$defaultHome.withValue(home) {
                do {
                    try await ChatGPTAccount.signOutIncludingVoice(
                        voice: voice,
                        codexService: codexService,
                        codexHome: home,
                        modelKeysService: modelKeysService
                    )
                    XCTFail("signOutIncludingVoice must propagate voice.signOut() RPC failure")
                } catch let error as CodexVoice.Failure {
                    XCTAssertEqual(error, .unavailable)
                }

                XCTAssertNil(logoutHookError, "Unexpected Keychain error inside account/logout hook: \(String(describing: logoutHookError))")
                XCTAssertEqual(
                    logoutObservedCurrentBeforeDelete,
                    currentData,
                    "Current cli|<current> credential must remain intact when account/logout starts"
                )
                XCTAssertEqual(
                    CodexAccount.prepareStorage(service: codexService, home: home),
                    .empty,
                    "Legacy cli|<old> credential must not revive after voice.signOut() fails post-current-key deletion"
                )
                XCTAssertTrue(
                    CodexAccount.accessToken == nil,
                    "CodexAccount.accessToken must stay nil after failed sign-out"
                )
                XCTAssertTrue(
                    CodexAccount.readAccessToken(service: codexService, home: home) == nil,
                    "CodexAccount.readAccessToken must stay nil after failed sign-out"
                )
                let remaining = try Keychain.readAll(service: codexService).filter { $0.account.hasPrefix("cli|") }
                XCTAssertTrue(remaining.isEmpty, "No cli|* credentials may remain in isolated service after sign-out fails")
            }
        }
    }

    // MARK: - Helpers

    private func makeTestService() -> String {
        let service = "Codex Auth Test.\(UUID().uuidString)"
        createdServices.append(service)
        return service
    }

    private func makeTestModelKeysService() -> String {
        let service = "Poki ModelKeys Test.\(UUID().uuidString)"
        createdServices.append(service)
        return service
    }

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-keychain-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        createdDirectories.append(dir)
        return dir
    }
}
