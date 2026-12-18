import Foundation
import XCTest
@testable import PokiCore

/// Offline PokiCore native execution replay tests built from sanitized iPhone 16 Pro MCP `list_elements`
/// projections (`calculator.json`, `wechat-initial.json`, `wechat-text.json`, `wechat-keyboard.json`).
/// Note: `list_elements` is a flattened visible-element projection; container nesting depth is mocked
/// conservatively rather than inferred as the full native AX hierarchy.
final class FastVoiceOfflineReplayTests: XCTestCase {
    private struct CapturedControl: Decodable {
        struct CapturedFrame: Decodable {
            let x: Double
            let y: Double
            let width: Double
            let height: Double
        }
        let role: String
        let frame: CapturedFrame
        let enabled: Bool
        let label: String?
        let value: String?
        let identifier: String?
        let ref: String
        let focused: Bool?
    }

    private final class RecordingJPEGHost: CoreHost, @unchecked Sendable {
        let state = LockedBox<RunnerState>(.running)
        let jpegCalls = LockedBox<[(width: Int, quality: Double)]>([])
        let jpegPairCalls = LockedBox<[(width: Int, quality: Double, thumbWidth: Int, thumbQuality: Double)]>([])

        func unlockForLocalTask(timeout: Double) async -> AutoUnlockOutcome { .skipped }
        func warmUp() {}
        func externalTaskReturning(session: String) async {}
        func externalTaskFinished(session: String) async {}
        let recognitions = LockedBox(0)
        let ocr = LockedBox<(@Sendable (Data) async -> [RecognizedText]?)?>(nil)
        func recognizeText(inPNG png: Data) async -> [RecognizedText]? {
            recognitions.update { $0 += 1 }
            return await ocr.value?(png)
        }
        func signingKey() throws -> RelayKey { FakeKey() }
        func accessHashes() -> [String] { ["abc123"] }
        func jpeg(fromPNG png: Data, width: Int, quality: Double) throws -> Data {
            jpegCalls.update { $0.append((width, quality)) }
            return Data("jpeg:\(width):\(quality):\(png.count)".utf8)
        }
        func jpegPair(fromPNG png: Data, width: Int, quality: Double, thumbnailWidth: Int, thumbnailQuality: Double) throws -> EncodedPicturePair {
            jpegPairCalls.update { $0.append((width, quality, thumbnailWidth, thumbnailQuality)) }
            return EncodedPicturePair(
                jpeg: Data("pair:\(width):\(quality):\(png.count)".utf8),
                thumbnail: Data("thumb:\(thumbnailWidth):\(thumbnailQuality)".utf8)
            )
        }
        var currentRunner: RunnerState { state.value }
        func runnerState() -> RunnerState { state.value }
        func restartRunner() {}
        func screenshotWithoutRunner() async -> Data? { nil }
    }

