import Foundation
import XCTest
@testable import PokiCore

final class FastVoiceReplayRegressionTests: XCTestCase {
    private static func firstRef(in screenText: String, matching predicate: (String) -> Bool) -> Int? {
        for rawLine in screenText.split(separator: "\n") {
            let line = String(rawLine)
            guard !line.hasPrefix("gone since the last read:"), predicate(line) else { continue }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let stripped = (trimmed.hasPrefix("+") || trimmed.hasPrefix("~")) ? String(trimmed.dropFirst()) : trimmed
            let digits = stripped.prefix(while: \.isNumber)
            if let ref = Int(digits), ref > 0 { return ref }
        }
        return nil
    }

    func testCalculatorOnlyUsesMainDisplayAsContinuationStart() {
        func initial(_ rows: String) -> Double? {
            FastVoiceSafetyGuard.calculatorDisplayValue(screenText: rows, bundleID: "com.apple.calculator")
        }
        let history = """
         4 StaticText "历史记录 = 48" [12,90,140,30]
         5 StaticText "5×8 = 40" [12,130,140,30]
        """
        XCTAssertNil(initial(history))
        XCTAssertNil(initial(" 1 Key \"1\" [16,631,87,86]\n 2 StaticText \"48\" [237,680,100,45]"))
        XCTAssertEqual(initial(" 3 StaticText \"25\" [240,250,140,60]\n" + history), 25)
        XCTAssertEqual(initial(" 3 StaticText \"结果 = 25\" [240,250,140,60]\n 4 StaticText \"48\" [12,90,60,30]"), 25)
        XCTAssertNil(initial(" 3 StaticText \"25\" [240,250,140,60]\n 4 StaticText \"48\" [240,320,140,60]"))
    }

    func testBottomTabsParseBadgesAndExcludeDialogButtons() {
        func tabs(_ labels: [String]) -> [Int] {
            let rows = labels.enumerated().map { index, label in
                " \(index + 1) Button \"\(label)\" [\(index * 134),808,130,48]"
            }
            return FastVoiceSafetyGuard.bottomTabs(in: "screen: 402x874 pt\n" + rows.joined(separator: "\n")).map(\.ref)
        }
        XCTAssertEqual(tabs(["取消", "确定", "关闭"]), [])
        XCTAssertEqual(tabs(["首页", "确认付款", "我"]), [])
        XCTAssertEqual(tabs(["首页", "消息 = 12", "我"]), [1, 2, 3])
    }

    func testDiagnosticRedactionDistinguishesDeclinedAndCompoundActions() {
        func redacted(_ label: String) -> Bool {
            FastVoiceSafetyGuard.hasHighRiskPage(
                screenText: "app: Shop (com.example.shop)\n 1 Button \"\(label)\" [10,300,90,44]",
                bundleID: "com.example.shop"
            )
        }
        for label in ["暂不登录", "暂不授权", "取消登录", "跳過授權", "取消支付", "稍后登录", "Skip login"] {
            XCTAssertFalse(redacted(label), label)
        }
        for label in ["登录", "授权登录", "确认付款", "稍后付款", "暂不登录并确认支付", "跳过授权并付款", "Sign in"] {
            XCTAssertTrue(redacted(label), label)
        }
    }

