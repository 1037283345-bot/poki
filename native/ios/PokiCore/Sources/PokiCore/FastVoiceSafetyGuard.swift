import Foundation

/// Screen parsing and diagnostic redaction for Fast Voice.
public enum FastVoiceSafetyGuard {
    public struct ScreenTextRow: Equatable, Sendable {
        public let ref: Int
        public let type: String
        public let label: String
        public let frame: Rect?
        public let center: (x: Double, y: Double)?
        public let isSecure: Bool

        public static func == (lhs: ScreenTextRow, rhs: ScreenTextRow) -> Bool {
            lhs.ref == rhs.ref
                && lhs.type == rhs.type
                && lhs.label == rhs.label
                && lhs.frame == rhs.frame
                && lhs.center?.x == rhs.center?.x
                && lhs.center?.y == rhs.center?.y
                && lhs.isSecure == rhs.isSecure
        }
    }

    private static let settingsBundle = "com.apple.preferences"
    private static let calculatorBundle = "com.apple.calculator"
    private static let redactedBundles: Set<String> = [
        "com.apple.passbook",
        "com.apple.passwords",
    ]
    private static let actionControlTypes: Set<String> = [
        "Button", "MenuItem", "Link",
    ]
    private static let modalContainerTypes: Set<String> = [
        "Alert", "Sheet", "Dialog", "Popover", "Menu",
    ]
    private static let secureFieldTypes: Set<String> = [
        "SecureTextField",
    ]

    private static let passcodePageCJK = [
        "输入密码", "輸入密碼", "请输入密码", "請輸入密碼",
        "输入锁屏密码", "輸入鎖屏密碼", "解锁密码", "解鎖密碼",
        "输入旧密码", "輸入舊密碼", "输入新密码", "輸入新密碼",
        "更改密码", "更改密碼", "验证密码", "驗證密碼",
        "面容 id 与密码", "面容id与密码", "触控 id 与密码", "触控id与密码",
    ]
    private static let passcodePageLatin = [
        "enter passcode", "enter your passcode", "touch id or enter passcode",
        "face id or enter passcode", "unlock passcode", "passcode required",
        "face id & passcode", "touch id & passcode",
    ]
    private static let passcodeControlCJK = passcodePageCJK + [
        "登录", "登入", "登錄", "授权", "授權",
    ]
    private static let passcodeControlLatin = [
        "passcode", "enter passcode", "sign in", "log in", "login", "authorize",
    ]

    private static let resetPageCJK = [
        "传输或还原 iphone", "傳輸或還原 iphone", "传输或还原", "傳輸或還原",
        "抹掉所有内容和设置", "抹掉所有內容和設定",
        "恢复出厂", "恢復出廠",
        "还原所有设置", "還原所有設定", "还原网络设置", "還原網路設定",
        "还原键盘词典", "還原鍵盤詞典", "删除所有 esim", "刪除所有 esim",
    ]
    private static let resetPageLatin = [
        "transfer or reset iphone", "transfer or reset",
        "erase all content and settings", "factory reset",
        "reset all settings", "reset network settings", "reset keyboard dictionary",
        "delete all esims", "delete esim",
    ]

    private static let resetControlCJK = [
        "还原", "還原", "抹掉", "抹除", "恢复出厂", "恢復出廠", "重置",
        "传输或还原", "傳輸或還原", "删除所有", "刪除所有", "删除全部", "刪除全部",
        "清空全部", "彻底删除", "徹底刪除", "永久删除", "永久刪除",
        "注销账号", "註銷帳號",
    ]
    private static let resetControlLatin = [
        "reset", "erase", "wipe", "factory reset", "transfer or reset",
        "delete all", "erase all", "delete esim", "remove esim", "restore iphone",
    ]
    private static let destructiveDeleteCJK = [
        "删除", "刪除",
    ]
    private static let destructiveDeleteLatin = [
        "delete",
    ]

    private static let powerPageCJK = [
        "滑动来关机", "滑動來關機",
    ]
    private static let powerPageLatin = [
        "slide to power off",
    ]
    private static let powerControlCJK = [
        "关机", "關機", "滑动来关机", "滑動來關機", "重启", "重啟", "重新启动", "重新啟動", "强制重启", "強制重啟",
    ]
    private static let powerControlLatin = [
        "shut down", "shutdown", "power off", "slide to power off", "restart", "reboot",
    ]