    // Sanitized 16 Pro Calculator 20 keypad controls (`calculator.json`).
    private static let calculatorCaptureJSON = #"""
    [{"role":"Key","frame":{"height":86.33333333333331,"width":86.66666666666666,"x":16,"y":348},"enabled":true,"label":"删除","value":null,"identifier":null,"ref":"e6"},
     {"role":"Key","frame":{"height":86.33333333333331,"width":86.66666666666666,"x":110.66666666666666,"y":348},"enabled":true,"label":"全部清除","value":null,"identifier":null,"ref":"e7"},
     {"role":"Key","frame":{"height":86.33333333333331,"width":86.66666666666663,"x":205,"y":348},"enabled":true,"label":"百分比","value":null,"identifier":null,"ref":"e8"},
     {"role":"Key","frame":{"height":86.33333333333331,"width":86.66666666666663,"x":299.66666666666663,"y":348},"enabled":true,"label":"除","value":null,"identifier":null,"ref":"e9"},
     {"role":"Key","frame":{"height":86.33333333333331,"width":86.66666666666666,"x":16,"y":442.3333333333333},"enabled":true,"label":"7","value":null,"identifier":null,"ref":"e10"},
     {"role":"Key","frame":{"height":86.33333333333331,"width":86.66666666666666,"x":110.66666666666666,"y":442.3333333333333},"enabled":true,"label":"8","value":null,"identifier":null,"ref":"e11"},
     {"role":"Key","frame":{"height":86.33333333333331,"width":86.66666666666663,"x":205,"y":442.3333333333333},"enabled":true,"label":"9","value":null,"identifier":null,"ref":"e12"},
     {"role":"Key","frame":{"height":86.33333333333331,"width":86.66666666666663,"x":299.66666666666663,"y":442.3333333333333},"enabled":true,"label":"乘","value":null,"identifier":null,"ref":"e13"},
     {"role":"Key","frame":{"height":86.33333333333337,"width":86.66666666666666,"x":16,"y":536.6666666666666},"enabled":true,"label":"4","value":null,"identifier":null,"ref":"e14"},
     {"role":"Key","frame":{"height":86.33333333333337,"width":86.66666666666666,"x":110.66666666666666,"y":536.6666666666666},"enabled":true,"label":"5","value":null,"identifier":null,"ref":"e15"},
     {"role":"Key","frame":{"height":86.33333333333337,"width":86.66666666666663,"x":205,"y":536.6666666666666},"enabled":true,"label":"6","value":null,"identifier":null,"ref":"e16"},
     {"role":"Key","frame":{"height":86.33333333333337,"width":86.66666666666663,"x":299.66666666666663,"y":536.6666666666666},"enabled":true,"label":"减","value":null,"identifier":null,"ref":"e17"},
     {"role":"Key","frame":{"height":86.33333333333326,"width":86.66666666666666,"x":16,"y":631.3333333333333},"enabled":true,"label":"1","value":null,"identifier":null,"ref":"e18"},
     {"role":"Key","frame":{"height":86.33333333333326,"width":86.66666666666666,"x":110.66666666666666,"y":631.3333333333333},"enabled":true,"label":"2","value":null,"identifier":null,"ref":"e19"},
     {"role":"Key","frame":{"height":86.33333333333326,"width":86.66666666666663,"x":205,"y":631.3333333333333},"enabled":true,"label":"3","value":null,"identifier":null,"ref":"e20"},
     {"role":"Key","frame":{"height":86.33333333333326,"width":86.66666666666663,"x":299.66666666666663,"y":631.3333333333333},"enabled":true,"label":"加","value":null,"identifier":null,"ref":"e21"},
     {"role":"Key","frame":{"height":86.33333333333337,"width":86.66666666666666,"x":16,"y":725.6666666666666},"enabled":true,"label":"更改正负号","value":null,"identifier":null,"ref":"e22"},
     {"role":"Key","frame":{"height":86.33333333333337,"width":86.66666666666666,"x":110.66666666666666,"y":725.6666666666666},"enabled":true,"label":"0","value":null,"identifier":null,"ref":"e23"},
     {"role":"Key","frame":{"height":86.33333333333337,"width":86.66666666666663,"x":205,"y":725.6666666666666},"enabled":true,"label":"点","value":null,"identifier":null,"ref":"e24"},
     {"role":"Key","frame":{"height":86.33333333333337,"width":86.66666666666663,"x":299.66666666666663,"y":725.6666666666666},"enabled":true,"label":"等于","value":null,"identifier":null,"ref":"e25"}]
    """#

    // Sanitized 16 Pro WeChat File Transfer Assistant voice-mode bottom bar (`wechat-initial.json`).
    private static let wechatInitialCaptureJSON = #"""
    [{"role":"Button","frame":{"height":36,"width":32,"x":8,"y":792},"enabled":true,"label":"文本","value":null,"identifier":null,"ref":"e37"},
     {"role":"Button","frame":{"height":40,"width":266,"x":48,"y":792},"enabled":true,"label":"按住 说话","value":null,"identifier":null,"ref":"e38"},
     {"role":"Button","frame":{"height":32,"width":32,"x":322,"y":796},"enabled":true,"label":"表情","value":null,"identifier":null,"ref":"e39"},
     {"role":"Button","frame":{"height":32,"width":32,"x":362,"y":796},"enabled":true,"label":"更多","value":null,"identifier":null,"ref":"e40"}]
    """#

    // Sanitized 16 Pro WeChat File Transfer Assistant text-mode bottom bar (`wechat-text.json`).
    private static let wechatTextCaptureJSON = #"""
    [{"role":"Button","frame":{"height":36,"width":32,"x":8,"y":792},"enabled":true,"label":"语音","value":null,"identifier":null,"ref":"e77"},
     {"role":"TextField","frame":{"height":30,"width":257,"x":54,"y":797},"enabled":true,"label":"","value":null,"identifier":null,"ref":"e78"},
     {"role":"Button","frame":{"height":32,"width":32,"x":322,"y":796},"enabled":true,"label":"表情","value":null,"identifier":null,"ref":"e79"},
     {"role":"Button","frame":{"height":32,"width":32,"x":362,"y":796},"enabled":true,"label":"更多","value":null,"identifier":null,"ref":"e80"}]
    """#

    // Sanitized 16 Pro WeChat File Transfer Assistant keyboard-up capture (`wechat-keyboard.json`).
    private static let wechatKeyboardCaptureJSON = #"""
    [{"role":"Button","frame":{"height":36,"width":32,"x":8,"y":525},"enabled":true,"ref":"e49","focused":false,"label":"语音"},
     {"role":"TextField","frame":{"height":30,"width":257,"x":54,"y":530},"enabled":true,"ref":"e50","focused":true,"label":""},
     {"role":"Button","frame":{"height":32,"width":32,"x":322,"y":529},"enabled":true,"ref":"e52","focused":false,"label":"表情"},
     {"role":"Button","frame":{"height":32,"width":32,"x":362,"y":529},"enabled":true,"ref":"e53","focused":false,"label":"更多"},
     {"role":"Key","frame":{"height":54,"width":39.333333333333336,"x":4.666666666666657,"y":597},"enabled":true,"ref":"e54","focused":false,"label":""},
     {"role":"Key","frame":{"height":54,"width":39.66666666666666,"x":44,"y":597},"enabled":true,"ref":"e55","focused":false,"label":""},
     {"role":"Key","frame":{"height":54,"width":39.33333333333334,"x":83.66666666666666,"y":597},"enabled":true,"ref":"e56","focused":false,"label":""},
     {"role":"Key","frame":{"height":54,"width":39.66666666666667,"x":122.99999999999999,"y":597},"enabled":true,"ref":"e57","focused":false,"label":""},
     {"role":"Key","frame":{"height":54,"width":39.33333333333334,"x":162.66666666666666,"y":597},"enabled":true,"ref":"e58","focused":false,"label":""},
     {"role":"Key","frame":{"height":54,"width":39.66666666666666,"x":202,"y":597},"enabled":true,"ref":"e59","focused":false,"label":""},
     {"role":"Key","frame":{"height":54,"width":39.333333333333314,"x":241.66666666666669,"y":597},"enabled":true,"ref":"e60","focused":false,"label":""},
     {"role":"Key","frame":{"height":54,"width":39.666666666666686,"x":281,"y":597},"enabled":true,"ref":"e61","focused":false,"label":""},
     {"role":"Key","frame":{"height":54,"width":39.333333333333314,"x":320.66666666666663,"y":597},"enabled":true,"ref":"e62","focused":false,"label":""},
     {"role":"Key","frame":{"height":54,"width":39.666666666666686,"x":360,"y":597},"enabled":true,"ref":"e63","focused":false,"label":""},
     {"role":"Key","frame":{"height":54,"width":39.33333333333334,"x":24.333333333333318,"y":651},"enabled":true,"ref":"e64","focused":false,"label":""},
     {"role":"Key","frame":{"height":54,"width":39.66666666666666,"x":63.66666666666666,"y":651},"enabled":true,"ref":"e65","focused":false,"label":""},
     {"role":"Key","frame":{"height":54,"width":39.33333333333334,"x":103.33333333333331,"y":651},"enabled":true,"ref":"e66","focused":false,"label":""},
     {"role":"Key","frame":{"height":54,"width":39.66666666666666,"x":142.66666666666666,"y":651},"enabled":true,"ref":"e67","focused":false,"label":""},
     {"role":"Key","frame":{"height":54,"width":39.33333333333334,"x":182.33333333333334,"y":651},"enabled":true,"ref":"e68","focused":false,"label":""},
     {"role":"Key","frame":{"height":54,"width":39.66666666666666,"x":221.66666666666666,"y":651},"enabled":true,"ref":"e69","focused":false,"label":""},
     {"role":"Key","frame":{"height":54,"width":39.333333333333314,"x":261.33333333333326,"y":651},"enabled":true,"ref":"e70","focused":false,"label":""},
     {"role":"Key","frame":{"height":54,"width":39.666666666666686,"x":300.66666666666663,"y":651},"enabled":true,"ref":"e71","focused":false,"label":""},
     {"role":"Key","frame":{"height":54,"width":39.333333333333314,"x":340.33333333333326,"y":651},"enabled":true,"ref":"e72","focused":false,"label":""},
     {"role":"Key","frame":{"height":54,"width":51.333333333333336,"x":4.666666666666657,"y":705},"enabled":true,"ref":"e73","focused":false,"label":""},
     {"role":"Key","frame":{"height":54,"width":39.66666666666666,"x":63.66666666666666,"y":705},"enabled":true,"ref":"e74","focused":false,"label":""},
     {"role":"Key","frame":{"height":54,"width":39.33333333333334,"x":103.33333333333331,"y":705},"enabled":true,"ref":"e75","focused":false,"label":""},
     {"role":"Key","frame":{"height":54,"width":39.66666666666666,"x":142.66666666666666,"y":705},"enabled":true,"ref":"e76","focused":false,"label":""},
     {"role":"Key","frame":{"height":54,"width":39.33333333333334,"x":182.33333333333334,"y":705},"enabled":true,"ref":"e77","focused":false,"label":""},
     {"role":"Key","frame":{"height":54,"width":39.66666666666666,"x":221.66666666666666,"y":705},"enabled":true,"ref":"e78","focused":false,"label":""},
     {"role":"Key","frame":{"height":54,"width":39.333333333333314,"x":261.33333333333326,"y":705},"enabled":true,"ref":"e79","focused":false,"label":""},
     {"role":"Key","frame":{"height":54,"width":39.666666666666686,"x":300.66666666666663,"y":705},"enabled":true,"ref":"e80","focused":false,"label":""},
     {"role":"Key","frame":{"height":54,"width":51.666666666666686,"x":348,"y":705},"enabled":true,"ref":"e81","focused":false,"label":""},
     {"role":"Key","frame":{"height":54,"width":98.66666666666667,"x":4.666666666666657,"y":759},"enabled":true,"ref":"e82","focused":false,"label":""},
     {"role":"Key","frame":{"height":54,"width":197.33333333333331,"x":103.3333333333333,"y":759},"enabled":true,"ref":"e83","focused":false,"label":""},
     {"role":"Key","frame":{"height":54,"width":99,"x":300.66666666666663,"y":759},"enabled":false,"ref":"e84","focused":false,"label":""},
     {"role":"Key","frame":{"height":68.73516393505099,"width":68.0852958475086,"x":8.47726568115926,"y":805.6989567998571},"enabled":true,"ref":"e86","focused":false,"label":""},
     {"role":"Key","frame":{"height":68.73516393505099,"width":68.08529584750863,"x":325.43743847133214,"y":805.3656234665239},"enabled":true,"ref":"e87","focused":false,"label":""}]
    """#

    private static func decodeCapture(_ json: String) throws -> [CapturedControl] {
        try JSONDecoder().decode([CapturedControl].self, from: Data(json.utf8))
    }

    private static func toWDAJSON(
        _ control: CapturedControl,
        labelOverride: String? = nil,
        valueOverride: String? = nil,
        enabledOverride: Bool? = nil
    ) -> JSON {
        [
            "type": .string("XCUIElementType\(control.role)"),
            "label": (labelOverride ?? control.label).map(JSON.string) ?? .null,
            "value": (valueOverride ?? control.value).map(JSON.string) ?? .null,
            "name": control.identifier.map(JSON.string) ?? .null,
            "isEnabled": .bool(enabledOverride ?? control.enabled),
            "rect": [
                "x": .number(control.frame.x),
                "y": .number(control.frame.y),
                "width": .number(control.frame.width),
                "height": .number(control.frame.height),
            ],
            "children": [],
        ]
    }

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

    /// Offline Replay 1: iPhone 16 Pro Calculator 20 real keys (`calculator.json`), two-turn
    /// `verify_launch: true` -> `look` -> 5 consecutive `stream_continue: true` taps -> `25`.
    func testOfflineReplay16ProCalculatorTwoTurnFiveTimesFiveReaches25() async throws {
        let capturedKeys = try Self.decodeCapture(Self.calculatorCaptureJSON)
        XCTAssertEqual(capturedKeys.count, 20)

        let wda = FakeWDA()
        let display = LockedBox("0")
        let pendingOp = LockedBox<String?>(nil)
        let lhs = LockedBox<Int?>(nil)
        let enteringRight = LockedBox(false)
        let treeReads = LockedBox(0)
        let hitLabels = LockedBox<[String]>([])

        @Sendable func calculatorTree() -> JSON {
            let keyNodes = capturedKeys.map { Self.toWDAJSON($0) }
            return [
                "type": "XCUIElementTypeApplication",
                "label": "计算器",
                "rect": ["x": 0, "y": 0, "width": 402, "height": 874],
                "children": .array(
                    [
                        [
                            "type": "XCUIElementTypeButton",
                            "label": "历史记录",
                            "rect": ["x": 16, "y": 68, "width": 44, "height": 44],
                            "children": [],
                        ],
                        [
                            "type": "XCUIElementTypeStaticText",
                            "label": .string(display.value),
                            "rect": ["x": 16, "y": 240, "width": 370, "height": 90],
                            "children": [],
                        ],
                    ] + keyNodes
                ),
            ]
        }

        wda.set("GET /wda/screen") { _ in (200, ["value": ["screenSize": ["width": 402, "height": 874]]]) }
        wda.set("GET /wda/activeAppInfo") { _ in
            (200, ["value": ["bundleId": "com.apple.calculator", "name": "计算器"]])
        }
        wda.set("POST /wda/apps/activate") { _ in (200, ["value": .null]) }
        wda.set("GET /source") { _ in
            treeReads.update { $0 += 1 }
            return (200, ["value": calculatorTree()])
        }
        wda.set("POST /wda/tap") { body in
            let x = body?["x"]?.double ?? -1
            let y = body?["y"]?.double ?? -1
            if let hit = capturedKeys.first(where: {
                x >= $0.frame.x && x <= $0.frame.x + $0.frame.width
                    && y >= $0.frame.y && y <= $0.frame.y + $0.frame.height
            }), let label = hit.label {
                hitLabels.update { $0.append(label) }
                switch label {
                case "全部清除":
                    display.value = "0"
                    pendingOp.value = nil
                    lhs.value = nil
                    enteringRight.value = false
                case "乘":
                    lhs.value = Int(display.value) ?? 0
                    pendingOp.value = "×"
                    enteringRight.value = true
                    display.value = "\(lhs.value ?? 0) ×"
                case "等于":
                    if let left = lhs.value, pendingOp.value == "×", !enteringRight.value, let right = Int(display.value) {
                        display.value = "\(left * right)"
                        lhs.value = nil
                        pendingOp.value = nil
                    }
                default:
                    if let digit = Int(label) {
                        if enteringRight.value || display.value == "0" {
                            display.value = "\(digit)"
                            enteringRight.value = false
                        } else {
                            display.value += "\(digit)"
                        }
                    }
                }
            }
            return (200, ["value": .null])
        }

        let host = FakeHost()
        host.state.value = .automationReady(revision: 20)
        var config = CoreConfig(approvalWait: 0, toolDeadline: 6, actionCap: 3, readTimeout: 1, busyWait: 0.2, treeFormat: "json", humanize: false)
        config.resolveInstalledApp = { $0 == "com.apple.calculator" ? $0 : nil }
        let core = PokiCore(config: config, host: host, transport: wda)

        // Turn 1: standalone open (`verify_launch: true`).
        let launched = await core.fastVoiceTool(
            "do",
            arguments: #"{"actions":[{"launch":{"bundle":"com.apple.calculator"}}],"light":true,"picture":false,"verify_launch":true}"#
        )
        XCTAssertFalse(launched.isError, launched.text)
        XCTAssertNil(launched.readApp)
        XCTAssertEqual(treeReads.value, 0)

        // Turn 2: Fast Voice light look exposes all 20 real keys (`e6`..`e25`) as `Key` (`3`..`22`).
        let look = await core.fastVoiceTool("look", arguments: #"{"light":true,"full":false,"picture":false}"#)
        XCTAssertFalse(look.isError, look.text)
        for (offset, key) in capturedKeys.enumerated() {
            let expectedRef = 3 + offset
            let label = try XCTUnwrap(key.label)
            let foundRef = Self.firstRef(in: look.text) { $0.contains("Key \"\(label)\"") }
            XCTAssertEqual(foundRef, expectedRef, "Expected \(key.ref) (\(label)) -> ref \(expectedRef)\n\(look.text)")
        }
        let clearRef = try XCTUnwrap(Self.firstRef(in: look.text) { $0.contains("Key \"全部清除\"") }, look.text)
        let fiveRef = try XCTUnwrap(Self.firstRef(in: look.text) { $0.contains("Key \"5\"") }, look.text)
        let mulRef = try XCTUnwrap(Self.firstRef(in: look.text) { $0.contains("Key \"乘\"") }, look.text)
        let eqRef = try XCTUnwrap(Self.firstRef(in: look.text) { $0.contains("Key \"等于\"") }, look.text)
        XCTAssertEqual([clearRef, fiveRef, mulRef, eqRef], [4, 12, 10, 22], look.text)

        let readsBeforeBurst = treeReads.value
        for ref in [clearRef, fiveRef, mulRef, fiveRef, eqRef] {
            let step = await core.fastVoiceTool(
                "do",
                arguments: #"{"actions":[{"tap":\#(ref)}],"light":true,"picture":false,"stream_continue":true}"#
            )
            XCTAssertFalse(step.isError, step.text)
            XCTAssertTrue(step.text.contains("stream_step: same_screen_dispatched"), step.text)
        }
        XCTAssertEqual(treeReads.value, readsBeforeBurst)
        XCTAssertEqual(hitLabels.value, ["全部清除", "5", "乘", "5", "等于"])
        XCTAssertEqual(display.value, "25")
    }

    /// Offline Replay 2: iPhone 16 Pro WeChat File Transfer Assistant three real captured states:
    /// - `wechat-initial.json` (voice mode: `文本`, `按住 说话`, `表情`, `更多`)
    /// - `wechat-text.json` (text mode: `语音`, empty `TextField "" [54,797,257,30]`, `表情`, `更多`)
    /// - `wechat-keyboard.json` (keyboard up: bar lifted to `y=525..530`, `TextField "" [54,530,257,30]`, 33 real `Key` frames)
    func testOfflineReplay16ProWeChatThreeStateVoiceTextAndKeyboardSend() async throws {
        let initialBar = try Self.decodeCapture(Self.wechatInitialCaptureJSON)
        let textBar = try Self.decodeCapture(Self.wechatTextCaptureJSON)
        let keyboardProjection = try Self.decodeCapture(Self.wechatKeyboardCaptureJSON)
        XCTAssertEqual(initialBar.count, 4)
        XCTAssertEqual(textBar.count, 4)
        XCTAssertEqual(keyboardProjection.count, 37)

        enum WeChatState { case voice, text, keyboard }
        let state = LockedBox(WeChatState.voice)
        let labelKeyboardKeys = LockedBox(false)
        let fieldValue = LockedBox("")
        let sentMessages = LockedBox<[String]>([])
        let wda = FakeWDA()

        let voiceToggle = try XCTUnwrap(initialBar.first { $0.label == "文本" })
        let textFieldDown = try XCTUnwrap(textBar.first { $0.role == "TextField" })
        let textFieldUp = try XCTUnwrap(keyboardProjection.first { $0.role == "TextField" })
        let sendKeyRect = try XCTUnwrap(keyboardProjection.first { $0.ref == "e84" })

        @Sendable func wechatTree() -> JSON {
            var children: [JSON] = [
                ["type": "XCUIElementTypeNavigationBar", "label": "文件传输助手", "rect": ["x": 0, "y": 54, "width": 402, "height": 44], "children": []],
                ["type": "XCUIElementTypeStaticText", "label": "MSG_1", "rect": ["x": 24, "y": 140, "width": 200, "height": 32], "children": []],
            ]
            switch state.value {
            case .voice:
                children.append(contentsOf: initialBar.map { Self.toWDAJSON($0) })
            case .text:
                children.append(contentsOf: textBar.map { c in
                    let val = c.role == "TextField" ? (fieldValue.value.isEmpty ? nil : fieldValue.value) : c.value
                    return Self.toWDAJSON(c, valueOverride: val)
                })
            case .keyboard:
                let barControls = keyboardProjection.filter { $0.role != "Key" }
                let keyControls = keyboardProjection.filter { $0.role == "Key" }
                children.append(contentsOf: barControls.map { c in
                    let val = c.role == "TextField" ? (fieldValue.value.isEmpty ? nil : fieldValue.value) : c.value
                    return Self.toWDAJSON(c, valueOverride: val)
                })
                let keyNodes: [JSON] = keyControls.enumerated().map { idx, k in
                    if k.ref == "e84" {
                        let canSend = !fieldValue.value.isEmpty
                        let sendLabel = labelKeyboardKeys.value ? "发送" : k.label
                        return Self.toWDAJSON(k, labelOverride: sendLabel, enabledOverride: canSend)
                    }
                    let keyLabel = labelKeyboardKeys.value ? "k\(idx)" : k.label
                    return Self.toWDAJSON(k, labelOverride: keyLabel)
                }
                children.append([
                    "type": "XCUIElementTypeKeyboard",
                    "rect": ["x": 0, "y": 590, "width": 402, "height": 284],
                    "children": .array(keyNodes),
                ])
            }
            return [
                "type": "XCUIElementTypeApplication",
                "label": "微信",
                "rect": ["x": 0, "y": 0, "width": 402, "height": 874],
                "children": .array(children),
            ]
        }

        wda.set("GET /wda/screen") { _ in (200, ["value": ["screenSize": ["width": 402, "height": 874]]]) }
        wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": "com.tencent.xin", "name": "微信"]]) }
        wda.set("GET /source") { _ in (200, ["value": wechatTree()]) }
        wda.set("GET /wda/focusedElement") { _ in
            guard state.value == .keyboard else { return (200, ["value": .null]) }
            return (200, ["value": [
                "value": .string(fieldValue.value),
                "x": .number(textFieldUp.frame.x),
                "y": .number(textFieldUp.frame.y),
                "width": .number(textFieldUp.frame.width),
                "height": .number(textFieldUp.frame.height),
            ]])
        }
        wda.set("POST /wda/tap") { body in
            let x = body?["x"]?.double ?? -1
            let y = body?["y"]?.double ?? -1
            switch state.value {
            case .voice:
                if x >= voiceToggle.frame.x, x <= voiceToggle.frame.x + voiceToggle.frame.width,
                   y >= voiceToggle.frame.y, y <= voiceToggle.frame.y + voiceToggle.frame.height {
                    state.value = .text
                }
            case .text:
                if x >= textFieldDown.frame.x, x <= textFieldDown.frame.x + textFieldDown.frame.width,
                   y >= textFieldDown.frame.y, y <= textFieldDown.frame.y + textFieldDown.frame.height {
                    state.value = .keyboard
                }
            case .keyboard:
                if x >= sendKeyRect.frame.x, x <= sendKeyRect.frame.x + sendKeyRect.frame.width,
                   y >= sendKeyRect.frame.y, y <= sendKeyRect.frame.y + sendKeyRect.frame.height,
                   !fieldValue.value.isEmpty {
                    sentMessages.update { $0.append(fieldValue.value) }
                    fieldValue.value = ""
                }
            }
            return (200, ["value": .null])
        }
        wda.set("POST /wda/keys") { body in
            let typed = (body?["value"]?.array ?? []).compactMap(\.string).joined()
            if typed == "\n" {
                if !fieldValue.value.isEmpty {
                    sentMessages.update { $0.append(fieldValue.value) }
                    fieldValue.value = ""
                }
            } else {
                fieldValue.update { $0 += typed }
            }
            return (200, ["value": .null])
        }

        let host = FakeHost()
        host.state.value = .automationReady(revision: 22)
        let config = CoreConfig(approvalWait: 0, toolDeadline: 6, actionCap: 3, readTimeout: 1, busyWait: 0.2, treeFormat: "json", humanize: false)
        let core = PokiCore(config: config, host: host, transport: wda)

        // State 1 (`wechat-initial.json`): voice mode exposes `文本` (3), `按住 说话` (4), `表情` (5), `更多` (6).
        let voiceLook = await core.fastVoiceTool("look", arguments: #"{"light":true,"full":false,"picture":false}"#)
        XCTAssertFalse(voiceLook.isError, voiceLook.text)
        let toggleRef = try XCTUnwrap(Self.firstRef(in: voiceLook.text) { $0.contains("Button \"文本\" [8,792,32,36]") }, voiceLook.text)
        XCTAssertEqual(toggleRef, 3, voiceLook.text)
        XCTAssertTrue(voiceLook.text.contains("4 Button \"按住 说话\" [48,792,266,40]"), voiceLook.text)

        // Tap `文本` -> transitions to State 2 (`wechat-text.json`).
        let textAfterToggle = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":\#(toggleRef)}],"light":true,"picture":false}"#)
        XCTAssertFalse(textAfterToggle.isError, textAfterToggle.text)

        // Ordinary look on State 2 must still omit unlabeled empty TextField `[54,797,257,30]` and skip Fast Voice tags.
        let ordinaryTextLook = await core.call("look", ["picture": false], session: "ordinary-wx-3state")
        XCTAssertFalse(ordinaryTextLook.text.contains("TextField \"\""), ordinaryTextLook.text)
        XCTAssertFalse(ordinaryTextLook.text.contains("(input field)"), ordinaryTextLook.text)

        // Fast Voice State 2 exposes empty TextField `[54,797,257,30] (empty input field)` with a numbered ref.
        let textFieldRef = try XCTUnwrap(
            Self.firstRef(in: textAfterToggle.text) { $0.contains("TextField \"\" [54,797,257,30] (empty input field)") },
            textAfterToggle.text
        )
        XCTAssertEqual(textFieldRef, 8, textAfterToggle.text)

        // State 3a (`wechat-keyboard.json` verbatim with empty Key labels): native `type ref` focuses `[54,530,257,30]`,
        // types `"你好"`, labels the non-empty TextField explicitly as `(input field)`, and `key return` sends `"你好"`.
        let typed1 = await core.fastVoiceTool("do", arguments: #"{"actions":[{"type":"你好","ref":\#(textFieldRef)}],"light":true,"picture":false}"#)
        XCTAssertFalse(typed1.isError, typed1.text)
        XCTAssertFalse(typed1.text.contains("numbered from 1 again"), typed1.text)
        let state3aFieldRef = try XCTUnwrap(
            Self.firstRef(in: typed1.text) { $0.contains("TextField \"你好\" [54,530,257,30] (input field)") },
            typed1.text
        )
        XCTAssertEqual(state3aFieldRef, 9, typed1.text)
        XCTAssertFalse(typed1.text.contains("the field typed into"), typed1.text)
        XCTAssertEqual(fieldValue.value, "你好")

        // Ordinary look must keep its existing format without the Fast Voice `(input field)` role tag.
        let ordinaryNonEmptyLook = await core.call("look", ["picture": false], session: "ordinary-wx-3state")
        XCTAssertTrue(ordinaryNonEmptyLook.text.contains("TextField \"你好\" [54,530,257,30]"), ordinaryNonEmptyLook.text)
        XCTAssertFalse(ordinaryNonEmptyLook.text.contains("(input field)"), ordinaryNonEmptyLook.text)

        let sent1 = await core.fastVoiceTool("do", arguments: #"{"actions":[{"key":"return"}],"light":true,"picture":false}"#)
        XCTAssertFalse(sent1.isError, sent1.text)
        XCTAssertEqual(sentMessages.value, ["你好"])

        // State 3b (same `wechat-keyboard.json` geometry with labeled 33 keyboard keys): proves PokiCore `fresh = true`
        // renumbering from 1 when 33 labeled keys appear, and native `type` + `key return` still sends `"收到"`.
        state.value = .text
        labelKeyboardKeys.value = true
        let textLook2 = await core.fastVoiceTool("look", arguments: #"{"light":true,"full":false,"picture":false}"#)
        let textFieldRef2 = try XCTUnwrap(
            Self.firstRef(in: textLook2.text) { $0.contains("TextField \"\" [54,797,257,30] (empty input field)") },
            textLook2.text
        )
        let typed2 = await core.fastVoiceTool("do", arguments: #"{"actions":[{"type":"收到","ref":\#(textFieldRef2)}],"light":true,"picture":false}"#)
        XCTAssertFalse(typed2.isError, typed2.text)
        XCTAssertTrue(typed2.text.contains("numbered from 1 again"), typed2.text)
        let renumberedFieldRef = try XCTUnwrap(
            Self.firstRef(in: typed2.text) { $0.contains("TextField \"收到\" [54,530,257,30] (input field)") },
            typed2.text
        )
        XCTAssertEqual(renumberedFieldRef, 4, typed2.text)
        XCTAssertNotEqual(renumberedFieldRef, textFieldRef2, "Expected fresh=true renumbering after 33 labeled keyboard keys")
        let sent2 = await core.fastVoiceTool("do", arguments: #"{"actions":[{"key":"return"}],"light":true,"picture":false}"#)
        XCTAssertFalse(sent2.isError, sent2.text)
        XCTAssertEqual(sentMessages.value, ["你好", "收到"])

        XCTAssertFalse(sent2.text.contains("send check:"), sent2.text)
        XCTAssertEqual(wda.bodies("POST /wda/keys").compactMap { $0["value"]?.array?.compactMap(\.string).joined() },
                       ["你好", "\n", "收到", "\n"])
    }

    // Anonymous iOS keyboard projections. The UITextView and buttons are in separate
    // branches. The keyboard has seven groups and no Keyboard or Key nodes.
    private func installKeyboardGroups(_ wda: FakeWDA, chinese: Bool, name: String?, label: String?,
                                       role: String = "Group", container: String = "UIKeyboardLayoutStar Preview") {
        let screen: JSON = ["x": 0, "y": 0, "width": 402, "height": 874]
        let layout: JSON = ["x": 0, "y": 590, "width": 402, "height": 226]
        let panel: JSON = ["x": 0, "y": chinese ? 545 : 573, "width": 402, "height": chinese ? 329 : 301]
        let field: JSON = ["type": "TextView", "name": "AnonymousField",
                           "rect": ["x": 40, "y": 150, "width": 280, "height": 50]]
        let shift: JSON = ["type": "Button", "name": "shift", "label": "shift",
                           "rect": ["x": 4.666666666666657, "y": 705, "width": 51.333333333333336, "height": 54]]
        let action: JSON = ["type": "Button", "name": name.map(JSON.string) ?? .null, "label": label.map(JSON.string) ?? .null,
                            "rect": ["x": 300.66666666666663, "y": 759, "width": 99, "height": 54]]
        let keys: JSON = ["type": .string(role), "name": .string(container), "rect": layout, "children": [shift, action]]
        func grouped(_ node: JSON, _ frames: [JSON]) -> JSON {
            frames.reduce(node) { ["type": "Group", "rect": $1, "children": [$0]] }
        }
        let root: JSON = ["type": "Application", "children": [
            grouped(field, Array(repeating: screen, count: 4)),
            grouped(keys, [layout, layout, layout, panel, screen, screen])
        ]]
        wda.set("GET /wda/screen") { _ in (200, ["value": ["screenSize": ["width": 402, "height": 874]]]) }
        wda.set("GET /source") { _ in (200, ["value": root]) }
    }

    func testFastVoiceKeepsSystemKeyboardGroupButtonsDistinctFromTheEditor() async throws {
        for (role, chinese, name, label) in [
            ("Group", true, "Send", "发送"), ("Group", false, "Send", "send"),
            ("Group", true, "Return", "换行"), ("Group", false, "Return", "return"),
            ("Other", true, "Send", "发送"), ("Other", false, "Send", "send")
        ] {
            let (core, wda, _) = makeCore()
            installKeyboardGroups(wda, chinese: chinese, name: name, label: label, role: role)
            let look = await core.fastVoiceTool("look", arguments: #"{"picture":false}"#)
            XCTAssertTrue(look.text.contains("TextView \"AnonymousField\" [40,150,280,50]"), look.text)
            XCTAssertTrue(look.text.contains("Button \"\(label)\" [301,759,99,54] (keyboard key)"), look.text)
            XCTAssertTrue(look.text.contains("Button \"shift\" [5,705,51,54] (keyboard key)"), look.text)
            let send = Self.firstRef(in: look.text) {
                $0.hasSuffix(" (keyboard key)") && ($0.contains("Button \"发送\"") || $0.contains("Button \"send\""))
            }
            if let send {
                let result = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":\#(send)}],"picture":false,"stream_continue":true}"#)
                XCTAssertNotNil(result.actionFinishedUptime, result.text)
            }
            let taps = wda.bodies("POST /wda/tap")
            XCTAssertEqual(taps.count, name == "Send" ? 1 : 0, look.text)
            if let tap = taps.first {
                XCTAssertEqual(try XCTUnwrap(tap["x"]?.double), 350.167, accuracy: 0.5)
                XCTAssertEqual(tap["y"]?.double, 786)
            }
            XCTAssertTrue(wda.bodies("POST /wda/keys").isEmpty)
            XCTAssertEqual(wda.sent.filter { $0 == "GET /source" }.count, 1)
            XCTAssertFalse(wda.sent.contains("GET /screenshot"))
            let ordinary = await core.tool("look", arguments: #"{"picture":false}"#)
            XCTAssertTrue(ordinary.text.contains("Button \"\(label)\""), ordinary.text)
            XCTAssertFalse(ordinary.text.contains("(keyboard key)"), ordinary.text)
        }
    }

    func testFullFastVoiceLookReturnsThePictureWithoutInventingASendButton() async {
        let host = RecordingJPEGHost()
        let wda = FakeWDA()
        let core = PokiCore(config: CoreConfig(treeFormat: "json", humanize: false), host: host, transport: wda)
        installKeyboardGroups(wda, chinese: true, name: nil, label: nil)
        let box = Rect(x: 330 / 402.0, y: 776 / 874.0, width: 40 / 402.0, height: 20 / 874.0)
        host.ocr.value = { _ in [RecognizedText(text: "发送", box: box)] }
        let look = await core.fastVoiceTool("look", arguments: #"{"full":true,"picture":true,"light":false}"#)
        XCTAssertFalse(look.isError, look.text)
        XCTAssertNotNil(look.jpeg)
        XCTAssertEqual(host.recognitions.value, 0)
        XCTAssertFalse(look.text.contains("发送"), look.text)
        XCTAssertTrue(look.text.contains("TextView"), look.text)
    }

    /// Offline Replay 3: verifies Fast Voice concurrent lightweight JPEG (`scale=1, quality=0.5`, no thumbnail)
    /// while leaving ordinary mode (`jpegPair` at `quality=0.6`) untouched, and proves zero coordinate drift
    /// between ordinary and Fast Voice taps on the same 16 Pro WeChat controls.
    func testFastVoiceConcurrentLightJPEGAndOrdinaryCoordinateParity() async throws {
        actor TwoRequestBarrier {
            private var inFlight = 0
            private var overlapObserved = false
            private var waiter: CheckedContinuation<Bool, Never>?

            func arriveAndCheckConcurrent() async -> Bool {
                inFlight += 1
                if inFlight >= 2 {
                    overlapObserved = true
                    waiter?.resume(returning: true)
                    waiter = nil
                    return true
                }
                let matched = await withTaskCancellationHandler {
                    await withCheckedContinuation { cont in
                        waiter = cont
                    }
                } onCancel: {
                    Task { await self.release(matched: false) }
                }
                return matched
            }

            func leave() {
                inFlight = max(0, inFlight - 1)
            }

            func release(matched: Bool) {
                waiter?.resume(returning: matched)
                waiter = nil
            }

            func didOverlap() -> Bool { overlapObserved }
        }

        let textBar = try Self.decodeCapture(Self.wechatTextCaptureJSON)
        let wda = FakeWDA()
        let barrierActive = LockedBox(true)
        let barrier = TwoRequestBarrier()
        let sourceHits = LockedBox(0)
        let screenshotHits = LockedBox(0)
        let tapPoints = LockedBox<[(x: Double, y: Double)]>([])
        let samplePNGBase64 = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02]).base64EncodedString()

        let tree: JSON = [
            "type": "XCUIElementTypeApplication",
            "label": "微信",
            "rect": ["x": 0, "y": 0, "width": 402, "height": 874],
            "children": .array(
                [
                    ["type": "XCUIElementTypeNavigationBar", "label": "文件传输助手", "rect": ["x": 0, "y": 54, "width": 402, "height": 44], "children": []],
                ] + textBar.map { Self.toWDAJSON($0) }
            ),
        ]

        wda.set("GET /wda/screen") { _ in (200, ["value": ["screenSize": ["width": 402, "height": 874]]]) }
        wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": "com.tencent.xin", "name": "微信"]]) }
        wda.set("GET /source") { _ in
            sourceHits.update { $0 += 1 }
            if barrierActive.value {
                _ = await barrier.arriveAndCheckConcurrent()
                await barrier.leave()
            }
            return (200, ["value": tree])
        }
        wda.set("GET /screenshot") { _ in
            screenshotHits.update { $0 += 1 }
            if barrierActive.value {
                _ = await barrier.arriveAndCheckConcurrent()
                await barrier.leave()
            }
            return (200, ["value": .string(samplePNGBase64)])
        }
        wda.set("POST /wda/tap") { body in
            if let x = body?["x"]?.double, let y = body?["y"]?.double {
                tapPoints.update { $0.append((x, y)) }
            }
            return (200, ["value": .null])
        }

        let host = RecordingJPEGHost()
        host.state.value = .automationReady(revision: 23)
        let config = CoreConfig(approvalWait: 0, toolDeadline: 6, actionCap: 3, readTimeout: 1, busyWait: 0.2, treeFormat: "json", humanize: false)
        let core = PokiCore(config: config, host: host, transport: wda)

        // Fast Voice look with `picture: true` fetches tree + screenshot simultaneously (proven by TwoRequestBarrier)
        // and encodes a single scale=1 (402 px), quality=0.5 JPEG without extra thumbnail encoding.
        let fastLook = await core.fastVoiceTool("look", arguments: #"{"light":true,"full":false,"picture":true}"#)
        barrierActive.value = false
        let overlapped = await barrier.didOverlap()
        XCTAssertTrue(overlapped, "GET /source and GET /screenshot must be in-flight concurrently, not serially")
        XCTAssertFalse(fastLook.isError, fastLook.text)
        XCTAssertNotNil(fastLook.jpeg, "Fast Voice look(picture:true) must return a lightweight JPEG")
        XCTAssertEqual(sourceHits.value, 1)
        XCTAssertEqual(screenshotHits.value, 1)
        XCTAssertEqual(host.jpegCalls.value.count, 1, "Fast Voice should encode one lightweight JPEG directly")
        XCTAssertEqual(host.jpegCalls.value.first?.width, 402)
        XCTAssertEqual(host.jpegCalls.value.first?.quality, 0.5)
        XCTAssertTrue(host.jpegPairCalls.value.isEmpty, "Fast Voice should not pay for ordinary thumbnail pair encoding")

        // Ordinary look remains untouched (`jpegPair` at width 402, quality 0.6 + 96px thumbnail).
        let ordinaryLook = await core.call("look", ["picture": true], session: "ordinary-jpeg-parity")
        XCTAssertFalse(ordinaryLook.isError, ordinaryLook.text)
        XCTAssertNotNil(ordinaryLook.jpeg)
        XCTAssertEqual(host.jpegPairCalls.value.count, 1)
        XCTAssertEqual(host.jpegPairCalls.value.first?.width, 402)
        XCTAssertEqual(host.jpegPairCalls.value.first?.quality, 0.6)

        // Coordinate parity: tapping the same `语音` button ref hits the exact same logical point (24.0, 810.0)
        // in both modes, while Fast Voice `TextField ""` hits (182.5, 812.0), 158.5 pt away from `语音`.
        let fastVoiceBtnRef = try XCTUnwrap(Self.firstRef(in: fastLook.text) { $0.contains("Button \"语音\"") }, fastLook.text)
        let fastFieldRef = try XCTUnwrap(Self.firstRef(in: fastLook.text) { $0.contains("TextField \"\"") }, fastLook.text)
        let ordinaryVoiceBtnRef = try XCTUnwrap(Self.firstRef(in: ordinaryLook.text) { $0.contains("Button \"语音\"") }, ordinaryLook.text)

        _ = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":\#(fastVoiceBtnRef)}],"light":true,"picture":false,"stream_continue":true}"#)
        _ = await core.call("do", ["actions": [["tap": .number(Double(ordinaryVoiceBtnRef))]], "picture": false], session: "ordinary-jpeg-parity")
        _ = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":\#(fastFieldRef)}],"light":true,"picture":false,"stream_continue":true}"#)

        let points = tapPoints.value
        XCTAssertEqual(points.count, 3)
        XCTAssertEqual(points[0].x, 24.0, accuracy: 0.01)
        XCTAssertEqual(points[0].y, 810.0, accuracy: 0.01)
        XCTAssertEqual(points[1].x, points[0].x, accuracy: 0.01)
        XCTAssertEqual(points[1].y, points[0].y, accuracy: 0.01)
        XCTAssertEqual(points[2].x, 182.5, accuracy: 0.01)
        XCTAssertEqual(points[2].y, 812.0, accuracy: 0.01)
    }
}
