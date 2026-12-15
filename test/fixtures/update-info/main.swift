import Foundation

let root = URL(fileURLWithPath: CommandLine.arguments[1])
let appURL = root.appendingPathComponent("Poki.bundle")
let contents = appURL.appendingPathComponent("Contents")
let resources = contents.appendingPathComponent("Resources")
let plugins = contents.appendingPathComponent("PlugIns/PokiWidgets.appex/Contents")
try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
try FileManager.default.createDirectory(at: plugins, withIntermediateDirectories: true)
func plist(_ value: Any) throws -> Data {
    try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)
}
try plist([
    "CFBundleIdentifier": "nz.zheha.poki.TESTTEAM", "CFBundleVersion": "100",
    "CFBundleShortVersionString": "0.4.0", "PokiAppGroup": "group.nz.zheha.poki.TESTTEAM",
]).write(to: contents.appendingPathComponent("Info.plist"))
try plist(["CFBundleIdentifier": "nz.zheha.poki.TESTTEAM.widgets"]).write(to: plugins.appendingPathComponent("Info.plist"))
let profileURL = resources.appendingPathComponent("embedded.mobileprovision")
func profile(_ certs: [Data]) throws {
    try plist([
        "TeamIdentifier": ["TESTTEAM"], "DeveloperCertificates": certs,
        "Entitlements": ["application-identifier": "TESTTEAM.nz.zheha.poki.TESTTEAM", "com.apple.security.application-groups": ["group.nz.zheha.poki.TESTTEAM"]],
    ]).write(to: profileURL)
}
try profile([Data("abc".utf8)])
let channel = root.appendingPathComponent("channel.json")
let request = root.appendingPathComponent("request.json")
try Data(#"{"channel":"alpha"}"#.utf8).write(to: channel)
try Data(#"{"nonce":"first-request"}"#.utf8).write(to: request)
guard let app = Bundle(url: appURL), let first = PokiUpdateInfo.read(app: app, channelFile: channel, requestFile: request) else {
    fatalError("A complete bundle must produce public update information")
}
precondition(first["version"] as? String == "0.4.0")
precondition(first["build"] as? String == "100")
precondition(first["channel"] as? String == "alpha")
precondition(first["nonce"] as? String == "first-request")
precondition(first["extensions"] as? [String] == ["nz.zheha.poki.TESTTEAM.widgets"])
precondition(first["certificate_sha256"] as? String == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
precondition(first["key_pkcs8_pem"] == nil)
try Data(#"{"nonce":"second-request"}"#.utf8).write(to: request)
let fresh = PokiUpdateInfo.read(app: app, channelFile: channel, requestFile: request)
precondition(fresh?["nonce"] as? String == "second-request")
try profile([Data("abc".utf8), Data("different-certificate".utf8)])
precondition(PokiUpdateInfo.read(app: app, channelFile: channel, requestFile: request) == nil)
try profile([Data("abc".utf8)])
try Data(#"{"channel":"unknown"}"#.utf8).write(to: channel)
precondition(PokiUpdateInfo.read(app: app, channelFile: channel, requestFile: request) == nil)
let baseGroup = "group.nz.zheha.poki"
let rewritten = baseGroup + ".ALTTEAM"
let other = "group.com.rileytestut.AltStore.ALTTEAM"
let stale = ["PokiAppGroup": baseGroup, "ALTAppGroups": [other, rewritten]] as [String: Any]
precondition(PokiSigningIdentity.group(info: ["PokiAppGroup": baseGroup], allowed: [baseGroup + ".OTHER"], team: "ALTTEAM") == nil)
precondition(PokiSigningIdentity.group(info: stale, allowed: [other, rewritten], team: "ALTTEAM") == rewritten)
precondition(PokiSigningIdentity.group(info: stale, allowed: [other], team: "ALTTEAM") == nil)
precondition(PokiSigningIdentity.group(info: stale, allowed: nil, team: nil) == nil)
precondition(PokiSigningIdentity.group(info: [:], allowed: [baseGroup], team: nil) == baseGroup)
precondition(PokiSigningIdentity.group(info: ["PokiAppGroup": baseGroup], allowed: [other, rewritten], team: "ALTTEAM") == rewritten)
precondition(PokiSigningIdentity.group(info: ["PokiAppGroup": baseGroup], allowed: [rewritten, baseGroup + ".OTHER"], team: nil) == nil)
precondition(PokiSigningIdentity.group(info: ["PokiAppGroup": baseGroup], allowed: [baseGroup + "X.ALTTEAM"], team: "ALTTEAM") == nil)
try Data(#"{"channel":"beta"}"#.utf8).write(to: channel)
for build in 1...3 {
    let root = root.appendingPathComponent("Refresh\(build).bundle")
    let contents = root.appendingPathComponent("Contents")
    let plugin = contents.appendingPathComponent("PlugIns/PokiWidgets.appex/Contents")
    let resources = contents.appendingPathComponent("Resources")
    try FileManager.default.createDirectory(at: plugin, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
    let parent = "org.example.poki.ALTTEAM"
    var info = stale
    info["CFBundleIdentifier"] = parent
    info["CFBundleVersion"] = "\(build)"
    try plist(info).write(to: contents.appendingPathComponent("Info.plist"))
    try plist(["CFBundleIdentifier": parent + ".widgets"]).write(to: plugin.appendingPathComponent("Info.plist"))
    try plist([
        "TeamIdentifier": ["ALTTEAM"], "DeveloperCertificates": [Data("test".utf8)],
        "Entitlements": ["application-identifier": "ALTTEAM." + parent, "com.apple.security.application-groups": [other, rewritten]],
    ]).write(to: resources.appendingPathComponent("embedded.mobileprovision"))
    let snapshot = PokiUpdateInfo.read(app: Bundle(url: root)!, channelFile: channel, requestFile: request)
    precondition(snapshot?["app_group"] as? String == rewritten)
    precondition(snapshot?["extensions"] as? [String] == [parent + ".widgets"])
    precondition(snapshot?["bundle_id"] as? String == parent)
}
print("Public update snapshot checks passed")
