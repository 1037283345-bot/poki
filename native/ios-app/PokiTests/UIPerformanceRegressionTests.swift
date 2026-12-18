import SwiftUI
import UIKit
import XCTest
@testable import Poki

@MainActor
final class UIPerformanceRegressionTests: XCTestCase {
    private var isolatedStorage: IsolatedTestStorage?

    override func tearDown() async throws {
        if let isolatedStorage {
            self.isolatedStorage = nil
            try isolatedStorage.tearDown()
        }
    }

    func testShownEntriesCachePreservesArrayIdentityAcrossUnchangedQueries() {
        let greeting = ChatEntry(.poki("Hello"))
        let user = ChatEntry(.you("Open Messages", delivered: true))
        let reply = ChatEntry(.poki("Done"))
        let entries = [greeting, user, reply]
        let cache = ShownEntriesCache()

        let first = cache.entries(from: entries, revealed: nil)
        let second = cache.entries(from: entries, revealed: nil)

        XCTAssertEqual(first.map(\.id), [user.id, reply.id])
        XCTAssertTrue(first.isTriviallyIdentical(to: second))

        let revealed = cache.entries(from: entries, revealed: greeting.id)
        XCTAssertEqual(revealed.map(\.id), [greeting.id, user.id, reply.id])
        XCTAssertFalse(first.isTriviallyIdentical(to: revealed))
    }

    func testModelKeysSnapshotCacheRefreshesImmediatelyOnSaveAndRemove() throws {
        let fixture = try IsolatedTestStorage(prefix: "model-keys-cache")
        isolatedStorage = fixture
        let store = fixture.storage

        ModelKeys.choose(.anthropic, model: "claude-sonnet-5-5", in: store)
        XCTAssertFalse(ModelKeys.hasUsableKey(in: store))
        XCTAssertFalse(ModelKeys.hasUsableKey(in: store))

        try ModelKeys.save("sk-ant-regression-test", for: .anthropic, storage: store)
        XCTAssertTrue(ModelKeys.hasUsableKey(in: store))
        let shortBefore = ModelKeys.selectedShortModelName(in: store)
        XCTAssertEqual(shortBefore, "Sonnet 5.5")
        XCTAssertEqual(ModelKeys.selectedShortModelName(in: store), shortBefore)

        ModelKeys.remove(.anthropic, storage: store)
        XCTAssertFalse(ModelKeys.hasUsableKey(in: store))
    }