    private static let paymentPageCJK = [
        "确认支付", "確認支付", "确认付款", "確認付款", "确认转账", "確認轉帳", "確認轉賬",
        "免密支付", "立即付款", "立即支付", "付款方式", "使用面容 id 支付", "使用密码支付",
    ]
    private static let paymentPageLatin = [
        "apple pay", "confirm with side button", "pay with passcode", "double-click to pay",
        "confirm payment",
    ]
    private static let paymentControlCJK = [
        "支付", "付款", "下单", "下單", "转账", "轉賬", "轉帳",
        "确认支付", "確認支付", "立即支付", "提交订单", "提交訂單",
        "去结算", "去結算", "结算", "結算", "立即购买", "立即購買",
        "购买", "購買", "订阅", "訂閱", "充值", "提现", "提現",
        "打款", "汇款", "匯款", "免密支付", "确认付款", "確認付款",
        "确认转账", "確認轉帳", "確認轉賬", "去付款", "去支付",
    ]
    private static let paymentControlLatin = [
        "pay", "payment", "pay now", "apple pay", "checkout", "check out",
        "place order", "submit order", "transfer", "send money", "confirm payment",
        "purchase", "buy", "buy now", "subscribe",
    ]

    /// Whether diagnostics should omit control labels on this screen.
    public static func hasHighRiskPage(screenText: String, bundleID: String?) -> Bool {
        let bundle = (bundleID ?? parseBundleID(in: screenText))?.lowercased()
        if let bundle, redactedBundles.contains(bundle) { return true }
        let rows = parseScreenTextRows(in: screenText)
        let modalOrSettings = bundle == settingsBundle || rows.contains { modalContainerTypes.contains($0.type) }
        for row in rows {
            if row.isSecure || containsSensitivePageText(row.label) { return true }
            let label = row.label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty else { continue }
            let allowCJK = modalOrSettings || actionControlTypes.contains(row.type)
                || (!label.contains(where: \.isNewline) && label.count <= 40)
            if containsAnyPhrase(label, cjk: powerControlCJK, latin: powerControlLatin, allowCJK: allowCJK)
                || containsAnyPhrase(label, cjk: resetControlCJK, latin: resetControlLatin, allowCJK: allowCJK) {
                return true
            }
            if row.type != "Key", bundle != calculatorBundle || modalOrSettings, label.count <= 24,
               containsAnyPhrase(label, cjk: destructiveDeleteCJK, latin: destructiveDeleteLatin, allowCJK: allowCJK) {
                return true
            }
            if containsAnyPhrase(label, cjk: passcodeControlCJK, latin: passcodeControlLatin, allowCJK: allowCJK)
                || containsAnyPhrase(label, cjk: paymentControlCJK, latin: paymentControlLatin, allowCJK: allowCJK) {
                if !declinesSensitiveAction(label) { return true }
            }
        }
        for line in screenText.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("app:") || trimmed.hasPrefix("did:") || trimmed.hasPrefix("elements") || trimmed.hasPrefix("screenshot:") {
                continue
            }
            if containsSensitivePageText(trimmed) { return true }
        }
        return false
    }

    private static func containsSensitivePageText(_ text: String) -> Bool {
        containsAnyPhrase(text, cjk: passcodePageCJK, latin: passcodePageLatin)
            || containsAnyPhrase(text, cjk: resetPageCJK, latin: resetPageLatin)
            || containsAnyPhrase(text, cjk: powerPageCJK, latin: powerPageLatin)
            || containsAnyPhrase(text, cjk: paymentPageCJK, latin: paymentPageLatin)
    }

    private static func declinesSensitiveAction(_ text: String) -> Bool {
        let label = text.lowercased().replacingOccurrences(of: "_", with: " ")
        let prefixes = [
            "暂不", "暫不", "暂时不", "暫時不", "先不", "不", "无需", "無需", "取消",
            "跳过", "跳過", "略过", "略過", "拒绝", "拒絕", "放弃", "放棄", "稍后", "稍後",
        ]
        if let prefix = prefixes.first(where: { label.hasPrefix($0) }) {
            let action = label.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            if ["登录", "登錄", "登入", "授权", "授權"].contains(action) { return true }
            return !["稍后", "稍後"].contains(prefix) && ["支付", "付款"].contains(action)
        }
        return label.range(
            of: #"^(?:skip|cancel|decline|do not|don't|don’t)\s+(?:log in|login|sign in|authorize|authorization|pay|payment)$"#,
            options: .regularExpression
        ) != nil
    }

    private static func containsAnyPhrase(_ text: String, cjk: [String], latin: [String], allowCJK: Bool = true) -> Bool {
        let lower = text.lowercased()
        if allowCJK, cjk.contains(where: { lower.contains($0.lowercased()) }) {
            return true
        }
        return latin.contains(where: { matchesWholeLatinPhrase($0, in: lower) })
    }

    private static func matchesWholeLatinPhrase(_ phrase: String, in lowered: String) -> Bool {
        let needle = phrase.lowercased()
        guard !needle.isEmpty else { return false }
        let isBoundary: (Character?) -> Bool = { c in c.map { !$0.isLetter && !$0.isNumber } ?? true }
        var search = lowered.startIndex..<lowered.endIndex
        while let range = lowered.range(of: needle, range: search) {
            let before = range.lowerBound == lowered.startIndex ? nil : lowered[lowered.index(before: range.lowerBound)]
            let after = range.upperBound == lowered.endIndex ? nil : lowered[range.upperBound]
            if isBoundary(before) && isBoundary(after) {
                return true
            }
            search = range.upperBound..<lowered.endIndex
        }
        return false
    }

    // MARK: - Formatted Screen Text Parsing (shared with FastVoiceActions)

    public static func parseScreenTextRows(in screenText: String) -> [ScreenTextRow] {
        var out: [ScreenTextRow] = []
        for rawLine in screenText.split(separator: "\n") {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, let (ref, rest) = parseNumberedRow(trimmed) else { continue }
            let typeToken = rest.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
            let label = extractQuotedLabel(in: rest) ?? ""
            let frame = extractBracketFrame(in: rest)
            let center: (x: Double, y: Double)? = frame.map(\.centre) ?? extractParenCenter(in: rest)
            let isSecure = secureFieldTypes.contains(typeToken)
            out.append(ScreenTextRow(ref: ref, type: typeToken, label: label, frame: frame, center: center, isSecure: isSecure))
        }
        return out
    }

    public static func parseScreenSize(in screenText: String) -> ScreenSize? {
        for rawLine in screenText.split(separator: "\n", maxSplits: 6) {
            let line = String(rawLine)
            guard let range = line.range(of: #"screen:\s*(\d+)x(\d+)\s*pt"#, options: .regularExpression) else { continue }
            let match = String(line[range])
            let nums = match.split { !$0.isNumber }.compactMap { Double($0) }
            if nums.count >= 2, nums[0] > 0, nums[1] > 0 {
                return ScreenSize(width: nums[0], height: nums[1])
            }
        }
        return nil
    }

    private static func parseBundleID(in screenText: String) -> String? {
        for rawLine in screenText.split(separator: "\n", maxSplits: 6) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("app: ") else { continue }
            let value = String(trimmed.dropFirst(5))
            if let open = value.firstIndex(of: "("), let close = value[open...].firstIndex(of: ")") {
                let inside = String(value[value.index(after: open)..<close]).trimmingCharacters(in: .whitespaces)
                if inside.contains(".") { return inside }
            }
            let first = value.components(separatedBy: "   read:").first?.trimmingCharacters(in: .whitespaces) ?? ""
            return first.isEmpty ? nil : first
        }
        return nil
    }

    private static func parseNumberedRow(_ trimmed: String) -> (ref: Int, rest: String)? {
        if trimmed.hasPrefix("["),
           let close = trimmed.firstIndex(of: "]"),
           let ref = Int(trimmed[trimmed.index(after: trimmed.startIndex)..<close]),
           ref > 0 {
            return (ref, String(trimmed[trimmed.index(after: close)...]).trimmingCharacters(in: .whitespaces))
        }
        var index = trimmed.startIndex
        if trimmed[index] == "+" || trimmed[index] == "~" {
            index = trimmed.index(after: index)
        }
        let digitStart = index
        while index < trimmed.endIndex, trimmed[index].isASCII, trimmed[index].isNumber {
            index = trimmed.index(after: index)
        }
        guard index > digitStart, index < trimmed.endIndex, trimmed[index] == " ",
              let ref = Int(trimmed[digitStart..<index]), ref > 0 else {
            return nil
        }
        return (ref, String(trimmed[trimmed.index(after: index)...]))
    }

    private static func extractQuotedLabel(in rest: String) -> String? {
        guard let firstQuote = rest.firstIndex(of: "\"") else { return nil }
        let afterFirst = rest.index(after: firstQuote)
        guard afterFirst < rest.endIndex, let lastQuote = rest[afterFirst...].lastIndex(of: "\"") else { return nil }
        return String(rest[afterFirst..<lastQuote])
    }

    private static func extractBracketFrame(in rest: String) -> Rect? {
        guard let open = rest.lastIndex(of: "["),
              let close = rest[open...].firstIndex(of: "]") else { return nil }
        let nums = rest[rest.index(after: open)..<close]
            .split(separator: ",")
            .compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard nums.count == 4 else { return nil }
        return Rect(x: nums[0], y: nums[1], width: nums[2], height: nums[3])
    }

    private static func extractParenCenter(in rest: String) -> (x: Double, y: Double)? {
        guard let open = rest.lastIndex(of: "("),
              let close = rest[open...].firstIndex(of: ")") else { return nil }
        let nums = rest[rest.index(after: open)..<close]
            .split(separator: ",")
            .compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard nums.count == 2 else { return nil }
        return (nums[0], nums[1])
    }

    private static let homeIndicator = TopSafeAreaGeometry(topInset: 0, hasDynamicIsland: false, bottomInset: 34)

    private static let navigationLabels: Set<String> = [
        "首页", "首頁", "主页", "主頁", "市集", "商城", "发现", "發現", "关注", "關注", "朋友",
        "微信", "通讯录", "通訊錄", "消息", "訊息", "消息中心", "通知", "聊天", "我", "我的",
        "home", "market", "shop", "discover", "following", "friends", "contacts", "messages",
        "notifications", "chats", "inbox", "me", "profile",
    ]

    private static func isNavigationTab(_ row: ScreenTextRow) -> Bool {
        if row.type == "Tab" { return true }
        guard ["Button", "StaticText", "Other"].contains(row.type) else { return false }
        let label = row.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let title = label.replacingOccurrences(
            of: #"(?:\s*=\s*|[,，、 ]\s*|[（(])\d+\+?(?:条未读消息|条未读|未读)?[）)]?$"#,
            with: "", options: .regularExpression
        )
        return navigationLabels.contains(title)
    }

    public static func bottomTabs(in screenText: String) -> [ScreenTextRow] {
        guard let screen = parseScreenSize(in: screenText),
              let limit = homeIndicator.bottomSafeLimit(on: screen) else { return [] }
        let rows = parseScreenTextRows(in: screenText).filter { row in
            guard !row.label.isEmpty, row.label.count <= 20, let frame = row.frame,
                  frame.width >= 2, frame.width <= screen.width * 0.55,
                  frame.y >= screen.height - 110, frame.y <= limit - 2,
                  frame.maxY >= limit - 16, frame.maxY <= screen.height else { return false }
            return isNavigationTab(row)
        }
        return rows.filter { row in
            guard let frame = row.frame else { return false }
            if row.type == "Tab" { return true }
            let peers = rows.compactMap { peer -> Rect? in
                guard let other = peer.frame, other.maxX <= frame.x || frame.maxX <= other.x,
                      min(frame.maxY, other.maxY) > max(frame.y, other.y) else { return nil }
                return other
            }
            guard let left = peers.map(\.maxX).min(), let right = peers.map(\.x).max() else { return false }
            return left <= right
        }
    }

    public static func calculatorDisplayValue(screenText: String, bundleID: String?) -> Double? {
        let lower = screenText.lowercased()
        guard bundleID?.lowercased() == calculatorBundle || lower.contains(calculatorBundle)
            || lower.hasPrefix("app: calculator") || lower.hasPrefix("app: 计算器") else { return nil }
        let rows = parseScreenTextRows(in: screenText)
        let keypadTop = rows.filter { $0.type == "Key" || ($0.type == "Button" && Int($0.label) != nil) }
            .compactMap { $0.frame?.y }.min()
        let displayLabels = ["结果", "結果", "显示", "顯示", "result", "display", "calculator display"]
        var labeled: [Double] = []
        var bare: [Double] = []
        for row in rows {
            guard ["StaticText", "TextField", "TextView", "Display"].contains(row.type) else { continue }
            if let keypadTop, let center = row.center, center.y >= keypadTop { continue }
            let parts = row.label.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: " = ")
            let isDisplay = parts.count == 2 && displayLabels.contains(parts[0].lowercased())
            guard parts.count == 1 || isDisplay, let display = parts.last else { continue }
            var normalized = display
                .replacingOccurrences(of: ",", with: "")
                .replacingOccurrences(of: " ", with: "")
                .replacingOccurrences(of: "−", with: "-")
                .replacingOccurrences(of: "－", with: "-")
            if normalized.hasPrefix("=") {
                normalized.removeFirst()
            }
            if let val = Double(normalized), val.isFinite {
                if isDisplay {
                    labeled.append(val)
                } else {
                    bare.append(val)
                }
            }
        }
        let candidates = labeled.isEmpty ? bare : labeled
        return candidates.count == 1 ? candidates.first : nil
    }
}

