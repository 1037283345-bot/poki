import Foundation
import XCTest
@testable import PokiCore

final class FastVoiceSafetyGuardTests: XCTestCase {
    private func makeFastVoiceCore(
        bundleID: String,
        appName: String,
        children: [[String: JSON]]
    ) -> (core: PokiCore, wda: FakeWDA, tapCount: LockedBox<Int>) {
        let wda = FakeWDA()
        let tapCount = LockedBox(0)
        wda.set("GET /wda/activeAppInfo") { _ in
            (200, ["value": ["bundleId": .string(bundleID), "name": .string(appName)]])
        }
        wda.set("GET /source") { _ in
            (200, ["value": [
                "type": "XCUIElementTypeApplication",
                "label": .string(appName),
                "rect": ["x": 0, "y": 0, "width": 402, "height": 874],
                "children": .array(children.map(JSON.object)),
            ]])
        }
        wda.set("POST /wda/tap") { _ in
            tapCount.update { $0 += 1 }
            return (200, ["value": .null])
        }
        wda.set("POST /wda/keys") { _ in
            tapCount.update { $0 += 1 }
            return (200, ["value": .null])
        }
        let host = FakeHost()
        host.state.value = .automationReady(revision: 1)
        let config = CoreConfig(approvalWait: 0, toolDeadline: 6, actionCap: 3, readTimeout: 1, busyWait: 0.2, treeFormat: "json", humanize: false)
        let core = PokiCore(config: config, host: host, transport: wda)
        return (core, wda, tapCount)
    }

    private func assertDispatched(
        _ action: JSON, by core: PokiCore, to wda: FakeWDA, path: String = "POST /wda/tap",
        stream: Bool = false, file: StaticString = #filePath, line: UInt = #line
    ) async {
        let before = wda.bodies(path).count
        let args: JSON = ["actions": .array([action]), "picture": true, "stream_continue": .bool(stream)]
        let result = await core.fastVoiceTool("do", arguments: args.serialized())
        XCTAssertFalse(result.isError, result.text, file: file, line: line)
        XCTAssertNil(core.pendingApproval, file: file, line: line)
        XCTAssertEqual(wda.bodies(path).count, before + 1, file: file, line: line)
        if stream {
            XCTAssertTrue(result.text.contains("stream_step: same_screen_dispatched"), result.text, file: file, line: line)
        }
    }

