import Foundation

enum PokiSigningIdentity {
    static func profile(_ data: Data) -> [String: Any]? {
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data.subdata(in: start.lowerBound..<end.upperBound), format: nil)) as? [String: Any]
    }

    static func group(info: [String: Any], allowed: [String]?) -> String? {
        let base = info["PokiAppGroup"] as? String ?? "group.nz.zheha.poki"
        guard base.hasPrefix("group."), !base.hasSuffix("."), !base.contains("*") else { return nil }
        let declared = info["ALTAppGroups"] as? [String]
        let groups = Set(allowed ?? declared ?? [base]).filter { declared?.contains($0) != false }
        if groups.contains(base) { return base }
        let candidates = groups.filter { id in
            id.hasPrefix(base + ".") && !id.hasSuffix(".") && !id.contains("*")
        }
        return candidates.count == 1 ? candidates.first : nil
    }

    static func sharedGroup(in bundle: Bundle) -> String? {
        let profile = bundle.url(forResource: "embedded", withExtension: "mobileprovision")
            .flatMap { try? Data(contentsOf: $0) }.flatMap(Self.profile)
        let entitlements = profile?["Entitlements"] as? [String: Any]
        let allowed = entitlements?["com.apple.security.application-groups"] as? [String]
        guard let group = group(info: bundle.infoDictionary ?? [:], allowed: allowed),
              FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) != nil else { return nil }
        return group
    }
}