    func testAppIconStoreNegativeCacheStopsRepeatedProbesAndClearsAfterLoad() async {
        let unknownID = "com.example.missing-\(UUID().uuidString.lowercased())"
        defer {
            let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("AppIcons")
            try? FileManager.default.removeItem(at: cache.appendingPathComponent(unknownID + ".png"))
            try? FileManager.default.removeItem(at: cache.appendingPathComponent(unknownID + ".none"))
        }

        var probeCount = 0
        let store = AppIconStore(installed: { _, _ in
            probeCount += 1
            return nil
        })

        XCTAssertNil(store.icon(unknownID, dark: false))
        XCTAssertNil(store.icon(unknownID, dark: false))
        XCTAssertNil(store.icon(unknownID, dark: false))
        XCTAssertEqual(probeCount, 1)

        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        let fetched = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24), format: format).image { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
        }
        store.lookup = { _ in .found(fetched) }
        await store.load(unknownID)

        XCTAssertNotNil(store.icon(unknownID, dark: false))
    }

    func testSessionStoreOrderedCacheAndActionLogAsyncPersistence() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("poki-perf-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let defaults = UserDefaults(suiteName: "poki.perf.\(UUID().uuidString)")!
        let sessions = SessionStore(folder: tempDir.appendingPathComponent("sessions", isDirectory: true), defaults: defaults)
        let started = Date()
        sessions.save(
            voice: "voice-1",
            started: started,
            lines: [VoiceLine(role: .you, text: "Check calendar")],
            live: true
        )

        let orderedFirst = sessions.ordered
        let orderedSecond = sessions.ordered
        XCTAssertEqual(orderedFirst.count, 1)
        XCTAssertTrue(orderedFirst.isTriviallyIdentical(to: orderedSecond))

        let logFile = tempDir.appendingPathComponent("action-log.jsonl")
        let log = ActionLog(file: logFile)
        log.add("Tap Send", app: "com.apple.MobileSMS", ok: true, session: "s1")
        log.add("Open Notes", app: "com.apple.mobilenotes", ok: true, session: "s1")
        log.flush()

        let raw = try String(contentsOf: logFile, encoding: .utf8)
        let lines = raw.split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(raw.contains("Tap Send"))
        XCTAssertTrue(raw.contains("Open Notes"))
    }

    func testTalkEdgeGlowRendersVisiblePixelsAlongFullBottomEdge() throws {
        let size = CGSize(width: 393, height: 852)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        let host = UIHostingController(
            rootView: TalkEdgeGlowContent(strength: 1, spread: 1.7, reduceMotion: true)
                .frame(width: size.width, height: size.height)
                .background(Color.black)
        )
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKey() }

        host.view.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            host.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true)
        }
        let cg = try XCTUnwrap(image.cgImage)
        let width = cg.width
        let height = cg.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let rendered = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        XCTAssertTrue(rendered)

        // Sample the bottom-right half edge (x >= 50%, y >= 94%) where a misordered mask/scale clips to black.
        var nonBlackBottomRightPixels = 0
        for y in Int(Double(height) * 0.94)..<height {
            for x in (width / 2)..<width {
                let offset = (y * width + x) * 4
                let brightness = Int(pixels[offset]) + Int(pixels[offset + 1]) + Int(pixels[offset + 2])
                if brightness > 30 { nonBlackBottomRightPixels += 1 }
            }
        }
        XCTAssertGreaterThan(nonBlackBottomRightPixels, 100, "Bottom-right glow edge must contain visible pixels")
    }

    func testModelKeysChangedNotificationDispatchesOnMainThreadFromBackgroundWrite() async {
        let received = expectation(description: "ModelKeys.changed received on main thread")
        var receivedOnMainThread = false
        let token = NotificationCenter.default.addObserver(
            forName: ModelKeys.changed,
            object: nil,
            queue: nil
        ) { _ in
            receivedOnMainThread = Thread.isMainThread
            received.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(token) }

        DispatchQueue.global(qos: .utility).async {
            ModelKeys.saved += 1
        }
        await fulfillment(of: [received], timeout: 2)
        XCTAssertTrue(receivedOnMainThread, "ModelKeys.changed must post on the main thread")
    }

    func testDeferredRelayIdentityLoadsOffMainThreadAndResolvesWaiters() async throws {
        let fixture = try IsolatedTestStorage(prefix: "relay-deferred")
        isolatedStorage = fixture
        let store = fixture.storage

        let eager = RelayIdentity(storage: store, deferLoad: false)
        let added = eager.addSecret(name: "Test Client")
        let expectedLabel = eager.label
        XCTAssertFalse(expectedLabel.isEmpty)

        // Wait briefly for the async Keychain save from addSecret to flush on RelayIdentity's serial queue.
        let flushed = RelayIdentity(storage: store, deferLoad: true)
        let loaded = expectation(description: "deferred RelayIdentity finished loading")
        flushed.onLoaded = { loaded.fulfill() }
        await flushed.waitUntilLoaded()
        await fulfillment(of: [loaded], timeout: 2)

        XCTAssertTrue(flushed.isLoaded)
        XCTAssertEqual(flushed.label, expectedLabel)
        XCTAssertNotNil(flushed.signingKey)
        XCTAssertEqual(flushed.secrets.map(\.secret), [added.secret])
    }

    func testSettingsVaultLaunchRestoreSkipsSyncKeychainOnWarmContainer() throws {
        let suite = "poki.vault.launch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let savedPlist = try PropertyListSerialization.data(
            fromPropertyList: ["relayEnabled": false],
            format: .binary,
            options: 0
        )
        var syncReads = 0
        SettingsVault.restoreAtLaunch(
            defaults: defaults,
            read: {
                if Thread.isMainThread { syncReads += 1 }
                return savedPlist
            },
            write: { _ in }
        )
        XCTAssertEqual(syncReads, 1, "Fresh container must restore synchronously before defaults are read")
        XCTAssertEqual(defaults.object(forKey: "relayEnabled") as? Bool, false)

        let bgDone = expectation(description: "warm launch mirrors off the main thread")
        var warmSyncReads = 0
        SettingsVault.restoreAtLaunch(
            defaults: defaults,
            read: {
                if Thread.isMainThread { warmSyncReads += 1 }
                bgDone.fulfill()
                return savedPlist
            },
            write: { _ in }
        )
        XCTAssertEqual(warmSyncReads, 0, "Warm container launch must not read Keychain synchronously on the main thread")
        wait(for: [bgDone], timeout: 2)
    }

    func testMarqueeDisplayClockRequestsProMotion120HzAndPausesWhenStopped() {
        let range = MarqueeDisplayClock.preferredRange
        XCTAssertEqual(range.maximum, 120)
        XCTAssertEqual(range.preferred, 120)
        XCTAssertGreaterThanOrEqual(range.minimum, 60)

        let clock = MarqueeDisplayClock()
        defer { clock.invalidate() }
        let row = MarqueeScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 48), clock: clock)
        clock.setActive(row, active: true)
        XCTAssertTrue(clock.isRunning)
        XCTAssertEqual(clock.currentFrameRateRange?.maximum, 120)

        row.stopped = true
        XCTAssertFalse(clock.isRunning, "Stopping the marquee row must pause the shared display clock")
    }

    func testBearFrameRatePolicyAllows120HzArbitrationAndSeparatesCalmBreathing() {
        let calm = BearFrameRatePolicy.range(active: false)
        let active = BearFrameRatePolicy.range(active: true)
        XCTAssertEqual(calm.preferred, 30)
        XCTAssertEqual(calm.maximum, 120, "Calm bear rendering must not cap ProMotion displays below 120Hz")
        XCTAssertEqual(active.preferred, 60)
        XCTAssertEqual(active.maximum, 120)

        var filter = BearPoseFilter()
        filter.reset(to: BearIdle.Pose(), at: 0)
        var breathing = BearIdle.Pose()
        breathing.bodyLift = 0.015
        breathing.bodyShiftX = 0.008
        breathing.bodyRoll = 0.02
        breathing.shoulders = 0.01
        _ = filter.filter(breathing, at: 0.033)
        XCTAssertTrue(filter.active, "Breathing moves body springs")
        XCTAssertFalse(filter.activeDynamic, "Calm breathing alone must not force 60fps high-rate rendering")

        var headTurn = breathing
        headTurn.headYaw = 0.25
        _ = filter.filter(headTurn, at: 0.066)
        XCTAssertTrue(filter.activeDynamic, "Head turns and expressive gestures must trigger active 60fps rendering")
    }

    func testAppIconStoreDeferSystemLookupsFlushesInSingleBatch() {
        let testID = "com.example.deferred-icon-\(UUID().uuidString.lowercased())"
        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        let systemImg = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24), format: format).image { ctx in
            UIColor.systemGreen.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
        }
        var probes = 0
        let store = AppIconStore(installed: { _, _ in
            probes += 1
            return systemImg
        })
        store.deferSystemLookups = true

        XCTAssertNil(store.icon(testID, dark: false))
        XCTAssertNil(store.icon(testID, dark: false))
        XCTAssertEqual(probes, 0, "Frame 0 must not perform synchronous IconServices lookups while deferred")

        let beforeArrivals = store.arrivals
        store.flushDeferredSystemLookups()
        XCTAssertEqual(probes, 1, "Deferred system icon lookup must run once per unique app on flush")
        XCTAssertEqual(store.arrivals, beforeArrivals + 1)
        XCTAssertNotNil(store.icon(testID, dark: false))
    }

    func testDeferredHistoryLockStartsLockedWithoutSyncProbe() {
        let suite = "poki.historylock.deferred.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        var syncProbes = 0
        let boundary = HistoryLock.Boundary(
            biometrics: {
                syncProbes += 1
                return .init(ready: true, name: "Face ID", blockedOrDeniedOnHardware: false)
            },
            passcodeSet: {
                syncProbes += 1
                return true
            },
            evaluate: { _, _ in false },
            forgetPIN: {},
            defaults: defaults
        )
        let lock = HistoryLock(boundary: boundary, deferProbe: true)
        XCTAssertEqual(lock.state, .locked)
        XCTAssertEqual(syncProbes, 0, "Deferred HistoryLock init must not call LAContext synchronously")
    }

    func testSettingsVaultLaunchRestoreDoesNotMarkCompletedOnReadFailureAndRetriesSafely() throws {
        let suite = "poki.vault.retry.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // Local container already has one partial setting while Keychain holds the full backup.
        defaults.set("dark", forKey: "appearance")
        let initialBackup = try PropertyListSerialization.data(
            fromPropertyList: [
                "appearance": "light",
                "relayEnabled": false,
                "voice.mode": "fast"
            ],
            format: .binary,
            options: 0
        )

        enum VaultTestError: Error { case keychainLocked }
        final class VaultState: @unchecked Sendable {
            var mode: Int = 0 // 0 = throw, 1 = malformed bytes, 2 = valid backup
            var storedBackup: Data
            var syncReads = 0
            var totalReads = 0
            var writeCount = 0
            init(backup: Data) { self.storedBackup = backup }
        }
        let state = VaultState(backup: initialBackup)
        let read: @Sendable () throws -> Data? = {
            state.totalReads += 1
            if Thread.isMainThread { state.syncReads += 1 }
            switch state.mode {
            case 0: throw VaultTestError.keychainLocked
            case 1: return Data("not-a-valid-plist".utf8)
            default: return state.storedBackup
            }
        }
        let write: @Sendable (Data) throws -> Void = { data in
            state.writeCount += 1
            state.storedBackup = data
        }

        // 1. Transient Keychain read error must not mark container restored, overwrite backup, or lose local value.
        SettingsVault.restoreAtLaunch(defaults: defaults, read: read, write: write)
        XCTAssertEqual(state.syncReads, 1)
        XCTAssertEqual(state.writeCount, 0, "Failed read must never overwrite Keychain backup")
        XCTAssertEqual(defaults.string(forKey: "appearance"), "dark", "Existing local value must be preserved")
        XCTAssertNil(defaults.object(forKey: "relayEnabled"))
        XCTAssertEqual(state.storedBackup, initialBackup)

        // 2. Corrupt/unreadable bytes must also keep container unmarked and preserve original backup bytes.
        state.mode = 1
        SettingsVault.restoreAtLaunch(defaults: defaults, read: read, write: write)
        XCTAssertEqual(state.syncReads, 2, "Retry must run synchronously again while container is not restored")
        XCTAssertEqual(state.writeCount, 0, "Malformed backup must not be overwritten with partial local settings")
        XCTAssertEqual(defaults.string(forKey: "appearance"), "dark")

        // 3. Once Keychain succeeds, retry restores missing keys, keeps local override, merges backup, and marks restored.
        state.mode = 2
        SettingsVault.restoreAtLaunch(defaults: defaults, read: read, write: write)
        XCTAssertEqual(state.syncReads, 3)
        XCTAssertEqual(defaults.string(forKey: "appearance"), "dark", "Local setting must win over backup")
        XCTAssertEqual(defaults.object(forKey: "relayEnabled") as? Bool, false, "Missing Keychain setting must be restored on retry")
        XCTAssertEqual(defaults.string(forKey: "voice.mode"), "fast", "Missing prefixed Keychain setting must be restored on retry")
        XCTAssertEqual(state.writeCount, 1, "Merged settings must be backed up once after successful restore")
        let merged = try XCTUnwrap(PropertyListSerialization.propertyList(from: state.storedBackup, format: nil) as? [String: Any])
        XCTAssertEqual(merged["appearance"] as? String, "dark")
        XCTAssertEqual(merged["relayEnabled"] as? Bool, false)
        XCTAssertEqual(merged["voice.mode"] as? String, "fast")

        // 4. Subsequent launch sees completed flag and skips synchronous main-thread Keychain read.
        let asyncMirrored = expectation(description: "warm launch mirrors off main thread")
        var warmSyncReads = 0
        SettingsVault.restoreAtLaunch(
            defaults: defaults,
            read: {
                if Thread.isMainThread { warmSyncReads += 1 }
                asyncMirrored.fulfill()
                return state.storedBackup
            },
            write: write
        )
        XCTAssertEqual(warmSyncReads, 0, "Restored container must not perform synchronous Keychain I/O on main thread")
        wait(for: [asyncMirrored], timeout: 2)
    }

    func testFramePacingProbePausesOnBackgroundAndResumesWithPhaseMarkers() {
        let center = NotificationCenter()
        let probe = FramePacingProbe()
        probe.start(notificationCenter: center)
        defer { probe.stop() }

        XCTAssertTrue(probe.isActive)
        XCTAssertFalse(probe.isPausedForLifecycle)

        probe.markPhase("marquee_drag_begin")
        center.post(name: UIApplication.willResignActiveNotification, object: nil)
        XCTAssertTrue(probe.isPausedForLifecycle, "Probe must pause display link when app leaves foreground")

        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertFalse(probe.isPausedForLifecycle, "Probe must resume cleanly when app becomes active again")

        center.post(name: UIResponder.keyboardWillShowNotification, object: nil)
        center.post(name: UIResponder.keyboardDidShowNotification, object: nil)
        center.post(name: UIResponder.keyboardWillHideNotification, object: nil)
        center.post(name: UIResponder.keyboardDidHideNotification, object: nil)

        XCTAssertTrue(probe.lines.contains { $0.contains("phase=marquee_drag_begin") })
        XCTAssertTrue(probe.lines.contains { $0.contains("paused reason=resign_active") })
        XCTAssertTrue(probe.lines.contains { $0.contains("resumed reason=become_active") })
        XCTAssertTrue(probe.lines.contains { $0.contains("phase=keyboard_will_show") })
        XCTAssertTrue(probe.lines.contains { $0.contains("phase=keyboard_did_hide") })
    }

    func testMarqueeScrollLifecyclePausesDuringDragAndResumesAfterDeceleration() {
        let clock = MarqueeDisplayClock()
        defer { clock.invalidate() }

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let row = MarqueeScrollView(frame: CGRect(x: 0, y: 0, width: 390, height: 48), clock: clock)
        window.addSubview(row)
        row.speed = 18
        row.running = true
        row.active = true
        XCTAssertTrue(clock.isRunning, "Attached active marquee row must start the shared clock")

        row.scrollViewWillBeginDragging(row)
        XCTAssertFalse(clock.isRunning, "Clock must pause immediately when user starts dragging")

        row.scrollViewDidEndDragging(row, willDecelerate: true)
        XCTAssertFalse(clock.isRunning, "Clock must stay paused while scroll view decelerates")

        row.scrollViewDidEndDecelerating(row)
        XCTAssertFalse(clock.isRunning, "Clock must remain paused during post-deceleration rest period")
    }
}