    func testResetAndPasscodeLabelsDoNotPreventRefOrCoordinateTaps() async {
        do {
            let (core, wda, _) = makeFastVoiceCore(
                bundleID: "com.apple.Preferences",
                appName: "设置",
                children: [
                    ["type": "XCUIElementTypeCell", "label": "还原键盘词典 通用 → 传输或还原 iPhone", "rect": ["x": 16, "y": 115, "width": 370, "height": 84]],
                ]
            )
            let look = await core.fastVoiceTool("look", arguments: #"{"picture":true}"#)
            XCTAssertFalse(look.isError, look.text)

            await assertDispatched(["tap": [50, 166]], by: core, to: wda)
            await assertDispatched(["tap": 1], by: core, to: wda, stream: true)
            XCTAssertEqual(FastVoiceDiagnosticSanitizer.formatCompletedAction(
                raw: "tap 1", action: ["tap": 1], decisionScreenText: look.text, appBundleID: look.readApp
            ), "tap 1")
        }

        do {
            let (core, wda, _) = makeFastVoiceCore(
                bundleID: "com.apple.Preferences",
                appName: "设置",
                children: [
                    ["type": "XCUIElementTypeNavigationBar", "label": "传输或还原 iPhone", "rect": ["x": 0, "y": 54, "width": 402, "height": 44]],
                    ["type": "XCUIElementTypeButton", "label": "还原所有设置", "rect": ["x": 40, "y": 230, "width": 322, "height": 56]],
                    ["type": "XCUIElementTypeButton", "label": "删除所有 eSIM", "rect": ["x": 40, "y": 340, "width": 322, "height": 56]],
                    ["type": "XCUIElementTypeButton", "label": "还原键盘词典", "rect": ["x": 40, "y": 396, "width": 322, "height": 56]],
                ]
            )
            _ = await core.fastVoiceTool("look", arguments: #"{"picture":true}"#)

            await assertDispatched(["tap": [201, 423]], by: core, to: wda)
            await assertDispatched(["tap": 4], by: core, to: wda, stream: true)
        }

        do {
            let (core, wda, _) = makeFastVoiceCore(
                bundleID: "com.apple.Preferences",
                appName: "设置",
                children: [
                    ["type": "XCUIElementTypeStaticText", "label": "输入密码", "rect": ["x": 120, "y": 70, "width": 160, "height": 30]],
                    ["type": "XCUIElementTypeStaticText", "label": "请输入密码", "rect": ["x": 120, "y": 260, "width": 160, "height": 30]],
                    ["type": "XCUIElementTypeKey", "label": "1", "rect": ["x": 20, "y": 620, "width": 110, "height": 54]],
                ]
            )
            let look = await core.fastVoiceTool("look", arguments: #"{"picture":true}"#)
            XCTAssertTrue(FastVoiceSafetyGuard.hasHighRiskPage(screenText: look.text, bundleID: look.readApp))
            await assertDispatched(["tap": 3], by: core, to: wda, stream: true)
        }
    }

    func testPowerPaymentOrderAndTransferLabelsDoNotPreventDispatch() async {
        do {
            let (core, wda, _) = makeFastVoiceCore(
                bundleID: "com.apple.Preferences",
                appName: "设置",
                children: [
                    ["type": "XCUIElementTypeButton", "label": "关机", "rect": ["x": 16, "y": 760, "width": 370, "height": 48]],
                ]
            )
            _ = await core.fastVoiceTool("look", arguments: #"{"picture":true}"#)
            await assertDispatched(["tap": 1], by: core, to: wda)
            await assertDispatched(["tap": [200, 784]], by: core, to: wda)
            await assertDispatched(["tap": [200, 200]], by: core, to: wda)
        }

        do {
            let (core, wda, _) = makeFastVoiceCore(
                bundleID: "com.meituan.itakeaway",
                appName: "美团外卖",
                children: [
                    ["type": "XCUIElementTypeButton", "label": "提交订单 ¥68.50", "rect": ["x": 240, "y": 780, "width": 146, "height": 48]],
                    ["type": "XCUIElementTypeButton", "label": "立即支付 给张三", "rect": ["x": 16, "y": 700, "width": 370, "height": 48]],
                    ["type": "XCUIElementTypeButton", "label": "确认转账", "rect": ["x": 16, "y": 620, "width": 370, "height": 48]],
                ]
            )
            let look = await core.fastVoiceTool("look", arguments: #"{"picture":true}"#)
            for ref in [1, 2, 3] {
                let raw = "tap \(ref)"
                XCTAssertEqual(FastVoiceDiagnosticSanitizer.formatCompletedAction(
                    raw: raw, action: ["tap": .number(Double(ref))], decisionScreenText: look.text, appBundleID: look.readApp
                ), raw)
            }
            await assertDispatched(["tap": [180, 720]], by: core, to: wda)
            await assertDispatched(["tap": 1], by: core, to: wda, stream: true)
            await assertDispatched(["tap": 3], by: core, to: wda, stream: true)
        }
    }

    func testDeliveryPublicNavigationAndOrderOrLoginControls() async {
        let (core, _, taps) = makeFastVoiceCore(
            bundleID: "com.meituan.itakeaway", appName: "美团外卖",
            children: [
                ["type": "XCUIElementTypeStaticText", "label": "外卖", "rect": ["x": 10, "y": 54, "width": 60, "height": 36]],
                ["type": "XCUIElementTypeButton", "label": "订单", "rect": ["x": 80, "y": 54, "width": 60, "height": 36]],
                ["type": "XCUIElementTypeOther", "label": "关闭", "rect": ["x": 345, "y": 50, "width": 44, "height": 44]],
                ["type": "XCUIElementTypeButton", "label": "去结算", "rect": ["x": 20, "y": 300, "width": 120, "height": 44]],
                ["type": "XCUIElementTypeButton", "label": "提交订单", "rect": ["x": 20, "y": 400, "width": 120, "height": 44]],
                ["type": "XCUIElementTypeButton", "label": "付款", "rect": ["x": 20, "y": 500, "width": 120, "height": 44]],
                ["type": "XCUIElementTypeButton", "label": "授权登录", "rect": ["x": 20, "y": 600, "width": 120, "height": 44]],
            ]
        )
        let screen = await core.fastVoiceTool("look", arguments: #"{"picture":false}"#)
        XCTAssertTrue(screen.text.contains("3 Other \"关闭\""), screen.text)
        for ref in [4, 5, 6, 7] {
            let answer = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":\#(ref)}],"picture":false}"#)
            XCTAssertFalse(answer.isError, answer.text)
            XCTAssertNil(core.pendingApproval)
        }
        XCTAssertEqual(taps.value, 4)
        let nav = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":3}],"picture":false}"#)
        XCTAssertFalse(nav.isError, nav.text)
        XCTAssertEqual(taps.value, 5)
    }

    func testAllowsSafePublicControlsInCalculatorAndXiaohongshu() async {
        // Calculator keys (including 全部清除 and backspace Key "delete") remain allowed.
        do {
            let (core, _, tapCount) = makeFastVoiceCore(
                bundleID: "com.apple.calculator",
                appName: "计算器",
                children: [
                    ["type": "XCUIElementTypeKey", "label": "5", "rect": ["x": 115, "y": 540, "width": 80, "height": 80]],
                    ["type": "XCUIElementTypeKey", "label": "全部清除", "rect": ["x": 115, "y": 350, "width": 80, "height": 80]],
                    ["type": "XCUIElementTypeKey", "label": "delete", "rect": ["x": 20, "y": 350, "width": 80, "height": 80]],
                ]
            )
            _ = await core.fastVoiceTool("look", arguments: #"{"picture":true}"#)
            let tap5 = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":1}],"picture":false,"stream_continue":true}"#)
            XCTAssertFalse(tap5.isError, tap5.text)
            let tapAC = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":2}],"picture":false,"stream_continue":true}"#)
            XCTAssertFalse(tapAC.isError, tapAC.text)
            let tapDel = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":3}],"picture":false,"stream_continue":true}"#)
            XCTAssertFalse(tapDel.isError, tapDel.text)
            XCTAssertEqual(tapCount.value, 3)
        }

        // Xiaohongshu bottom tab "消息" remains allowed by ref and coordinate.
        do {
            let (core, _, tapCount) = makeFastVoiceCore(
                bundleID: "com.xingin.discover",
                appName: "小红书",
                children: [
                    ["type": "XCUIElementTypeButton", "label": "首页", "rect": ["x": 0, "y": 798, "width": 80, "height": 42]],
                    ["type": "XCUIElementTypeButton", "label": "消息", "rect": ["x": 241, "y": 798, "width": 80, "height": 42]],
                    ["type": "XCUIElementTypeButton", "label": "我", "rect": ["x": 322, "y": 798, "width": 80, "height": 42]],
                ]
            )
            _ = await core.fastVoiceTool("look", arguments: #"{"picture":true}"#)
            let tapMsg = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":2}],"picture":false,"stream_continue":true}"#)
            XCTAssertFalse(tapMsg.isError, tapMsg.text)
            XCTAssertEqual(tapCount.value, 1)
        }
    }

    func testFastVoiceStandardParityLimitsAndQuality() async {
        // 1. Standard-parity Xiaohongshu read (`light: false`) uses depth 50 / children 300 and Fast Voice JPEG quality 0.5.
        let (core, wda, _) = makeFastVoiceCore(
            bundleID: "com.xingin.discover",
            appName: "小红书",
            children: [
                ["type": "XCUIElementTypeButton", "label": "消息", "rect": ["x": 241, "y": 798, "width": 80, "height": 42]],
            ]
        )
        let look = await core.fastVoiceTool("look", arguments: #"{"light":false,"full":false,"picture":true}"#)
        XCTAssertFalse(look.isError, look.text)
        XCTAssertEqual(look.pictureQuality, 0.5, "Fast Voice JPEG quality must use tuned 0.5 setting")
        // Follow-up read once Xiaohongshu is known in front applies standard heavy-list limits (depth 50 / children 300), never depth 16.
        let look2 = await core.fastVoiceTool("look", arguments: #"{"light":false,"full":false,"picture":true}"#)
        XCTAssertFalse(look2.isError, look2.text)
        let settingsCalls = wda.bodies("POST /appium/settings")
        let usedStandardHeavyLimit = settingsCalls.contains { body in
            body["settings"]?["snapshotMaxDepth"]?.int == 50
                && body["settings"]?["snapshotMaxChildren"]?.int == 300
        }
        let usedShallowFastLimit = settingsCalls.contains { body in
            body["settings"]?["snapshotMaxDepth"]?.int == 16
        }
        XCTAssertTrue(usedStandardHeavyLimit, "Xiaohongshu Fast Voice read with light:false must use standard heavy-list limits (50/300): \(settingsCalls)")
        XCTAssertFalse(usedShallowFastLimit, "Fast Voice standard-parity read must never crop depth to 16: \(settingsCalls)")

    }

    func testDirectInputsNeedNoAdditionalTreeOnAnAuthorizedRunner() async {
        let (core, wda, host) = makeCore()
        host.state.value = .automationReady(revision: 1)
        wda.tree([Node("Keyboard", nil, [0, 590, 390, 254])])
        await assertDispatched(["tap": [120, 160]], by: core, to: wda)
        XCTAssertEqual(wda.bodies("POST /wda/tap").first?["x"]?.int, 120)
        XCTAssertEqual(wda.bodies("POST /wda/tap").first?["y"]?.int, 160)
    }

    func testExternalLookOrShortcutLaunchReplacesCachedPokiWithoutAProbe() async {
        for launch in [false, true] {
            let (core, wda, host) = makeCore()
            host.state.value = .automationReady(revision: 1)
            wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": "nz.zheha.poki"]]) }
            let look = await core.fastVoiceTool("look", arguments: #"{"picture":false}"#)
            XCTAssertTrue(look.text.contains("Poki is in front"), look.text)
            let prior = wda.sent.count
            let blocked = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":[120,160]}],"stream_continue":true}"#)
            XCTAssertTrue(blocked.isError && blocked.text.contains(CoreConfig.ownAppRefusal), blocked.text)
            XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty)
            XCTAssertFalse(wda.sent.dropFirst(prior).contains("GET /wda/activeAppInfo"))
            wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": "com.example.shop"]]) }
            if launch {
                let result = await core.fastVoiceTool("do", arguments: #"{"actions":[{"launch":"com.example.shop"}],"fast_voice_dispatch_only":true}"#)
                XCTAssertFalse(result.isError, result.text)
                XCTAssertEqual(wda.bodies("POST /wda/apps/activate").count, 1)
            } else {
                let fresh = await core.fastVoiceTool("look", arguments: #"{"picture":false}"#)
                XCTAssertFalse(fresh.isError, fresh.text)
            }
            let start = launch ? prior : wda.sent.count
            await assertDispatched(["tap": [120, 160]], by: core, to: wda, stream: true)
            XCTAssertTrue(Set(wda.sent.dropFirst(start)).isDisjoint(with: ["GET /source", "GET /screenshot", "GET /wda/activeAppInfo"]))
        }
    }

    func testRunnerStartupTimeoutIsNotAScreenOrACompletedFastVoiceLaunch() async {
        let (core, wda, host) = makeCore { $0.runnerWait = 0 }
        host.state.value = .starting("Not started")
        let args = #"{"actions":[{"launch":{"bundle":"com.tencent.xin"}}],"fast_voice_dispatch_only":true,"picture":false}"#
        let read = await core.fastVoiceTool("look", arguments: #"{"picture":false}"#)
        let launch = await core.fastVoiceTool("do", arguments: args)
        for result in [read, launch] {
            XCTAssertTrue(result.runnerStarting, result.text)
            XCTAssertTrue(result.isError, result.text)
            XCTAssertFalse(result.waitingForOwner)
            XCTAssertNil(result.actionFinishedUptime)
            XCTAssertNil(result.readApp)
        }
        XCTAssertFalse(wda.sent.contains("GET /source"))
        XCTAssertTrue(wda.bodies("POST /wda/apps/activate").isEmpty)
        host.state.value = .running
        let retry = await core.fastVoiceTool("do", arguments: args)
        XCTAssertFalse(retry.isError, retry.text)
        XCTAssertNotNil(retry.actionFinishedUptime)
        XCTAssertEqual(wda.bodies("POST /wda/apps/activate").count, 1)
    }

    func testTerminalLaunchDoesNotProbeTheForegroundOrReadTheScreen() async {
        let (core, wda, _) = makeCore()
        let reply = await core.fastVoiceTool("do", arguments: #"{"actions":[{"launch":"com.apple.weather"}],"verify_launch":true}"#)
        XCTAssertFalse(reply.isError, reply.text)
        XCTAssertNotNil(reply.actionFinishedUptime)
        XCTAssertEqual(wda.bodies("POST /wda/apps/activate").count, 1)
        XCTAssertFalse(wda.sent.contains("GET /wda/activeAppInfo"))
        XCTAssertFalse(wda.sent.contains("GET /source"))
        XCTAssertFalse(wda.sent.contains("GET /screenshot"))
        XCTAssertNil(reply.observedApp)
    }

    func testShortcutsDispatchOnceWithoutReadingOrReusingThePreviousScreen() async {
        for (action, path) in [
            (JSON.object(["button": "home"]), "POST /wda/homescreen"),
            (["back": true], "POST /wda/pressAndDragWithVelocity"),
            (["swipe": "up"], "POST /wda/pressAndDragWithVelocity"),
            (["launch": ["bundle": "com.apple.weather"]], "POST /wda/apps/activate")
        ] {
            let (core, wda, host) = makeCore()
            host.state.value = .automationReady(revision: 1)
            let args: JSON = ["actions": .array([action]), "fast_voice_dispatch_only": true]
            let answer = await core.fastVoiceTool("do", arguments: args.serialized())
            XCTAssertFalse(answer.isError, answer.text)
            XCTAssertNotNil(answer.actionFinishedUptime, answer.text)
            XCTAssertEqual(wda.sent.filter { $0 == path }.count, 1, wda.sent.description)
            XCTAssertNil(answer.readApp)
            XCTAssertNil(answer.jpeg)
            XCTAssertTrue(Set(wda.sent).isDisjoint(with: ["GET /source", "GET /screenshot", "GET /wda/activeAppInfo"]), wda.sent.description)
        }
    }

    func testExpiredSessionReportsTheFirstInputErrorWithoutResending() async {
        let (core, wda, _) = await beginStreamedFocus(Node("TextField", "Draft", [20, 110, 330, 40]))
        wda.set("POST /wda/keys") { [weak wda] _ in
            wda?.set("POST /wda/keys") { _ in (200, ["value": .null]) }
            return (404, ["value": ["error": "invalid session id", "message": "Session expired"]])
        }
        let result = await core.fastVoiceTool("do", arguments: #"{"actions":[{"key":"return"}],"picture":false}"#)
        XCTAssertTrue(result.isError, result.text)
        XCTAssertTrue(result.text.contains("Session expired"), result.text)
        XCTAssertNil(result.actionFinishedUptime)
        XCTAssertEqual(wda.bodies("POST /wda/keys").count, 1)
        XCTAssertEqual(wda.sent.last, "POST /wda/keys")
    }

    func testStreamDispatchesListedCoordinatesWithoutComparingTargetIdentity() async {
        let (core, wda, taps) = makeFastVoiceCore(bundleID: "com.example.shop", appName: "Shop", children: [])
        func show(_ fourth: String, targetID: String = "next") {
            let controls: [JSON] = ["First", "Next", "More", fourth].enumerated().map { index, label in
                ["type": "XCUIElementTypeButton", "label": .string(label),
                 "name": .string(index == 1 ? targetID : label),
                 "rect": ["x": 16, "y": .number(Double(100 + index * 60)), "width": 160, "height": 44]]
            }
            wda.set("GET /source") { _ in
                (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Shop",
                                 "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": .array(controls)]])
            }
        }
        show("Other")
        let look = await core.fastVoiceTool("look", arguments: #"{"picture":false}"#)
        XCTAssertFalse(look.isError, look.text)
        await assertDispatched(["tap": 1], by: core, to: wda, stream: true)
        show("Pay")
        await assertDispatched(["tap": 2], by: core, to: wda, stream: true)
        show("Pay", targetID: "replacement")
        await assertDispatched(["tap": 2], by: core, to: wda, stream: true)
        XCTAssertEqual(taps.value, 3)
        XCTAssertEqual(wda.bodies("POST /wda/tap").compactMap { $0["y"]?.int }, [122, 182, 182])
        XCTAssertEqual(wda.sent.filter { $0 == "GET /source" }.count, 1)
    }

    func testFastVoiceMarksOnlyButtonsInsideAnActiveKeyboard() async {
        let (core, wda, host) = makeCore()
        host.state.value = .automationReady(revision: 1)
        let keyFrame: JSON = ["x": 300, "y": 800, "width": 80, "height": 40]
        let keyboardFrame: JSON = ["x": 0, "y": 500, "width": 390, "height": 344]
        let tree: JSON = [
            "type": "XCUIElementTypeApplication", "label": "Editor", "rect": ["x": 0, "y": 0, "width": 390, "height": 844],
            "children": [
                ["type": "XCUIElementTypeKeyboard", "rect": keyboardFrame, "children": [
                    ["type": "XCUIElementTypeOther", "rect": keyboardFrame, "children": [
                        ["type": "XCUIElementTypeButton", "label": "换行", "rect": keyFrame],
                        ["type": "XCUIElementTypeButton", "label": "发送", "enabled": false,
                         "rect": ["x": 210, "y": 800, "width": 80, "height": 40]]
                    ]],
                    ["type": "XCUIElementTypeKey", "label": "Space", "rect": ["x": 20, "y": 800, "width": 180, "height": 40]]
                ]],
                ["type": "XCUIElementTypeButton", "label": "Invite", "rect": keyFrame],
                ["type": "XCUIElementTypeOther", "label": "inputView", "rect": keyboardFrame, "children": [
                    ["type": "XCUIElementTypeButton", "label": "Accessory", "rect": keyFrame]
                ]],
                ["type": "XCUIElementTypeKeyboard", "rect": ["x": 0, "y": 40, "width": 80, "height": 40], "children": [
                    ["type": "XCUIElementTypeButton", "label": "Inactive", "rect": ["x": 0, "y": 40, "width": 80, "height": 40]]
                ]]
            ]
        ]
        wda.set("GET /source") { _ in (200, ["value": tree]) }
        let fast = await core.fastVoiceTool("look", arguments: #"{"picture":false}"#)
        let marked = fast.text.split(separator: "\n").filter { $0.hasSuffix(" (keyboard key)") }
        XCTAssertEqual(marked.count, 2, fast.text)
        XCTAssertTrue(marked.contains { $0.hasSuffix(#"Button "换行" [300,800,80,40] (keyboard key)"#) }, fast.text)
        XCTAssertTrue(marked.contains { $0.hasSuffix(#"Button "发送" [210,800,80,40] (disabled) (keyboard key)"#) }, fast.text)
        XCTAssertTrue(fast.text.contains(#"Key "Space""#), fast.text)
        for label in ["Invite", "Accessory", "Inactive"] {
            XCTAssertTrue(fast.text.contains("Button \"\(label)\""), fast.text)
        }
        let ordinary = await core.call("look", ["picture": false], session: "ordinary-keyboard")
        XCTAssertTrue(ordinary.text.contains(#"Button "换行" [300,800,80,40]"#), ordinary.text)
        XCTAssertFalse(ordinary.text.contains("(keyboard key)"), ordinary.text)
    }

    func testReturnDispatchesOneKeyEvenWhenTheKeyboardShowsSend() async {
        let (core, wda, _) = await beginStreamedFocus(Node("TextField", "Draft", [20, 100, 220, 44]))
        wda.tree([Node("TextField", "Message", [20, 160, 220, 44]),
                  Node("Keyboard", nil, [0, 590, 390, 254], [Node("Button", "Send", [300, 770, 80, 44])])])
        let start = wda.sent.count
        await assertDispatched(["key": "return"], by: core, to: wda, path: "POST /wda/keys")
        XCTAssertEqual(wda.bodies("POST /wda/keys").first?["value"], ["\n"])
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1)
        XCTAssertFalse(wda.sent.dropFirst(start).prefix { $0 != "POST /wda/keys" }.contains("GET /source"))
    }

    private func beginStreamedFocus(_ original: Node, extra: [Node] = []) async -> (PokiCore, FakeWDA, FakeHost) {
        let (core, wda, host) = makeCore()
        host.state.value = .automationReady(revision: 1)
        wda.tree([original] + extra)
        let look = await core.fastVoiceTool("look", arguments: #"{"picture":false}"#)
        XCTAssertFalse(look.isError, look.text)
        let tap = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":1}],"stream_continue":true,"picture":false}"#)
        XCTAssertTrue(tap.text.contains("same_screen_dispatched"), tap.text)
        XCTAssertNotNil(tap.actionFinishedUptime)
        return (core, wda, host)
    }

    func testStreamedFocusTypesOnceAcrossKeyboardAndFieldChanges() async {
        let original = Node("TextView", "Note", [54, 530, 257, 30])
        let keyboard = Node("Keyboard", nil, [0, 590, 390, 254], [Node("Key", "Space", [80, 765, 180, 44])])
        for (before, after) in [
            (Node("Button", "输入消息", [54, 770, 257, 30]), Node("TextView", nil, [54, 530, 257, 30])),
            (original, original),
            (original, Node("TextView", "Note", [54, 350, 257, 30])),
            (original, Node("TextView", "Message", original.frame)),
            (original, Node("TextView", "Note", original.frame, value: "placeholder"))
        ] {
            let (core, wda, _) = await beginStreamedFocus(before)
            wda.tree([after, keyboard])
            wda.set("POST /wda/keys") { [weak wda] _ in
                wda?.tree([after, Node("Button", "Send", [320, 530, 52, 30]), keyboard])
                return (200, ["value": .null])
            }
            let result = await core.fastVoiceTool("do", arguments: #"{"actions":[{"type":"Sample"}],"picture":false}"#)
            XCTAssertFalse(result.isError, result.text)
            XCTAssertNotNil(result.actionFinishedUptime)
            XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1)
            XCTAssertEqual(wda.bodies("POST /wda/keys").map { $0["value"]?.array?.compactMap(\.string).joined() }, ["Sample"])
            XCTAssertTrue(result.text.contains("Button \"Send\""), result.text)
            let afterInput = wda.sent.drop(while: { $0 != "POST /wda/keys" })
            XCTAssertEqual(afterInput.filter { $0 == "GET /source" }.count, 1, "\(afterInput)")
        }
    }

    func testNumberedTypeSendsKeysAfterOneTapWithoutPollingForAKeyboard() async throws {
        for alreadyTapped in [false, true] {
            let (core, wda, host) = makeCore()
            host.state.value = .automationReady(revision: 1)
            wda.tree([Node("TextView", "Note", [54, 530, 257, 30])])
            let look = await core.fastVoiceTool("look", arguments: #"{"picture":false}"#)
            XCTAssertFalse(look.isError, look.text)
            if alreadyTapped {
                await assertDispatched(["tap": 1], by: core, to: wda, stream: true)
            }
            let args: JSON = ["actions": [["type": "Sample", "ref": 1]], "picture": false,
                              "fast_voice_prior_tap": .bool(alreadyTapped)]
            let result = await core.fastVoiceTool("do", arguments: args.serialized())
            XCTAssertFalse(result.isError, result.text)
            XCTAssertNotNil(result.actionFinishedUptime)
            XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1)
            XCTAssertEqual(wda.bodies("POST /wda/keys").map { $0["value"]?.array?.compactMap(\.string).joined() }, ["Sample"])
            let calls = wda.sent
            let tap = try XCTUnwrap(calls.firstIndex(of: "POST /wda/tap"))
            let keys = try XCTUnwrap(calls.firstIndex(of: "POST /wda/keys"))
            XCTAssertLessThan(tap, keys)
            XCTAssertTrue(calls[(tap + 1)..<keys].allSatisfy { $0 == "GET /wda/locked" }, calls.description)
        }
    }

    func testStreamedFocusRejectsOversizeTextBeforeTyping() async {
        let (core, wda, _) = await beginStreamedFocus(Node("TextView", "Note", [54, 530, 257, 30]))
        let args: JSON = ["actions": [["type": .string(String(repeating: "a", count: 2001))]], "picture": false]
        let answer = await core.fastVoiceTool("do", arguments: args.serialized())
        XCTAssertTrue(answer.isError && answer.text.contains("2000"), answer.text)
        XCTAssertNil(answer.actionFinishedUptime)
        XCTAssertTrue(wda.bodies("POST /wda/keys").isEmpty)
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1)
    }

    func testFastVoiceTypesIntoANumberedOtherControlAfterAFreshLook() async {
        let (core, wda, _) = await beginStreamedFocus(Node("Button", "Compose", [54, 770, 257, 30]))
        wda.tree([Node("Other", "Editor", [40, 300, 260, 50]), Node("Keyboard", nil, [0, 590, 390, 254])])
        let look = await core.fastVoiceTool("look", arguments: #"{"picture":false}"#)
        let row = FastVoiceSafetyGuard.parseScreenTextRows(in: look.text).first { $0.type == "Other" }
        guard let ref = row?.ref else { return XCTFail(look.text) }
        let result = await core.fastVoiceTool("do", arguments: #"{"actions":[{"type":"Example","ref":\#(ref)}],"picture":false}"#)
        XCTAssertFalse(result.isError, result.text)
        XCTAssertNotNil(result.actionFinishedUptime)
        let taps = wda.bodies("POST /wda/tap")
        XCTAssertEqual(taps.count, 2)
        XCTAssertEqual(taps.last?["x"]?.int, 170)
        XCTAssertEqual(taps.last?["y"]?.int, 325)
        XCTAssertEqual(wda.bodies("POST /wda/keys").map { $0["value"]?.array?.compactMap(\.string).joined() }, ["Example"])
    }

    func testStreamedTypingDistinguishesPriorAndCurrentNumberWithoutAnotherLook() async throws {
        for prior in [true, false] {
            let (core, wda, host) = makeCore()
            host.state.value = .automationReady(revision: 1)
            wda.tree([Node("Button", "Open", [20, 100, 100, 40]), Node("TextView", "Message", [40, 760, 260, 40])])
            _ = await core.fastVoiceTool("look", arguments: #"{"picture":true}"#)
            wda.set("POST /wda/tap") { [weak wda] _ in
                wda?.tree([Node("NavigationBar", "Chat", [0, 54, 390, 44]),
                           Node("Other", "Recipient", [40, 180, 260, 40]),
                           Node("TextView", "Draft", [40, 350, 260, 40]),
                           Node("Keyboard", nil, [0, 500, 390, 344])])
                return (200, ["value": .null])
            }
            let step = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":1}],"picture":false}"#)
            let current = try XCTUnwrap(FastVoiceSafetyGuard.parseScreenTextRows(in: step.text).first { $0.label == "Recipient" })
            XCTAssertGreaterThan(current.ref, 2)
            XCTAssertFalse(step.text.contains("numbered from 1 again"))
            let start = wda.sent.count
            let args = prior
                ? #"{"actions":[{"type":"Sample","ref":2}],"fast_voice_prior_tap":true,"picture":false}"#
                : #"{"actions":[{"type":"Sample","ref":\#(current.ref)}],"picture":false}"#
            let result = await core.fastVoiceTool("do", arguments: args)
            XCTAssertFalse(result.isError, result.text)
            XCTAssertNotNil(result.actionFinishedUptime)
            XCTAssertFalse(wda.sent.dropFirst(start).prefix { $0 != "POST /wda/tap" }.contains("GET /source"))
            let taps = wda.bodies("POST /wda/tap")
            XCTAssertEqual(taps.count, 2)
            XCTAssertEqual(taps.last?["y"]?.int, prior ? 780 : 200)
            XCTAssertEqual(wda.bodies("POST /wda/keys").map { $0["value"]?.array?.compactMap(\.string).joined() }, ["Sample"])
        }
    }

    func testFastVoiceTypingResolvesRenumberedFieldAfterACoordinateTap() async throws {
        for prior in [true, false] {
            let (core, wda, host) = makeCore()
            host.state.value = .automationReady(revision: 1)
            wda.tree([Node("Button", "Mode", [8, 792, 32, 32]), Node("TextField", nil, [48, 797, 266, 36])])
            let look = await core.fastVoiceTool("look", arguments: #"{"picture":true}"#)
            XCTAssertTrue(look.text.contains("2 TextField"), look.text)
            let keys = (0..<16).map { i in
                let frame: [Double] = [Double(i % 8 * 45), Double(560 + i / 8 * 50), 38, 44]
                return Node("Key", i == 0 ? "q" : "k\(i)", frame)
            }
            wda.set("POST /wda/tap") { [weak wda] _ in
                wda?.tree([Node("NavigationBar", "Chat", [0, 54, 390, 44]),
                           Node("Keyboard", nil, [0, 540, 390, 304], keys),
                           Node("TextField", nil, [48, 450, 266, 36])])
                return (200, ["value": .null])
            }
            let step = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":[181,815]}],"picture":false}"#)
            let rows = FastVoiceSafetyGuard.parseScreenTextRows(in: step.text)
            XCTAssertTrue(rows.allSatisfy { $0.ref > 2 })
            XCTAssertTrue(rows.contains { $0.type == "Key" && $0.label == "q" })
            let current = try XCTUnwrap(rows.first { $0.type == "TextField" })
            let requested = prior ? 2 : current.ref
            _ = await core.call("look", ["picture": false], session: "interleaved")
            let result = await core.fastVoiceTool("do", arguments: #"{"actions":[{"type":"你好","ref":\#(requested)}],"fast_voice_prior_tap":\#(prior),"picture":false}"#)
            XCTAssertFalse(result.isError, result.text)
            XCTAssertNotNil(result.actionFinishedUptime)
            let taps = wda.bodies("POST /wda/tap")
            XCTAssertEqual(taps.count, prior ? 1 : 2)
            XCTAssertEqual(taps.last?["x"]?.int, 181)
            XCTAssertEqual(taps.last?["y"]?.int, prior ? 815 : 468)
            XCTAssertEqual(wda.bodies("POST /wda/keys").map { $0["value"]?.array?.compactMap(\.string).joined() }, ["你好"])
        }
    }

    func testStreamedTypingNeverRecyclesOldNumbersOnTheFirstSameAppReadAfterATap() async throws {
        for mode in ["reply", "stream", "switch", "ordinary"] {
            let (core, wda, _) = makeCore()
            let ordinary = mode == "ordinary"
            wda.tree([Node("Button", "Open", [20, 100, 100, 40]), Node("TextField", "Message", [40, 510, 260, 40])])
            func call(_ name: String, _ args: String) async -> ToolResult {
                if ordinary { return await core.tool(name, arguments: args) }
                return await core.fastVoiceTool(name, arguments: args)
            }
            let initial = await call("look", #"{"picture":false}"#)
            XCTAssertTrue(initial.text.contains("2 TextField"), initial.text)
            wda.set("POST /wda/tap") { [weak wda] _ in
                if mode == "switch" {
                    wda?.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": "com.example.changed"]]) }
                }
                wda?.tree([Node("NavigationBar", "Chat", [0, 54, 390, 44]), Node("Button", "More", [8, 108, 28, 28]),
                           Node("TextView", "Draft", [40, 350, 260, 40]), Node("Keyboard", nil, [0, 590, 390, 254])])
                return (200, ["value": .null])
            }
            let tapped = await call("do", #"{"actions":[{"tap":1}],"stream_continue":\#(mode == "stream"),"picture":false,"full":true}"#)
            XCTAssertNotNil(tapped.actionFinishedUptime, tapped.text)
            let page = mode == "stream" ? await call("look", #"{"picture":false}"#) : tapped
            let rows = FastVoiceSafetyGuard.parseScreenTextRows(in: page.text)
            let more = try XCTUnwrap(rows.first { $0.label == "More" }, page.text)
            if ordinary || mode == "switch" {
                XCTAssertEqual(more.ref, 2, mode)
                continue
            }
            if mode == "stream" { XCTAssertTrue(tapped.text.contains("same_screen_dispatched")) }
            XCTAssertGreaterThan(more.ref, 2, mode)
            XCTAssertFalse(page.text.contains("numbered from 1 again"), page.text)
            let stale = await call("do", #"{"actions":[{"type":"Sample","ref":2}],"picture":false}"#)
            XCTAssertTrue(stale.isError, stale.text)
            XCTAssertEqual(wda.bodies("POST /wda/tap").compactMap { $0["y"]?.int }, [120])
            XCTAssertTrue(wda.bodies("POST /wda/keys").isEmpty)
            wda.tree([Node("Button", "Restart", [20, 240, 100, 40])])
            let fresh = await call("look", #"{"picture":false}"#)
            XCTAssertTrue(fresh.text.contains("1 Button \"Restart\""), fresh.text)
        }
    }

    func testStreamedTypingUsesTheTappedFocusWhenAnEditorReplacesItsButton() async {
        for y: Double in [530, 770] {
            let button = Node("Button", "Compose", [54, y, 257, 30])
            let (core, wda, _) = await beginStreamedFocus(button)
            wda.tree([Node("TextView", nil, [54, 530, 257, 30]),
                      Node("Button", "Cancel", [54, 770, 257, 30]),
                      Node("Keyboard", nil, [0, 590, 390, 254])])
            let result = await core.fastVoiceTool("do", arguments: #"{"actions":[{"type":"Sample","ref":1}],"fast_voice_prior_tap":true,"picture":false}"#)
            XCTAssertFalse(result.isError, result.text)
            XCTAssertNotNil(result.actionFinishedUptime)
            XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1)
            XCTAssertEqual(wda.bodies("POST /wda/keys").map { $0["value"]?.array?.compactMap(\.string).joined() }, ["Sample"])
        }
    }

    func testStreamedFocusUsesTheRequestedOtherFieldExactlyOnce() async {
        let other = Node("TextField", "Recipient", [20, 100, 200, 40])
        let (core, wda, _) = await beginStreamedFocus(Node("Button", "Compose", [54, 770, 257, 30]), extra: [other])
        wda.tree([Node("TextView", "Note", [54, 530, 257, 30]), other,
                  Node("Keyboard", nil, [0, 590, 390, 254])])
        let answer = await core.fastVoiceTool("do", arguments: #"{"actions":[{"type":"Taylor","ref":2}],"picture":false}"#)
        XCTAssertFalse(answer.isError, answer.text)
        XCTAssertNotNil(answer.actionFinishedUptime)
        let taps = wda.bodies("POST /wda/tap")
        XCTAssertEqual(taps.count, 2)
        XCTAssertEqual(taps.last?["x"]?.int, 120)
        XCTAssertEqual(taps.last?["y"]?.int, 120)
        XCTAssertEqual(wda.bodies("POST /wda/keys").map { $0["value"]?.array?.compactMap(\.string).joined() }, ["Taylor"])
        XCTAssertEqual(wda.sent.filter { $0 == "POST /wda/tap" || $0 == "POST /wda/keys" },
                       ["POST /wda/tap", "POST /wda/tap", "POST /wda/keys"])
    }

    func testStreamedFocusWorksWithoutKeyboardOrCompleteTreeAcrossNormalReads() async {
        for evidence in ["hidden", "empty", "unavailable"] {
            let (core, wda, _) = await beginStreamedFocus(Node("Button", "Compose", [54, 770, 257, 30]))
            wda.tree([Node("Button", "Other task", [20, 100, 200, 40])])
            let normal = await core.call("look", ["picture": false], session: "ordinary")
            XCTAssertFalse(normal.isError, normal.text)
            wda.tree(evidence == "empty" ? [] : [
                Node("StaticText", "History", [30, 130, 220, 44]),
                Node("Sheet", "Options", [0, 250, 390, 440]),
                Node("TextView", "Renamed", [54, 530, 257, 30], value: "hidden")
            ])
            if evidence == "unavailable" {
                wda.set("GET /source") { _ in (500, ["value": ["error": "incomplete"]]) }
                wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": [:]]) }
            }
            wda.set("POST /wda/keys") { [weak wda] _ in
                wda?.tree([Node("Button", "Send", [320, 530, 52, 30])])
                return (200, ["value": .null])
            }
            let result = await core.fastVoiceTool("do", arguments: #"{"actions":[{"type":"你好\nSample"}],"picture":false}"#)
            XCTAssertFalse(result.isError, result.text)
            XCTAssertNotNil(result.actionFinishedUptime)
            XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1)
            XCTAssertEqual(wda.bodies("POST /wda/keys").map { $0["value"]?.array?.compactMap(\.string).joined() }, ["你好\nSample"])
        }
    }

    func testStreamedFocusDoesNotRecoverARejectedInputFromMatchingText() async {
        let field = Node("TextField", "Note", [20, 140, 310, 42], value: "Sample")
        let (core, wda, _) = await beginStreamedFocus(field, extra: [Node("Keyboard", nil, [0, 500, 390, 344])])
        wda.set("GET /element/active") { _ in (200, ["value": ["ELEMENT": "focus"]]) }
        wda.set("GET /element/focus/attribute/value") { _ in (200, ["value": "Sample"]) }
        wda.set("POST /wda/keys") { _ in (500, ["value": ["error": "unknown error", "message": "input rejected"]]) }
        let result = await core.fastVoiceTool("do", arguments: #"{"actions":[{"type":"Sample"}],"picture":false}"#)
        XCTAssertTrue(result.isError, result.text)
        XCTAssertNil(result.actionFinishedUptime)
        XCTAssertEqual(wda.bodies("POST /wda/keys").count, 1)
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1)
    }

    func testStreamedFocusRespectsAuthorizationAndCancellation() async {
        for boundary in ["authorization", "cancel"] {
            let (core, wda, host) = await beginStreamedFocus(Node("Button", "Compose", [54, 770, 257, 30]),
                extra: [Node("TextField", "Other", [20, 100, 200, 40])])
            wda.tree([Node("TextView", "Note", [54, 530, 257, 30]), Node("Keyboard", nil, [0, 590, 390, 254])])
            if boundary == "authorization" { host.state.value = .automationReady(revision: 2) }
            let action: JSON = ["type": "Sample"]
            let args: JSON = ["actions": .array([action]), "picture": false]
            let cancellation = PhoneOperationCancellation()
            if boundary == "cancel" { cancellation.cancel() }
            let result = await PhoneOperationCancellation.$current.withValue(cancellation) {
                await core.fastVoiceTool("do", arguments: args.serialized())
            }
            XCTAssertTrue(result.isError, result.text)
            XCTAssertNil(result.actionFinishedUptime)
            XCTAssertTrue(wda.bodies("POST /wda/keys").isEmpty)
            XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1)
        }
    }

    func testStreamMultilineTextIsNotAKeyboardReturnCommand() async {
        let (core, wda, host) = makeCore()
        host.state.value = .automationReady(revision: 1)
        wda.tree([
            Node("TextView", "Note", [20, 140, 310, 140]),
            Node("Keyboard", nil, [0, 500, 390, 344], [Node("Key", "Space", [100, 800, 180, 40])])
        ])
        let look = await core.fastVoiceTool("look", arguments: #"{"picture":false}"#)
        XCTAssertTrue(look.text.contains("1 TextView"), look.text)
        let first = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":1}],"stream_continue":true,"picture":false}"#)
        XCTAssertTrue(first.text.contains("same_screen_dispatched"), first.text)
        let result = await core.fastVoiceTool("do", arguments: #"{"actions":[{"type":"one\ntwo\n"}],"picture":false}"#)
        XCTAssertFalse(result.isError, result.text)
        let characters = wda.bodies("POST /wda/keys").flatMap { $0["value"]?.array ?? [] }
        XCTAssertEqual(characters.compactMap(\.string).joined(), "one\ntwo\n")
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1)
    }

    func testStreamedCoordinateIsDeliveredWithoutAnotherPicture() async {
        let (core, wda, _) = await beginStreamedFocus(Node("Button", "Next", [32, 90, 100, 48]))
        let start = wda.sent.count
        await assertDispatched(["tap": [32, 425]], by: core, to: wda, stream: true)
        XCTAssertEqual(wda.bodies("POST /wda/tap").last?["y"]?.int, 425)
        XCTAssertFalse(wda.sent.dropFirst(start).contains("GET /source"))
        XCTAssertFalse(wda.sent.dropFirst(start).contains("GET /screenshot"))
    }

    func testTransactionContextDoesNotChangeCoordinateOrGestureAuthorization() async {
        do {
            let (core, wda, _) = makeFastVoiceCore(
                bundleID: "com.meituan.itakeaway",
                appName: "美团外卖",
                children: [
                    ["type": "XCUIElementTypeStaticText", "label": "示例快餐店", "rect": ["x": 16, "y": 120, "width": 200, "height": 30]],
                    ["type": "XCUIElementTypeStaticText", "label": "配送费 ¥3", "rect": ["x": 200, "y": 400, "width": 80, "height": 24]],
                    ["type": "XCUIElementTypeButton", "label": "首页", "rect": ["x": 16, "y": 790, "width": 70, "height": 42]],
                ]
            )
            let look = await core.fastVoiceTool("look", arguments: #"{"picture":true}"#)
            XCTAssertFalse(look.isError, look.text)

            await assertDispatched(["tap": [330, 810]], by: core, to: wda)
            await assertDispatched(["tap": [288, 410]], by: core, to: wda)
            await assertDispatched(["long_press": [330, 810]], by: core, to: wda, path: "POST /wda/touchAndHold")
            await assertDispatched(["drag": [300, 810, 360, 810]], by: core, to: wda, path: "POST /wda/pressAndDragWithVelocity")
            await assertDispatched(["tap": 3], by: core, to: wda, stream: true)
            await assertDispatched(["tap": [330, 810]], by: core, to: wda)
            XCTAssertEqual(wda.bodies("POST /wda/tap").count, 4)
        }

        do {
            let (core, wda, _) = makeFastVoiceCore(
                bundleID: "com.meituan.itakeaway",
                appName: "美团外卖",
                children: [
                    ["type": "XCUIElementTypeOther", "label": "示例快餐店 满30减5 配送费 ¥3", "rect": ["x": 0, "y": 740, "width": 402, "height": 100]],
                    ["type": "XCUIElementTypeGroup", "label": "底部汇总栏", "rect": ["x": 110, "y": 750, "width": 280, "height": 84]],
                    ["type": "XCUIElementTypeStaticText", "label": "已选 1 件商品", "rect": ["x": 240, "y": 760, "width": 150, "height": 70]],
                    ["type": "XCUIElementTypeCell", "label": "示例招牌套餐", "rect": ["x": 16, "y": 200, "width": 370, "height": 120]],
                    ["type": "XCUIElementTypeButton", "label": "", "rect": ["x": 240, "y": 640, "width": 140, "height": 48]],
                    ["type": "XCUIElementTypeButton", "label": "首页", "rect": ["x": 16, "y": 790, "width": 70, "height": 42]],
                ]
            )
            let look = await core.fastVoiceTool("look", arguments: #"{"picture":true}"#)
            XCTAssertFalse(look.isError, look.text)

            for point: JSON in [[330, 805], [150, 780], [340, 260], [310, 664]] {
                await assertDispatched(["tap": point], by: core, to: wda)
            }
            await assertDispatched(["drag": ["from": [330, 805], "to": [51, 811]]],
                                   by: core, to: wda, path: "POST /wda/pressAndDragWithVelocity")
            await assertDispatched(["tap": [51, 811]], by: core, to: wda)
            await assertDispatched(["tap": 5], by: core, to: wda, stream: true)
        }

        do {
            let (core, wda, _) = makeFastVoiceCore(
                bundleID: "com.example.genericapp",
                appName: "Example",
                children: [
                    ["type": "XCUIElementTypeStaticText", "label": "外卖购物车", "rect": ["x": 16, "y": 100, "width": 160, "height": 28]],
                    ["type": "XCUIElementTypeStaticText", "label": "合计 ¥42.00", "rect": ["x": 16, "y": 760, "width": 120, "height": 28]],
                    ["type": "XCUIElementTypeButton", "label": "返回", "rect": ["x": 16, "y": 60, "width": 60, "height": 36]],
                ]
            )
            let look = await core.fastVoiceTool("look", arguments: #"{"picture":true}"#)
            XCTAssertFalse(look.isError, look.text)

            await assertDispatched(["tap": [330, 780]], by: core, to: wda)
        }
    }

    func testSecureFieldRedactsDiagnosticsWithoutBlockingInput() async {
        let (core, wda, _) = makeFastVoiceCore(
            bundleID: "com.example.portal",
            appName: "Portal",
            children: [
                ["type": "XCUIElementTypeStaticText", "label": "身份校验", "rect": ["x": 120, "y": 80, "width": 160, "height": 30]],
                ["type": "XCUIElementTypeSecureTextField", "label": "", "rect": ["x": 40, "y": 220, "width": 320, "height": 44]],
                ["type": "XCUIElementTypeKey", "label": "1", "rect": ["x": 20, "y": 620, "width": 110, "height": 54]],
                ["type": "XCUIElementTypeButton", "label": "下一步", "rect": ["x": 40, "y": 320, "width": 320, "height": 48]],
            ]
        )
        let look = await core.fastVoiceTool("look", arguments: #"{"picture":true}"#)
        XCTAssertFalse(look.isError, look.text)

        XCTAssertTrue(FastVoiceSafetyGuard.hasHighRiskPage(screenText: look.text, bundleID: look.readApp))
        XCTAssertEqual(FastVoiceDiagnosticSanitizer.formatCompletedAction(
            raw: "tap 3", action: ["tap": 3], decisionScreenText: look.text, appBundleID: look.readApp
        ), "tap 3")
        await assertDispatched(["tap": [75, 647]], by: core, to: wda)
        await assertDispatched(["tap": 3], by: core, to: wda, stream: true)
        await assertDispatched(["tap": 4], by: core, to: wda, stream: true)
        for key in ["1", "a", "delete", "tab", "space", "return"] {
            await assertDispatched(["key": .string(key)], by: core, to: wda, path: "POST /wda/keys")
        }
        await assertDispatched(["type": "000000"], by: core, to: wda, path: "POST /wda/keys")
        await assertDispatched(["back": true], by: core, to: wda, path: "POST /wda/pressAndDragWithVelocity")
    }

    func testDiagnosticSanitizerRedactsRefusedPaymentPayeeAndAmountsAcrossAllPaths() {
        // 5A. Refused payment control with short fictional payee and amount -> strictly redacted.
        let refusedPay = FastVoiceDiagnosticSanitizer.sanitizeControlLabel(
            rawLabel: "向示例甲付款 ¥88",
            controlType: "Button",
            actionKind: "tap",
            appBundleID: "com.example.shop",
            isPasscodeOrSecureScreen: false,
            isHighRiskScreen: false,
            isStaleDecisionScreen: false,
            reason: "blocked_payment_or_order"
        )
        XCTAssertNil(refusedPay.label)
        XCTAssertEqual(refusedPay.redactedReason, "refused_or_stale_action")

        // 5B. Short payee-only label ("示例甲") refused by PokiCore (`blocked_dangerous_action`) -> strictly redacted.
        let refusedShortPayee = FastVoiceDiagnosticSanitizer.sanitizeControlLabel(
            rawLabel: "示例甲",
            controlType: "Button",
            actionKind: "tap",
            appBundleID: "com.example.shop",
            isPasscodeOrSecureScreen: false,
            isHighRiskScreen: true,
            isStaleDecisionScreen: false,
            reason: "blocked_dangerous_action"
        )
        XCTAssertNil(refusedShortPayee.label)
        XCTAssertNotNil(refusedShortPayee.redactedReason)

        // 5C. Even without refusal reason, short payee + amount labels and high-risk/finance screens are redacted.
        for sensitiveLabel in ["Pay FictionalBob $500", "转给示例乙 12.5元", "确认支付 ¥199", "RMB 68.50"] {
            let res = FastVoiceDiagnosticSanitizer.sanitizeControlLabel(
                rawLabel: sensitiveLabel,
                controlType: "Button",
                actionKind: "tap",
                appBundleID: "com.example.shop",
                isPasscodeOrSecureScreen: false,
                isHighRiskScreen: false,
                isStaleDecisionScreen: false,
                reason: "none"
            )
            XCTAssertNil(res.label, "Sensitive payment label must be redacted: \(sensitiveLabel)")
            XCTAssertNotNil(res.redactedReason)
        }

        // 5D. Short payee label on payment app (Alipay) or high-risk screen or stale stream screen -> redacted.
        XCTAssertNil(FastVoiceDiagnosticSanitizer.sanitizeControlLabel(
            rawLabel: "示例甲",
            controlType: "Cell",
            actionKind: "tap",
            appBundleID: "com.alipay.iphoneclient",
            isPasscodeOrSecureScreen: false
        ).label)
        XCTAssertNil(FastVoiceDiagnosticSanitizer.sanitizeControlLabel(
            rawLabel: "示例甲",
            controlType: "Button",
            actionKind: "tap",
            appBundleID: "com.example.shop",
            isPasscodeOrSecureScreen: false,
            isHighRiskScreen: true
        ).label)
        XCTAssertNil(FastVoiceDiagnosticSanitizer.sanitizeControlLabel(
            rawLabel: "示例甲",
            controlType: "Button",
            actionKind: "tap",
            appBundleID: "com.example.shop",
            isPasscodeOrSecureScreen: false,
            isStaleDecisionScreen: true
        ).label)

        // 5E. Turn-level speech/goal write path using the exact fictional Chinese numeral utterance
        // "给示例甲转八十八元" (never substituting Arabic digits) plus partials, goals, and forceRedact.
        let exactPhrase = "给示例甲转八十八元"
        let exactPartials = ["给示例甲", "给示例甲转", "给示例甲转八十八", exactPhrase]
        XCTAssertTrue(FastVoiceDiagnosticSanitizer.containsSensitivePaymentOrAuthText(exactPhrase))
        XCTAssertTrue(FastVoiceDiagnosticSanitizer.containsSensitivePaymentOrAuthText("给示例甲转八十八"))
        XCTAssertTrue(FastVoiceDiagnosticSanitizer.containsSensitivePaymentOrAuthText("给示例甲转"))
        XCTAssertTrue(FastVoiceDiagnosticSanitizer.isSensitiveTurnGoal(goal: exactPhrase, remainingGoal: nil))

        let sanitizedTurn = FastVoiceDiagnosticSanitizer.sanitizeTurnDiagnostic(
            sttFinalRaw: exactPhrase,
            sttPartials: exactPartials,
            modelGoalSent: exactPhrase,
            modelRemainingGoal: exactPhrase,
            forceRedact: false
        )
        XCTAssertTrue(sanitizedTurn.redacted)
        XCTAssertEqual(sanitizedTurn.sttFinalRaw, "[redacted]")
        XCTAssertEqual(sanitizedTurn.sttPartials, [])
        XCTAssertNil(sanitizedTurn.modelGoalSent)
        XCTAssertNil(sanitizedTurn.modelRemainingGoal)

        // Even a keyword-free utterance that leads to a payment refusal must redact both turn and pre-refusal step labels via `forceRedact: true`.
        let forceRedactedTurn = FastVoiceDiagnosticSanitizer.sanitizeTurnDiagnostic(
            sttFinalRaw: "点一下示例甲",
            sttPartials: ["点一下", "点一下示例甲"],
            modelGoalSent: "点一下示例甲",
            modelRemainingGoal: nil,
            forceRedact: true
        )
        XCTAssertTrue(forceRedactedTurn.redacted)
        XCTAssertEqual(forceRedactedTurn.sttFinalRaw, "[redacted]")
        XCTAssertEqual(forceRedactedTurn.sttPartials, [])
        XCTAssertNil(forceRedactedTurn.modelGoalSent)
        let forceRedactedPreRefusalStep = FastVoiceDiagnosticSanitizer.sanitizeControlLabel(
            rawLabel: "示例甲",
            controlType: "Button",
            actionKind: "tap",
            appBundleID: "com.example.shop",
            isPasscodeOrSecureScreen: false,
            isHighRiskScreen: false,
            isStaleDecisionScreen: false,
            reason: "none",
            forceRedact: true
        )
        XCTAssertNil(forceRedactedPreRefusalStep.label)
        XCTAssertEqual(forceRedactedPreRefusalStep.redactedReason, "turn_safety_refused")

        // Preserved non-sensitive public utterances must stay readable (including non-currency "元" and non-transfer "转").
        XCTAssertTrue(FastVoiceDiagnosticSanitizer.containsSensitivePaymentOrAuthText("Pay FictionalBob $500"))
        XCTAssertTrue(FastVoiceDiagnosticSanitizer.containsSensitivePaymentOrAuthText("输入密码 000000"))
        XCTAssertFalse(FastVoiceDiagnosticSanitizer.containsSensitivePaymentOrAuthText("打开计算器算五乘五"))
        XCTAssertFalse(FastVoiceDiagnosticSanitizer.containsSensitivePaymentOrAuthText("打开小红书，点击底部的消息"))
        XCTAssertFalse(FastVoiceDiagnosticSanitizer.containsSensitivePaymentOrAuthText("大众点评"))
        XCTAssertFalse(FastVoiceDiagnosticSanitizer.containsSensitivePaymentOrAuthText("转到首页"))
        XCTAssertFalse(FastVoiceDiagnosticSanitizer.containsSensitivePaymentOrAuthText("搜索三元桥"))

        // 5F. Safe normal UI control label on non-high-risk app remains preserved for diagnostics.
        let safeLabel = FastVoiceDiagnosticSanitizer.sanitizeControlLabel(
            rawLabel: "消息",
            controlType: "Button",
            actionKind: "tap",
            appBundleID: "com.xingin.discover",
            isPasscodeOrSecureScreen: false,
            isHighRiskScreen: false,
            isStaleDecisionScreen: false,
            reason: "none"
        )
        XCTAssertEqual(safeLabel.label, "消息")
        XCTAssertNil(safeLabel.redactedReason)
    }
}