    func testSingleLineParserAcceptsCommonUnambiguousTapVariantsAndRejectsUnquotedDone() {
        var parser = SingleLineActionParser()
        let lines = parser.feed(
            """
            tap (281, 812)
            tap [281,812]
            tap 281, 812
            tap ref 19
            tap "消息"
            done 已打开消息
            done? not yet
            done "已打开消息"
            """ + "\n"
        )
        XCTAssertEqual(lines.count, 8, "Expected 8 parsed lines, got: \(lines)")
        guard lines.count == 8 else { return }

        if case .action(_, let a0, nil) = lines[0] {
            XCTAssertEqual(a0["tap"]?.array?.compactMap(\.double), [281, 812])
        } else { XCTFail("Expected paren coords tap, got \(lines[0])") }

        if case .action(_, let a1, nil) = lines[1] {
            XCTAssertEqual(a1["tap"]?.array?.compactMap(\.double), [281, 812])
        } else { XCTFail("Expected bracket coords tap, got \(lines[1])") }

        if case .action(_, let a2, nil) = lines[2] {
            XCTAssertEqual(a2["tap"]?.array?.compactMap(\.double), [281, 812])
        } else { XCTFail("Expected comma coords tap, got \(lines[2])") }

        if case .action(_, let a3, nil) = lines[3] {
            XCTAssertEqual(a3["tap"]?.int, 19)
        } else { XCTFail("Expected ref 19 tap, got \(lines[3])") }

        if case .action(_, let a4, let desc4) = lines[4] {
            XCTAssertEqual(a4["tap"]?.string, "@")
            XCTAssertEqual(desc4, "消息")
        } else { XCTFail("Expected quoted label tap, got \(lines[4])") }

        // Unquoted `done` prose must be rejected to prevent premature false completion.
        if case .rejected = lines[5] {
            // expected
        } else { XCTFail("Unquoted done text must be rejected, got \(lines[5])") }

        if case .rejected = lines[6] {
            // expected
        } else { XCTFail("Question-like done prose must be rejected, got \(lines[6])") }

        if case .done(_, let summary) = lines[7] {
            XCTAssertEqual(summary, "已打开消息")
        } else { XCTFail("Quoted done summary must be accepted, got \(lines[7])") }
    }

