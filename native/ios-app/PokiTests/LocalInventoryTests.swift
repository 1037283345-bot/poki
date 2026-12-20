import XCTest
@testable import Poki

@MainActor
final class LocalInventoryTests: XCTestCase {
    override func tearDown() async throws { DynamicApps.set([]) }

    func testLocalNamesRefreshWithoutPairingAndDoNotProveAbsence() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = InstalledApps(cacheFile: file, useLocalDirectory: true)
        directory.phone = { XCTFail("Unexpected device connection"); return nil }
        directory.hasIcon = { _ in nil }
        directory.search = { _ in [] }
        directory.localDirectory = { [.init(id: "test.local", name: "Local Fixture", type: "User")] }
        let result = await directory.findResult(name: "Local Fixture", purpose: nil)
        XCTAssertEqual(result.bundleIDs, ["test.local"])
        XCTAssertEqual(KnownApps.installedLaunchID("Local Fixture", isInstalled: { _ in false }), "test.local")
        let inventory = await directory.list()
        XCTAssertNil(directory.installed("test.other", in: inventory))
        directory.localDirectory = { [] }
        let missing = await directory.findResult(name: "Local Fixture", purpose: nil)
        XCTAssertTrue(missing.text.contains("could not tell"), missing.text)
        XCTAssertNil(KnownApps.installedLaunchID("Local Fixture", isInstalled: { _ in false }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testSnapshotCannotMakeAnUnverifiedBundleLaunchable() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try JSONEncoder().encode([InstalledApps.App(id: "test.uninstalled", name: "Gone Fixture")]).write(to: file)
        let directory = InstalledApps(cacheFile: file, useLocalDirectory: true)
        directory.localDirectory = { [] }
        let inventory = await directory.list()
        XCTAssertNil(inventory)
        XCTAssertNil(KnownApps.installedLaunchID("Gone Fixture", isInstalled: { _ in false }))
    }

    #if targetEnvironment(simulator)
    func testSetupNamesNeedIndependentInstallationEvidenceAndYieldToLocalNames() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let id = try XCTUnwrap(Bundle.main.bundleIdentifier)
        let names = [InstalledApps.App(id: id, name: "From Setup", type: "User"),
                     InstalledApps.App(id: "test.uninstalled", name: "Gone", type: "User")]
        try JSONEncoder().encode(names).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let directory = InstalledApps(cacheFile: file.appendingPathExtension("missing"), useLocalDirectory: true, setupCache: file)
        directory.localDirectory = { [] }
        let fallback = await directory.list()
        XCTAssertEqual(fallback?.apps.map(\.name), ["From Setup"])
        directory.localDirectory = { [.init(id: id, name: "On Phone", type: "User")] }
        let local = await directory.list()
        XCTAssertEqual(local?.apps.map(\.name), ["On Phone"])
    }

    func testSimulatorDirectoryFindsInstalledAppByItsActualName() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = InstalledApps(cacheFile: file, useLocalDirectory: true)
        let inventory = await directory.list()
        let id = try XCTUnwrap(Bundle.main.bundleIdentifier)
        let app = try XCTUnwrap(inventory?.apps.first { $0.id == id })
        let name = try XCTUnwrap(app.name)
        XCTAssertEqual(KnownApps.installedLaunchID(name), id)
        XCTAssertTrue(inventory?.partial == true)
    }
    #endif
}
