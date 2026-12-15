import Foundation
import PokiCore

enum QuickRequest: Equatable {
    case version
    case open(String)

    static func match(_ request: String) -> Self? {
        let text = request.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let prefix = ["open ", "launch ", "打开", "打開"].first(where: text.hasPrefix) {
            let target = text.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            guard !target.isEmpty else { return nil }
            let matches = KnownApps.all.filter { app in
                [app.english, app.simplified, app.traditional].contains { $0.lowercased() == target }
            }
            guard matches.count == 1, let app = matches.first, app.ids.count == 1 else { return nil }
            return .open(app.id)
        }
        let question = text.trimmingCharacters(in: CharacterSet(charactersIn: "?？.。"))
        if ["我的ios版本是多少", "我的 ios 版本是多少", "查看系统版本", "查看系統版本"].contains(question) {
            return .version
        }
        guard let prefix = ["what is ", "what's ", "what’s ", "find ", "show me ", "check "].first(where: question.hasPrefix) else { return nil }
        let subject = String(question.dropFirst(prefix.count))
        return ["my ios version", "the ios version", "the ios version on this phone", "the ios version on this iphone"].contains(subject) ? .version : nil
    }

    static func verified(_ bundle: String, after answer: PokiCore.ToolAnswer) -> Bool {
        !answer.isError && !answer.waitingForOwner && !answer.automationAuthorizationDeclined &&
            !answer.manualUnlockRequired && answer.readApp == bundle
    }
}