    func testDenseFeedPreservesCustomStaticTextBottomBarTabsPastLineLimit() async throws {
        let wda = FakeWDA()
        var children: [JSON] = []
        for idx in 0..<135 {
            children.append([
                "type": "XCUIElementTypeStaticText",
                "label": .string("CARD_\(idx)"),
                "isEnabled": true,
                "rect": ["x": .number(idx % 2 == 0 ? 8 : 204), "y": .number(112 + Double((idx / 2) % 9) * 66), "width": 188, "height": 48],
                "children": [],
            ])
        }
        // Full-width bottom container plus custom StaticText tabs (not standard Button/Tab).
        children.append([
            "type": "XCUIElementTypeOther",
            "label": "bottom_bar_bg",
            "isEnabled": true,
            "rect": ["x": 0, "y": 808, "width": 402, "height": 66],
            "children": [],
        ])
        for (label, x) in [("首页", 0.0), ("市集", 80.0), ("消息", 241.0), ("我", 322.0)] {
            children.append([
                "type": "XCUIElementTypeStaticText",
                "label": .string(label),
                "isEnabled": true,
                "rect": ["x": .number(x), "y": 800, "width": 80, "height": 28],
                "children": [],
            ])
        }
        let tree: JSON = [
            "type": "XCUIElementTypeApplication",
            "label": "小红书",
            "rect": ["x": 0, "y": 0, "width": 402, "height": 874],
            "children": .array(children),
        ]
        wda.set("GET /wda/screen") { _ in (200, ["value": ["screenSize": ["width": 402, "height": 874]]]) }
        wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": "com.xingin.discover", "name": "小红书"]]) }
        wda.set("GET /source") { _ in (200, ["value": tree]) }

        let host = FakeHost()
        host.state.value = .automationReady(revision: 41)
        let config = CoreConfig(approvalWait: 0, toolDeadline: 6, actionCap: 3, readTimeout: 1, busyWait: 0.2, treeFormat: "json", humanize: false)
        let core = PokiCore(config: config, host: host, transport: wda)

        let look = await core.fastVoiceTool("look", arguments: #"{"light":false,"full":false,"picture":false}"#)
        XCTAssertFalse(look.isError, look.text)
        XCTAssertNotNil(
            Self.firstRef(in: look.text) { $0.contains("StaticText \"消息\"") },
            "Fast Voice must preserve custom StaticText bottom-bar tab '消息' past lineLimit=120:\n\(look.text)"
        )
        XCTAssertNil(
            Self.firstRef(in: look.text) { $0.contains("Other \"bottom_bar_bg\"") },
            "Full-width bottom container must not be appended as a tappable bottom-bar shortcut"
        )
    }

    func testBottomSafeAreaTouchPointClampsExtendingTabFrameAboveHomeIndicatorWithoutHardcoding() async throws {
        let wda = FakeWDA()
        let tappedPoints = LockedBox<[(x: Double, y: Double)]>([])
        let tree: JSON = [
            "type": "XCUIElementTypeApplication",
            "label": "小红书",
            "rect": ["x": 0, "y": 0, "width": 402, "height": 874],
            "children": [
                [
                    "type": "XCUIElementTypeButton",
                    "label": "消息",
                    "isEnabled": true,
                    "rect": ["x": 241, "y": 791, "width": 81, "height": 83],
                    "children": [],
                ],
                [
                    "type": "XCUIElementTypeButton",
                    "label": "我",
                    "isEnabled": true,
                    "rect": ["x": 322, "y": 808, "width": 80, "height": 66],
                    "children": [],
                ],
            ],
        ]
        wda.set("GET /wda/screen") { _ in (200, ["value": ["screenSize": ["width": 402, "height": 874]]]) }
        wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": "com.xingin.discover", "name": "小红书"]]) }
        wda.set("GET /source") { _ in (200, ["value": tree]) }
        wda.set("POST /wda/tap") { body in
            if let x = body?["x"]?.double, let y = body?["y"]?.double {
                tappedPoints.update { $0.append((x, y)) }
            }
            return (200, ["value": .null])
        }

        let host = FakeHost()
        host.state.value = .automationReady(revision: 51)
        var config = CoreConfig(approvalWait: 0, toolDeadline: 6, actionCap: 3, readTimeout: 1, busyWait: 0.2, treeFormat: "json", humanize: false)
        config.topSafeArea = { TopSafeAreaGeometry(topInset: 62, hasDynamicIsland: true, bottomInset: 34) }
        let core = PokiCore(config: config, host: host, transport: wda)

        let look = await core.fastVoiceTool("look", arguments: #"{"light":false,"full":false,"picture":false}"#)
        XCTAssertFalse(look.isError, look.text)
        let msgRef = try XCTUnwrap(Self.firstRef(in: look.text) { $0.contains("Button \"消息\"") }, look.text)
        let meRef = try XCTUnwrap(Self.firstRef(in: look.text) { $0.contains("Button \"我\"") }, look.text)

        let tapMsg = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":\#(msgRef)}],"light":false,"picture":false}"#)
        XCTAssertFalse(tapMsg.isError, tapMsg.text)
        let tapMe = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":\#(meRef)}],"light":false,"picture":false}"#)
        XCTAssertFalse(tapMe.isError, tapMe.text)

        let points = tappedPoints.value
        XCTAssertEqual(points.count, 2)
        if points.count == 2 {
            // [241, 791, 81, 83] clipped above y=840 -> [241, 791, 81, 49] -> center (281.5, 815.5) instead of 832.5.
            XCTAssertEqual(points[0].x, 281.5, accuracy: 0.5)
            XCTAssertEqual(points[0].y, 815.5, accuracy: 0.5)
            // [322, 808, 80, 66] clipped above y=840 -> [322, 808, 80, 32] -> center (362.0, 824.0) instead of 841.0.
            XCTAssertEqual(points[1].x, 362.0, accuracy: 0.5)
            XCTAssertEqual(points[1].y, 824.0, accuracy: 0.5)
        }

        // Ordinary mode MUST remain completely isolated from Fast Voice bottom safe-area clamping:
        // tapping `Button "我" [322, 808, 80, 66]` in ordinary mode keeps its geometric center (362, 841).
        tappedPoints.value = []
        let ordinaryLook = await core.call("look", ["picture": false], session: "ordinary-safe-area-isolation")
        XCTAssertFalse(ordinaryLook.isError, ordinaryLook.text)
        let ordinaryMeRef = try XCTUnwrap(Self.firstRef(in: ordinaryLook.text) { $0.contains("Button \"我\"") }, ordinaryLook.text)
        let ordinaryTap = await core.call("do", ["actions": [["tap": .number(Double(ordinaryMeRef))]], "picture": false], session: "ordinary-safe-area-isolation")
        XCTAssertFalse(ordinaryTap.isError, ordinaryTap.text)
        XCTAssertEqual(tappedPoints.value.count, 1)
        if let pt = tappedPoints.value.first {
            XCTAssertEqual(pt.x, 362.0, accuracy: 0.5)
            XCTAssertEqual(pt.y, 841.0, accuracy: 0.5, "Ordinary mode tap must NOT drift from y=841 to y=824")
        }
    }

    func testSafeAreaFallbackBoundariesPreventDeadZoneRegressionAndLandscapeFalsePositives() {
        // 1. Covered upper safe region must NOT fall back into the bottom Home Indicator dead zone (y > 840).
        let target = Element(
            type: "Button",
            label: "消息",
            value: nil,
            identifier: nil,
            frame: Rect(x: 241, y: 808, width: 81, height: 66),
            depth: 2,
            node: 2,
            end: 2
        )
        let upperCover = Element(
            type: "Other",
            label: "toast",
            value: nil,
            identifier: nil,
            frame: Rect(x: 230, y: 800, width: 100, height: 42),
            depth: 2,
            node: 3,
            end: 3
        )
        let layout = Layout(all: [target, upperCover], screen: ScreenSize(width: 402, height: 874), bottomSafeInset: 34)
        let hit = layout.touchPoint(target)
        XCTAssertNotNil(hit)
        if let hit {
            XCTAssertLessThanOrEqual(hit.point.y, 840.0, "Fallback must never land inside bottom Home Indicator zone (y > 840)")
        }

        // 2. Non-finite insets and landscape screens must safely fall back without invalid geometry.
        let nanGeo = TopSafeAreaGeometry(topInset: .nan, hasDynamicIsland: false, bottomInset: .infinity)
        XCTAssertEqual(nanGeo.topInset, 0)
        XCTAssertEqual(nanGeo.bottomInset, 0)
        XCTAssertNil(nanGeo.bottomSafeLimit(on: ScreenSize(width: 402, height: 874)))

        let geo = TopSafeAreaGeometry(topInset: 0, hasDynamicIsland: false, bottomInset: 34)
        XCTAssertNil(geo.bottomSafeLimit(on: ScreenSize(width: 874, height: 402)))
    }

    func testHomeIndicatorOnlyFrameHasNoFastVoiceTouchPoint() {
        let frame = Rect(x: 221, y: 845, width: 90, height: 28)
        let tab = Element(type: "Button", label: "消息", value: nil, identifier: nil, frame: frame, depth: 2)
        let size = ScreenSize(width: 402, height: 874)
        XCTAssertNil(Layout(all: [tab], screen: size, bottomSafeInset: 34).touchPoint(tab))
        XCTAssertNotNil(Layout(all: [tab], screen: size).touchPoint(tab))
    }

    func testBottomSafeAreaClampsShallowAboveSafeZoneControlsAndPreservesOrdinaryMode() {
        let screen = ScreenSize(width: 402, height: 874)
        // Visible bar button y=826..874 exposes 14 pt above safeBottomY=840 (874 - 34).
        let shallow14ptButton = Element(
            type: "Button",
            label: "消息",
            value: nil,
            identifier: nil,
            frame: Rect(x: 241, y: 826, width: 81, height: 48),
            depth: 2,
            node: 2,
            end: 2
        )
        let fastLayout14 = Layout(all: [shallow14ptButton], screen: screen, bottomSafeInset: 34)
        let fastHit14 = fastLayout14.touchPoint(shallow14ptButton)
        XCTAssertNotNil(fastHit14)
        if let fastHit14 {
            XCTAssertLessThan(fastHit14.point.y, 840.0, "Fast Voice touchPoint must stay above safeBottomY=840 instead of falling back to dead zone y=850")
            XCTAssertEqual(fastHit14.point.y, 833.0, accuracy: 0.5)
        }

        // Minimum valid 2 pt exposure above safeBottomY (y=838..874) must also stay strictly above y=840.
        let minimal2ptButton = Element(
            type: "Button",
            label: "我",
            value: nil,
            identifier: nil,
            frame: Rect(x: 322, y: 838, width: 80, height: 36),
            depth: 2,
            node: 3,
            end: 3
        )
        let fastLayout2 = Layout(all: [minimal2ptButton], screen: screen, bottomSafeInset: 34)
        let fastHit2 = fastLayout2.touchPoint(minimal2ptButton)
        XCTAssertNotNil(fastHit2)
        if let fastHit2 {
            XCTAssertLessThan(fastHit2.point.y, 840.0, "Fast Voice touchPoint with 2 pt above safeBottomY must stay above y=840")
            XCTAssertEqual(fastHit2.point.y, 839.0, accuracy: 0.5)
        }

        // Ordinary mode (bottomSafeInset == 0) must keep zero drift at geometric center y=850.
        let ordinaryLayout = Layout(all: [shallow14ptButton], screen: screen, bottomSafeInset: 0)
        let ordinaryHit = ordinaryLayout.touchPoint(shallow14ptButton)
        XCTAssertNotNil(ordinaryHit)
        if let ordinaryHit {
            XCTAssertEqual(ordinaryHit.point.y, 850.0, accuracy: 0.5, "Ordinary mode must keep geometric center y=850 without drift")
        }
    }

    func testCompletedActionFormatterAnnotatesSafeCalculatorKeysAndRedactsSensitiveLabels() {
        let calcScreen = """
        app: Calculator (com.apple.calculator)   read: 2026-12-17T04:26:52Z (10 ms)   screen: 402x874 pt
        elements (4):
         19 Key "1" [16,631,87,86]
         21 Key "3" [205,631,87,86]
         22 Key "加" [300,631,87,86]
         26 Key "等于" [300,726,87,86]
        """
        XCTAssertEqual(
            FastVoiceDiagnosticSanitizer.formatCompletedAction(
                raw: "tap 22",
                action: ["tap": .number(22)],
                decisionScreenText: calcScreen,
                appBundleID: "com.apple.calculator"
            ),
            "tap 22 (\"加\")"
        )
        XCTAssertEqual(
            FastVoiceDiagnosticSanitizer.formatCompletedAction(
                raw: "tap 19",
                action: ["tap": .number(19)],
                decisionScreenText: calcScreen,
                appBundleID: "com.apple.calculator"
            ),
            "tap 19 (\"1\")"
        )

        // Private messaging apps and sensitive payment/passcode controls must never leak labels.
        let wechatScreen = """
        app: 微信 (com.tencent.xin)   read: 2026-12-17T04:26:52Z (10 ms)   screen: 402x874 pt
        elements (1):
         5 Button "Alice" [16,120,300,44]
        """
        XCTAssertEqual(
            FastVoiceDiagnosticSanitizer.formatCompletedAction(
                raw: "tap 5",
                action: ["tap": .number(5)],
                decisionScreenText: wechatScreen,
                appBundleID: "com.tencent.xin"
            ),
            "tap 5"
        )
        let payScreen = """
        app: Shop (com.example.shop)   read: 2026-12-17T04:26:52Z (10 ms)   screen: 402x874 pt
        elements (1):
         8 Button "确认支付 ¥19.9" [20,760,360,48]
        """
        XCTAssertEqual(
            FastVoiceDiagnosticSanitizer.formatCompletedAction(
                raw: "tap 8",
                action: ["tap": .number(8)],
                decisionScreenText: payScreen,
                appBundleID: "com.example.shop"
            ),
            "tap 8"
        )
    }
}