/// Shared offline-testable sanitizer for local-only Fast Voice diagnostics.
/// Guarantees that refused/blocked/declined actions, payment/transfer labels (including short
/// payee names, Chinese numeral amounts, and colloquial transfers), secure/high-risk screens,
/// typed input, private messaging apps, and credentials are never persisted in local diagnostic logs.
public enum FastVoiceDiagnosticSanitizer {
    public struct SanitizedTurnDiagnostic: Equatable, Sendable {
        public let redacted: Bool
        public let sttFinalRaw: String
        public let sttPartials: [String]
        public let modelGoalSent: String?
        public let modelRemainingGoal: String?
    }

    private static let messagingBundles: Set<String> = Set(
        SensitivityRules().messagingApps.map { $0.lowercased() }
    )
    private static let sensitiveAppBundles: Set<String> = [
        "com.apple.passbook",
        "com.apple.passwords",
        "com.alipay.iphoneclient",
        "com.yourcompany.ppclient",
    ]
    private static let sensitiveAppTokens = [
        "bank", "wallet", "alipay", "paypal", "passbook", "passwords",
    ]
    private static let inputOrSecretTypes: Set<String> = [
        "SecureTextField", "TextField", "TextView", "SearchField",
    ]
    private static let secretPatterns = [
        #"(?i)\b(?:bearer\s+[A-Za-z0-9._~+/=-]{6,}|poki_[0-9a-f]{8,}(?:\.[A-Za-z0-9._~+/=-]{8,})?|(?:sk|rk|pk)-[A-Za-z0-9._*-]{4,}|AIza[A-Za-z0-9_-]{8,}|xox[baprs]-[A-Za-z0-9-]{6,}|gh[pousr]_[A-Za-z0-9_]{6,})"#,
        #"(?i)\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b"#,
        #"(?<!\d)(?:\+?\d[\d\s-]{7,}\d)(?!\d)"#,
    ]
    private static let currencyOrAmountPatterns = [
        #"[¥￥$€£]\s*[\d零〇一二两兩三四五六七八九十百千万萬亿億点點半壹贰貳叁肆伍陆陸柒捌玖拾佰仟]"#,
        #"[0-9]+(?:\.[0-9]+)?\s*(?:元(?!桥|年|旦|素|宇宙|音|数据|器件|件)|块|塊|块钱|塊錢|毛|角|美元|美金|港币|港元|人民币|人民幣)"#,
        #"[零〇一二两兩三四五六七八九十百千万萬亿億点點半壹贰貳叁肆伍陆陸柒捌玖拾佰仟]+\s*(?:元(?!桥|年|旦|素|宇宙|音|数据|器件|件)|块|塊|块钱|塊錢|毛|角|美元|美金|港币|港元|人民币|人民幣)"#,
        #"(?i)\b(?:rmb|cny|usd|hkd|eur|gbp)\s*[0-9]"#,
        #"(?i)\b[0-9]+(?:\.[0-9]+)?\s*(?:rmb|cny|usd|hkd|eur|gbp)\b"#,
    ]
    private static let colloquialTransferPatterns = [
        #"(?:给|給|向)[^\n，。！？,]{1,16}(?:转|轉|付|打钱|打錢|发红包|發紅包|发个红包|發個紅包)"#,
        #"(?:转|轉)(?:给|給|款|钱|錢)"#,
        #"(?:转|轉)\s*(?:[0-9]+|[零〇一二两兩三四五六七八九十百千万萬亿億壹贰貳叁肆伍陆陸柒捌玖拾佰仟]{1,12})"#,
    ]
    private static let sensitiveLabelCJK = [
        "支付", "付款", "转账", "轉帳", "轉賬", "汇款", "匯款", "打款", "收款",
        "结账", "結帳", "买单", "買單", "发红包", "發紅包", "付给", "付給", "转给", "轉給",
        "转钱", "轉錢", "付钱", "付錢", "交钱", "交錢",
        "下单", "下單", "结算", "結算", "购买", "購買", "充值", "提现", "提現",
        "密码", "密碼", "验证码", "驗證碼", "还原", "還原", "抹掉", "抹除", "恢复出厂", "恢復出廠",
    ]
    private static let sensitiveLabelLatin = [
        "pay", "payment", "pay now", "apple pay", "checkout", "check out",
        "place order", "submit order", "transfer", "send money", "confirm payment",
        "purchase", "buy", "buy now", "subscribe", "wire",
        "passcode", "password", "pin", "verification code",
        "erase", "factory reset", "reset all",
    ]

