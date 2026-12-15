import XCTest
@testable import Poki

final class ResignedStorageTests: XCTestCase {
    func testDefaultKeychainGroupSurvivesReplacement() throws {
        let service = "test.\(UUID().uuidString)"
        defer { Keychain.delete("probe", service: service) }
        for generation in 0...2 {
            let value = Data([UInt8(generation)])
            try Keychain.write(value, account: "probe", service: service)
            XCTAssertEqual(try Keychain.read("probe", service: service), value)
        }
    }

    #if targetEnvironment(simulator)
    func testResignedInstallation() throws {
        guard let input = ProcessInfo.processInfo.environment["POKI_REFRESH_GENERATION"],
              let generation = Int(input), (0...2).contains(generation) else {
            throw XCTSkip("Run on the re-signed simulator fixture")
        }
        let app = Bundle.main
        let group = "group.nz.zheha.poki.ALTTEAM"
        XCTAssertEqual(SharedContainer.appGroup, group)
        let plugin = try XCTUnwrap(app.builtInPlugInsURL?.appendingPathComponent("PokiWidgets.appex"))
        let widget = try XCTUnwrap(Bundle(url: plugin))
        XCTAssertEqual(widget.bundleIdentifier, "org.example.poki.ALTTEAM.widgets")
        XCTAssertEqual(PokiSigningIdentity.sharedGroup(in: widget), group)
        let file = try XCTUnwrap(SharedContainer.url?.appendingPathComponent("refresh-test"))
        let service = "org.example.poki.ALTTEAM.test"
        if generation > 0 {
            let previous = Data([UInt8(generation - 1)])
            XCTAssertEqual(try Data(contentsOf: file), previous)
            XCTAssertEqual(try Keychain.read("refresh", service: service), previous)
            XCTAssertEqual(SharedContainer.defaults.data(forKey: service), previous)
        }
        let value = Data([UInt8(generation)])
        try value.write(to: file)
        SharedContainer.defaults.set(value, forKey: service)
        try Keychain.write(value, account: "refresh", service: service)
    }
    #endif
}
