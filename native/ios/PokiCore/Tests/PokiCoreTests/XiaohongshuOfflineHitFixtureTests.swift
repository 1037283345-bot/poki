import Foundation
import XCTest
@testable import PokiCore

/// Offline sanitized Xiaohongshu (`com.xingin.discover`) hit and truncation fixture modeled on
/// iPhone 16 Pro `402x874` logical screen geometry (3x native `1206x2622`, bottom 34pt Home Indicator
/// safe area `y=840..874`, bottom 5-tab bar `y=791..840`).
///
/// Synthetic vs real boundary:
/// - Verified from real production code & 16 Pro geometry: `402x874` logical point dimensions, 1:1
///   `scale=1, quality=0.5` JPEG mapping, `Computer.lineLimit = 120`, and `Actions.onScreen` /
///   `Layout.touchPoint` coordinate dispatch.
/// - Synthetic (not raw live Xiaohongshu AX capture): the 135 feed elements and 5 bottom TabBar
///   button frames `[0..402, 791, w, 49]` are synthetic sanitized approximations used to reproduce
///   dense-feed tail truncation and bottom safe-area coordinate misses offline.
final class XiaohongshuOfflineHitFixtureTests: XCTestCase {
    private final class RecordingJPEGHost: CoreHost, @unchecked Sendable {
        let state = LockedBox<RunnerState>(.running)
        let jpegCalls = LockedBox<[(width: Int, quality: Double)]>([])

        func unlockForLocalTask(timeout: Double) async -> AutoUnlockOutcome { .skipped }
        func warmUp() {}
        func externalTaskReturning(session: String) async {}
        func externalTaskFinished(session: String) async {}
        func recognizeText(inPNG png: Data) async -> [RecognizedText]? { nil }
        func signingKey() throws -> RelayKey { FakeKey() }
        func accessHashes() -> [String] { ["abc123"] }
        func jpeg(fromPNG png: Data, width: Int, quality: Double) throws -> Data {
            jpegCalls.update { $0.append((width, quality)) }
            return Data("jpeg:\(width):\(quality)".utf8)
        }
        var currentRunner: RunnerState { state.value }
        func runnerState() -> RunnerState { state.value }
        func restartRunner() {}
        func screenshotWithoutRunner() async -> Data? { nil }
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

    /// Reproduces dense-feed tail truncation (>120 feed items before the bottom TabBar), proves Fast Voice
    /// preserves the bottom TabBar `消息` button with a real ref while leaving ordinary mode untouched,
    /// and verifies 1:1 `402x874` geometry: bare `(330, 859)` & `(296, 859)` miss in the bottom safe area
    /// (`screen_changed: false`), whereas tapping the `消息` ref hits exact center `(281.5, 815.5)`.
    func testSyntheticXiaohongshu16ProBottomBarPreservedPastLineLimitAndHitGeometry() async throws {
        let wda = FakeWDA()
        let onMessagesTab = LockedBox(false)
        let tapPoints = LockedBox<[(x: Double, y: Double)]>([])
        let samplePNGBase64 = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02]).base64EncodedString()

        // Synthetic 5-tab bar matching 16 Pro 402pt width above the 34pt Home Indicator safe area (y=840..874).
        let tabSpecs: [(label: String, x: Double, w: Double)] = [
            ("首页", 0, 80),
            ("市集", 80, 81),
            ("发布", 161, 80),
            ("消息", 241, 81),
            ("我", 322, 80),
        ]

        @Sendable func xhsTree() -> JSON {
            if onMessagesTab.value {
                return [
                    "type": "XCUIElementTypeApplication",
                    "label": "小红书",
                    "rect": ["x": 0, "y": 0, "width": 402, "height": 874],
                    "children": [
                        ["type": "XCUIElementTypeNavigationBar", "label": "消息", "rect": ["x": 0, "y": 54, "width": 402, "height": 44], "children": []],
                        ["type": "XCUIElementTypeStaticText", "label": "赞和收藏", "rect": ["x": 20, "y": 116, "width": 100, "height": 32], "children": []],
                    ],
                ]
            }
            var children: [JSON] = [
                ["type": "XCUIElementTypeButton", "label": "关注", "rect": ["x": 96, "y": 66, "width": 52, "height": 32], "children": []],
                ["type": "XCUIElementTypeButton", "label": "发现", "rect": ["x": 175, "y": 66, "width": 52, "height": 32], "children": []],
                ["type": "XCUIElementTypeButton", "label": "附近", "rect": ["x": 254, "y": 66, "width": 52, "height": 32], "children": []],
            ]
            // 135 synthetic feed nodes exceed Computer.lineLimit (120) before the bottom TabBar.
            for idx in 0..<135 {
                let col = idx % 2
                let row = idx / 2
                let x = col == 0 ? 8.0 : 204.0
                let y = 112.0 + Double(row % 10) * 66.0
                children.append([
                    "type": "XCUIElementTypeStaticText",
                    "label": .string("FEED_ITEM_\(idx)"),
                    "isEnabled": true,
                    "rect": ["x": .number(x), "y": .number(y), "width": 188, "height": 48],
                    "children": [],
                ])
            }
            let tabNodes: [JSON] = tabSpecs.map { tab in
                [
                    "type": "XCUIElementTypeButton",
                    "label": .string(tab.label),
                    "isEnabled": true,
                    "rect": ["x": .number(tab.x), "y": 791, "width": .number(tab.w), "height": 49],
                    "children": [],
                ]
            }
            children.append([
                "type": "XCUIElementTypeTabBar",
                "rect": ["x": 0, "y": 791, "width": 402, "height": 83],
                "children": .array(tabNodes),
            ])
            return [
                "type": "XCUIElementTypeApplication",
                "label": "小红书",
                "rect": ["x": 0, "y": 0, "width": 402, "height": 874],
                "children": .array(children),
            ]
        }