    public static func isRefusedOrStaleReason(_ reason: String) -> Bool {
        let lower = reason.lowercased()
        return lower.hasPrefix("blocked_")
            || lower == "declined"
            || lower == "approval_required"
            || lower == "target_changed"
            || lower == "app_changed"
    }

    public static func isSensitiveApp(_ bundleID: String?) -> Bool {
        guard let lower = bundleID?.lowercased(), !lower.isEmpty else { return false }
        if messagingBundles.contains(lower) || sensitiveAppBundles.contains(lower) {
            return true
        }
        return sensitiveAppTokens.contains { lower.contains($0) }
    }

    public static func containsCurrencyOrAmount(_ text: String) -> Bool {
        currencyOrAmountPatterns.contains { text.range(of: $0, options: .regularExpression) != nil }
    }

    public static func containsSensitivePaymentOrAuthText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if containsCurrencyOrAmount(trimmed) { return true }
        if colloquialTransferPatterns.contains(where: { trimmed.range(of: $0, options: .regularExpression) != nil }) {
            return true
        }
        if secretPatterns.contains(where: { trimmed.range(of: $0, options: .regularExpression) != nil }) {
            return true
        }
        let lower = trimmed.lowercased()
        if sensitiveLabelCJK.contains(where: { lower.contains($0.lowercased()) }) {
            return true
        }
        return sensitiveLabelLatin.contains(where: { matchesWholeLatinWord($0, in: lower) })
    }

    public static func isSensitiveTurnGoal(goal: String, remainingGoal: String?) -> Bool {
        containsSensitivePaymentOrAuthText(goal)
            || (remainingGoal.map(containsSensitivePaymentOrAuthText) ?? false)
    }

    public static func sanitizeTurnDiagnostic(
        sttFinalRaw: String,
        sttPartials: [String],
        modelGoalSent: String?,
        modelRemainingGoal: String?,
        forceRedact: Bool = false
    ) -> SanitizedTurnDiagnostic {
        let shouldRedact = forceRedact
            || containsSensitivePaymentOrAuthText(sttFinalRaw)
            || sttPartials.contains(where: containsSensitivePaymentOrAuthText)
            || (modelGoalSent.map(containsSensitivePaymentOrAuthText) ?? false)
            || (modelRemainingGoal.map(containsSensitivePaymentOrAuthText) ?? false)
        if shouldRedact {
            return SanitizedTurnDiagnostic(
                redacted: true,
                sttFinalRaw: "[redacted]",
                sttPartials: [],
                modelGoalSent: nil,
                modelRemainingGoal: nil
            )
        }
        return SanitizedTurnDiagnostic(
            redacted: false,
            sttFinalRaw: sttFinalRaw,
            sttPartials: sttPartials,
            modelGoalSent: modelGoalSent,
            modelRemainingGoal: modelRemainingGoal
        )
    }

    public static func sanitizeControlLabel(
        rawLabel: String?,
        controlType: String?,
        actionKind: String,
        appBundleID: String?,
        isPasscodeOrSecureScreen: Bool,
        isHighRiskScreen: Bool = false,
        isStaleDecisionScreen: Bool = false,
        reason: String = "none",
        forceRedact: Bool = false
    ) -> (label: String?, redactedReason: String?) {
        if forceRedact {
            return (nil, "turn_safety_refused")
        }
        if isRefusedOrStaleReason(reason) {
            return (nil, "refused_or_stale_action")
        }
        if actionKind == "type" {
            return (nil, "user_input")
        }
        if isPasscodeOrSecureScreen {
            return (nil, "passcode_or_secure_screen")
        }
        if isHighRiskScreen {
            return (nil, "high_risk_screen")
        }
        if isStaleDecisionScreen {
            return (nil, "stale_decision_screen")
        }
        if let controlType, inputOrSecretTypes.contains(controlType) {
            return (nil, "input_or_secret_field")
        }
        if isSensitiveApp(appBundleID) {
            return (nil, "sensitive_app")
        }
        guard let rawLabel else {
            return (nil, nil)
        }
        let trimmed = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (nil, nil) }
        if trimmed.contains(where: \.isNewline) || trimmed.count > 36 {
            return (nil, "long_or_multiline_text")
        }
        if containsCurrencyOrAmount(trimmed) {
            return (nil, "payment_or_amount_text")
        }
        if containsSensitivePaymentOrAuthText(trimmed) {
            return (nil, "sensitive_action_label")
        }
        return (trimmed, nil)
    }

    /// Formats a completed Fast Voice action line with its safe, redacted control label (e.g.
    /// `tap 22 ("加")`) so follow-up rounds know which keys or buttons were already tapped without
    /// ever leaking private, secure, high-risk, typed, or payment labels.
    public static func formatCompletedAction(
        raw: String,
        action: JSON,
        decisionScreenText: String,
        appBundleID: String?,
        isSensitiveTurnGoal: Bool = false
    ) -> String {
        guard !isSensitiveTurnGoal else { return raw }
        guard let ref = action["tap"]?.int ?? action["tap"]?["ref"]?.int else { return raw }
        let rows = FastVoiceSafetyGuard.parseScreenTextRows(in: decisionScreenText)
        guard let row = rows.first(where: { $0.ref == ref }) else { return raw }
        let isPasscodeOrSecure = rows.contains(where: \.isSecure)
        let isHighRisk = isPasscodeOrSecure
            || FastVoiceSafetyGuard.hasHighRiskPage(screenText: decisionScreenText, bundleID: appBundleID)
        let sanitized = sanitizeControlLabel(
            rawLabel: row.label,
            controlType: row.type,
            actionKind: "tap",
            appBundleID: appBundleID,
            isPasscodeOrSecureScreen: isPasscodeOrSecure,
            isHighRiskScreen: isHighRisk,
            isStaleDecisionScreen: false,
            reason: "none",
            forceRedact: false
        )
        guard let safeLabel = sanitized.label, !safeLabel.isEmpty else { return raw }
        return "\(raw) (\"\(safeLabel)\")"
    }

    private static func matchesWholeLatinWord(_ phrase: String, in lowered: String) -> Bool {
        let needle = phrase.lowercased()
        guard !needle.isEmpty else { return false }
        let isBoundary: (Character?) -> Bool = { c in c.map { !$0.isLetter && !$0.isNumber } ?? true }
        var search = lowered.startIndex..<lowered.endIndex
        while let range = lowered.range(of: needle, range: search) {
            let before = range.lowerBound == lowered.startIndex ? nil : lowered[lowered.index(before: range.lowerBound)]
            let after = range.upperBound == lowered.endIndex ? nil : lowered[range.upperBound]
            if isBoundary(before) && isBoundary(after) {
                return true
            }
            search = range.upperBound..<lowered.endIndex
        }
        return false
    }
}