        wda.set("GET /wda/screen") { _ in (200, ["value": ["screenSize": ["width": 402, "height": 874]]]) }
        wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": "com.xingin.discover", "name": "小红书"]]) }
        wda.set("GET /source") { _ in (200, ["value": xhsTree()]) }
        wda.set("GET /screenshot") { _ in (200, ["value": .string(samplePNGBase64)]) }
        wda.set("POST /wda/tap") { body in
            let x = body?["x"]?.double ?? -1
            let y = body?["y"]?.double ?? -1
            tapPoints.update { $0.append((x, y)) }
            // Only hits inside the synthetic `消息` button [241..322, 791..840] open Messages.
            // Coordinates at y=859 fall inside the 34pt bottom Home Indicator safe area and do nothing.
            if x >= 241, x <= 322, y >= 791, y <= 840 {
                onMessagesTab.value = true
            }
            return (200, ["value": .null])
        }

        let host = RecordingJPEGHost()
        host.state.value = .automationReady(revision: 31)
        let config = CoreConfig(approvalWait: 0, toolDeadline: 6, actionCap: 3, readTimeout: 1, busyWait: 0.2, treeFormat: "json", humanize: false)
        let core = PokiCore(config: config, host: host, transport: wda)

        // 1. Ordinary look keeps its standard prefix(120) truncation unchanged.
        let ordinaryLook = await core.call("look", ["picture": false], session: "ordinary-xhs-fixture")
        XCTAssertFalse(ordinaryLook.isError, ordinaryLook.text)
        XCTAssertNil(
            Self.firstRef(in: ordinaryLook.text) { $0.contains("Button \"消息\"") },
            "Ordinary mode must keep existing lineLimit truncation untouched"
        )

        // 2. Fast Voice look(light:true, full:false, picture:true) must preserve the bottom TabBar `消息`
        //    with a real numbered ref even behind 135 feed items, and encode 1:1 width=402 quality=0.5 JPEG.
        let fastLook = await core.fastVoiceTool("look", arguments: #"{"light":true,"full":false,"picture":true}"#)
        XCTAssertFalse(fastLook.isError, fastLook.text)
        XCTAssertTrue(fastLook.text.contains("screenshot: 402 px wide, 1 px = 1 screen point (logical points x 0..402, y 0..874"), fastLook.text)
        XCTAssertEqual(host.jpegCalls.value.first?.width, 402)
        XCTAssertEqual(host.jpegCalls.value.first?.quality, 0.5)
        let msgRef = try XCTUnwrap(
            Self.firstRef(in: fastLook.text) { $0.contains("Button \"消息\" [241,791,81,49]") },
            "Fast Voice must keep bottom bar `消息` numbered past lineLimit=120:\n\(fastLook.text)"
        )

        // 3. Bare taps at (330, 859) and (296, 859) with concurrent `picture: true` (matching 3018 Fast Voice)
        //    dispatch exact coordinates, land in the bottom safe area, miss `消息`, and report `screen_changed: false`.
        let miss1 = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":[330,859]}],"light":true,"picture":true}"#)
        XCTAssertFalse(miss1.isError, miss1.text)
        XCTAssertFalse(onMessagesTab.value)
        XCTAssertTrue(miss1.text.contains("screen_changed: false"), miss1.text)

        let miss2 = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":[296,859]}],"light":true,"picture":true}"#)
        XCTAssertFalse(miss2.isError, miss2.text)
        XCTAssertFalse(onMessagesTab.value)
        XCTAssertTrue(miss2.text.contains("screen_changed: false"), miss2.text)

        // 4. Tapping the preserved `消息` ref lands at exact center (281.5, 815.5) and switches to Messages.
        let hit = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":\#(msgRef)}],"light":true,"picture":true}"#)
        XCTAssertFalse(hit.isError, hit.text)
        XCTAssertTrue(onMessagesTab.value)
        XCTAssertTrue(hit.text.contains("screen_changed: true"), hit.text)

        let points = tapPoints.value
        XCTAssertEqual(points.count, 3)
        if points.count == 3 {
            XCTAssertEqual(points[0].x, 330.0, accuracy: 0.01)
            XCTAssertEqual(points[0].y, 859.0, accuracy: 0.01)
            XCTAssertEqual(points[1].x, 296.0, accuracy: 0.01)
            XCTAssertEqual(points[1].y, 859.0, accuracy: 0.01)
            XCTAssertEqual(points[2].x, 281.5, accuracy: 0.01)
            XCTAssertEqual(points[2].y, 815.5, accuracy: 0.01)
        }
    }
}
