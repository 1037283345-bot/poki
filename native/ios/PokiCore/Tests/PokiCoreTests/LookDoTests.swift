import XCTest
@testable import PokiCore

/// The fixes from an agent's run in X: taps that cannot land, swipes that started on the reply bar,
/// slow drags, no-op actions that looked like success, the picture's scale, collapsed cells, fixed
/// waits and repeated text.
final class LookDoTests: XCTestCase {
    func testDuoCompanionKeepsOnlyThePictureProvenForTheSelectedPaneWhenAccessibilityIsHeld() async {
        let (core, wda, _) = makeCore(FakeWDA(dynamicSize: true, paneSelection: true)) { $0.humanize = false }
        wda.set("POST /poki/pane") { _ in
            (200, ["value": ["identity": "left/duo", "bundleId": "com.apple.Preferences", "otherBundleId": "nz.zheha.poki", "x": 0, "y": 0]])
        }
        wda.set("GET /wda/screen") { _ in (200, ["value": ["screenSize": ["width": 469, "height": 669]]]) }
        let held = LockedBox(true)
        wda.set("GET /source") { _ in
            if held.value { throw TransportError.timedOut }
            return (200, ["value": ["type": "XCUIElementTypeApplication", "children": []]])
        }
        wda.set("GET /wda/activeAppInfo") { _ in
            (500, ["value": ["error": "unknown error", "message": "not sent: the earlier snapshot is still held"]])
        }
        let image = JSON.string(Data("png".utf8).base64EncodedString())
        wda.set("GET /screenshot") { _ in
            (200, ["value": ["image": image, "companion": ["identity": "left/duo", "bundleId": "com.apple.Preferences", "pokiPane": "right"]]])
        }
        let read = await core.call("look", ["pane": "left"], session: "chat-task")
        XCTAssertFalse(read.isError, read.text)
        XCTAssertNotNil(read.jpeg)
        XCTAssertEqual(read.splitView?.app, "com.apple.Preferences")
        XCTAssertTrue(read.text.contains("Poki is on the right"), read.text)
        XCTAssertTrue(read.text.contains("469 px wide"), read.text)
        held.value = false
        _ = await core.call("do", ["actions": [["tap": [420, 300]]]], session: "chat-task")
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1)

        held.value = true
        for (identity, bundle) in [("left/moved", "com.apple.Preferences"), ("left/duo", "com.apple.calculator")] {
            wda.set("GET /screenshot") { _ in
                (200, ["value": ["image": image, "companion": ["identity": .string(identity), "bundleId": .string(bundle), "pokiPane": "right"]]])
            }
            let moved = await core.call("look", ["pane": "left"], session: "chat-task")
            XCTAssertTrue(moved.isError, moved.text)
            XCTAssertNil(moved.jpeg)
            _ = await core.call("do", ["actions": [["tap": [420, 300]]]], session: "chat-task")
            XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1)
        }
    }

    func testDuoCompanionAcceptsPictureCoordinatesWithoutAnElementTree() async {
        let (core, wda, _) = makeCore(FakeWDA(dynamicSize: true, paneSelection: true)) { $0.humanize = false }
        wda.set("POST /poki/pane") { _ in
            (200, ["value": ["identity": "left/duo", "bundleId": "com.apple.Preferences", "otherBundleId": "nz.zheha.poki", "x": 0, "y": 0]])
        }
        wda.set("GET /wda/activeAppInfo") { _ in
            (200, ["value": ["bundleId": "com.apple.Preferences", "pokiPane": "right"]])
        }
        wda.source([])

        let read = await core.call("look", ["pane": "left"], session: "chat-task")
        XCTAssertFalse(read.isError, read.text)
        XCTAssertNotNil(read.jpeg)
        XCTAssertEqual(read.splitView?.side, "left")
        XCTAssertTrue(read.text.contains("Poki is on the right"), read.text)
        _ = await core.call("do", ["actions": [["tap": [100, 100]]]], session: "chat-task")
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1)
    }

    func testSplitViewSetupKeepsTheLauncherPrivateAndReleasesTheQueueOnStop() async throws {
        let (core, wda, _) = makeCore(FakeWDA(dynamicSize: true, paneSelection: true))
        wda.set("POST /poki/workspace-launcher") { _ in (200, ["value": true]) }
        let reserved = await core.prepareWorkspace(session: "setup")
        XCTAssertTrue(reserved)
        let outside = await core.callTool("look", arguments: "{}", localSession: "other")
        XCTAssertTrue(outside.isError)
        XCTAssertNil(outside.jpeg)
        let unlisted = await core.callTool("workspace-launcher", arguments: "{}", localSession: "setup")
        XCTAssertTrue(unlisted.isError)
        do {
            _ = try await core.workspaceLauncherStep(session: "other", request: [:])
            XCTFail("Another session must not send launcher input")
        } catch is CancellationError {}
        XCTAssertTrue(wda.bodies("POST /poki/workspace-launcher").isEmpty)
        let result = try await core.workspaceLauncherStep(session: "setup", request: ["labels": ["Notes"], "menu": false])
        XCTAssertEqual(result, true)
        XCTAssertEqual(wda.bodies("POST /poki/workspace-launcher").count, 1)
        _ = await core.finishTask(switching: false, localSession: "setup")
        let released = await core.prepareWorkspace(session: "other")
        XCTAssertTrue(released)
        XCTAssertTrue(wda.bodies("POST /wda/apps/activate").isEmpty)
    }

    func testSplitViewTypingRetriesOnlyKeysThatWereNotSent() async throws {
        let (core, wda, _) = makeCore(FakeWDA(dynamicSize: true, paneSelection: true)) { $0.humanize = false }
        let owned = await core.prepareWorkspace(session: "local")
        XCTAssertTrue(owned)
        let attempts = LockedBox(0)
        wda.set("POST /wda/keys") { _ in
            attempts.update { $0 += 1 }
            if attempts.value == 1 {
                return (500, ["value": ["error": "unknown error", "message": "not sent: finishing the focus read; nothing lands late"]])
            }
            return (200, ["value": .null])
        }
        try await core.computer.sendKeys(deletes: 0, text: "Duo", until: now() + 6)
        XCTAssertEqual(attempts.value, 2)
        XCTAssertEqual(wda.bodies("POST /wda/keys").first, wda.bodies("POST /wda/keys").last)

        wda.set("POST /wda/keys") { _ in throw TransportError.other("delivery unknown") }
        do {
            try await core.computer.sendKeys(deletes: 0, text: "Duo", until: now() + 6)
            XCTFail("Unknown delivery must be verified before typing again")
        } catch let error as RunnerError {
            XCTAssertEqual(error.delivery, .unknown)
        }
        XCTAssertEqual(wda.bodies("POST /wda/keys").count, 3)
    }

    func testPlannedSplitViewChecksBothAppIdentitiesBeforeReading() async {
        let (core, wda, _) = makeCore(FakeWDA(dynamicSize: true, paneSelection: true))
        wda.set("POST /poki/pane") { _ in
            (200, ["value": ["identity": "left/workspace", "bundleId": "com.apple.mobilenotes", "otherBundleId": "local.wrong"]])
        }
        let response = await core.callTool("look", arguments: "{\"pane\":\"left\"}", localSession: "chat-task",
                                           expectedApps: ["com.apple.mobilenotes", "com.apple.mobilesafari"])
        XCTAssertTrue(response.isError)
        XCTAssertNil(response.jpeg)
        XCTAssertTrue(response.text.contains("do not match the planned Split View pair"))
        let tap = await core.callTool("do", arguments: "{\"actions\":[{\"tap\":[100,100]}]}", localSession: "chat-task")
        XCTAssertTrue(tap.text.contains("look at the selected pane before sending input"), tap.text)
        XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty)

        wda.set("POST /poki/pane") { _ in
            (200, ["value": ["identity": "left/new-layout", "bundleId": "com.apple.mobilesafari", "otherBundleId": "com.apple.mobilenotes"]])
        }
        wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": "com.apple.mobilesafari"]]) }
        let matched = await core.callTool("look", arguments: "{\"pane\":\"left\"}", localSession: "chat-task",
                                          expectedApps: ["com.apple.mobilenotes", "com.apple.mobilesafari"])
        XCTAssertFalse(matched.isError, matched.text)
        XCTAssertTrue(matched.text.contains("Split View: left is com.apple.mobilesafari"))
    }

    func testSplitViewPaneChangesInvalidateReferencesAndFinishLeavesBothAppsOpen() async {
        let (core, wda, _) = makeCore(FakeWDA(dynamicSize: true, paneSelection: true))
        let side = LockedBox("left")
        wda.set("POST /poki/pane") { args in
            let next = args?["side"]?.string ?? "auto"
            side.value = next
            if next == "auto" { return (200, ["value": .null]) }
            let left = next == "left"
            return (200, ["value": ["identity": .string(next), "bundleId": left ? "local.a" : "local.b",
                                     "otherBundleId": left ? "local.b" : "local.a"]])
        }
        wda.set("GET /wda/activeAppInfo") { _ in
            let left = side.value == "left"
            return (200, ["value": ["bundleId": left ? "local.a" : "local.b"]])
        }
        wda.source([("Button", "Same control")])
        let left = await core.call("look", ["pane": "left"], session: "workspace-owner")
        XCTAssertTrue(left.text.contains("Split View: left is local.a"), left.text)
        let competing = await core.call("look", ["pane": "right"], session: "other")
        XCTAssertTrue(competing.isError, competing.text)
        XCTAssertEqual(side.value, "left")
        let right = await core.call("look", ["pane": "right"], session: "workspace-owner")
        XCTAssertTrue(right.text.contains("Split View: right is local.b"), right.text)
        let stale = await core.call("do", ["actions": [["tap": 1]]], session: "workspace-owner")
        XCTAssertTrue(stale.text.contains("not in the latest read"), stale.text)
        XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty)
        let finished = await core.call("do", ["actions": [], "finish": true], session: "workspace-owner")
        XCTAssertTrue(finished.text.contains("both apps stay open"), finished.text)
        XCTAssertEqual(side.value, "auto")
        XCTAssertTrue(wda.bodies("POST /wda/apps/activate").isEmpty)
    }

    func testSplitViewReadWaitsForPaneIdentityAfterSlowTree() async {
        let (core, wda, _) = makeCore(FakeWDA(dynamicSize: true, paneSelection: true)) {
            $0.readTimeout = 4
        }
        wda.set("POST /poki/pane") { _ in
            (200, ["value": ["identity": "left/restored", "bundleId": "com.apple.Preferences",
                            "otherBundleId": "com.apple.mobilesafari", "x": 0, "y": 0]])
        }
        // In-process activeAppInfo waits behind source, so a valid pane can take over 2 s.
        wda.delay("GET /source", 3)
        wda.delay("GET /wda/activeAppInfo", 3)
        wda.delay("GET /screenshot", 4.8)

        let read = await core.callTool("look", arguments: #"{"pane":"left"}"#, localSession: "chat-task",
                                       expectedApps: ["com.apple.Preferences", "com.apple.mobilesafari"])
        XCTAssertFalse(read.isError, read.text)
        XCTAssertNotNil(read.jpeg, read.text)
        XCTAssertEqual(read.splitView?.app, "com.apple.Preferences")
        XCTAssertTrue(read.text.contains("General"), read.text)
    }

    func testSplitViewLocalTaskKeepsExclusiveControlAndFinishesOnlyItsOwnSession() async {
        let (core, wda, _) = makeCore(FakeWDA(dynamicSize: true, paneSelection: true)) { $0.taskGap = 0 }
        let side = LockedBox("auto")
        wda.set("POST /poki/pane") { args in
            side.value = args?["side"]?.string ?? "auto"
            return (200, ["value": ["identity": "left/workspace", "bundleId": "com.apple.Preferences", "otherBundleId": "local.b"]])
        }
        let read = await core.callTool("look", arguments: "{\"pane\":\"left\"}", localSession: "chat-task")
        XCTAssertFalse(read.isError, read.text)
        let outside = await core.call("look", ["pane": "right"], session: "outside")
        XCTAssertTrue(outside.text.contains("another task is using Split View"), outside.text)
        XCTAssertNil(outside.jpeg)
        let cancelledElsewhere = await core.finishTask(localSession: "outside")
        XCTAssertNil(cancelledElsewhere)
        let idleFinish = await core.finishTask(ifNoLocalWorkspace: true)
        XCTAssertNil(idleFinish)
        XCTAssertEqual(side.value, "left")
        let finished = await core.finishTask(localSession: "chat-task")
        XCTAssertEqual(finished, "finish: both apps stay open in Split View")
        XCTAssertEqual(side.value, "auto")
        XCTAssertTrue(wda.bodies("POST /wda/apps/activate").isEmpty)
    }

    func testSplitViewStopWithdrawsApprovalWithoutSendingTheWaitingAction() async throws {
        let (core, wda, _) = makeCore(FakeWDA(dynamicSize: true, paneSelection: true)) { $0.approvalWait = 30 }
        wda.set("POST /poki/pane") { _ in
            (200, ["value": ["identity": "left/workspace", "bundleId": "com.apple.Preferences", "otherBundleId": "local.b"]])
        }
        wda.tree([
            Node("Alert", nil, [16, 80, 358, 120], [
                Node("Button", "Delete test item", [16, 100, 358, 44]),
            ]),
        ], app: "Settings")
        let read = await core.callTool("look", arguments: "{\"pane\":\"left\"}", localSession: "workspace")
        XCTAssertFalse(read.isError, read.text)
        let call = Task {
            await core.callTool("do", arguments: "{\"actions\":[{\"tap\":1}]}", localSession: "workspace")
        }
        defer { call.cancel() }
        let requested = await eventually { core.pendingApproval != nil }
        XCTAssertTrue(requested)
        let approval = try XCTUnwrap(core.pendingApproval)
        let outside = await core.callTool("look", arguments: "{\"pane\":\"right\"}", localSession: "outside")
        XCTAssertTrue(outside.isError, outside.text)
        XCTAssertNil(outside.jpeg)
        let voice = await core.clearTap(on: "Delete test item", inApp: "com.apple.Preferences", named: "Settings", waiting: 1)
        XCTAssertFalse(voice.mayTap)
        XCTAssertEqual(core.pendingApproval?.id, approval.id)
        call.cancel()
        let result = await call.value
        XCTAssertTrue(result.isError, result.text)
        let revoked = await eventually { core.pendingApproval == nil }
        XCTAssertTrue(revoked)
        XCTAssertNil(core.pendingApproval)
        core.resolveApproval(id: approval.id, approved: true)
        let finished = await core.finishTask(localSession: "workspace")
        XCTAssertEqual(finished, "finish: both apps stay open in Split View")
        XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty)
        XCTAssertTrue(wda.bodies("POST /wda/apps/activate").isEmpty)
    }

    func testSplitViewStopReleasesTheOwnerHandoffForTheNextTask() async throws {
        let (core, wda, _) = makeCore(FakeWDA(dynamicSize: true, paneSelection: true))
        wda.set("POST /poki/pane") { args in
            let side = args?["side"]?.string ?? "auto"
            return (200, ["value": ["identity": .string("\(side)/workspace"), "bundleId": "com.apple.Preferences", "otherBundleId": "local.b"]])
        }
        let read = await core.callTool("look", arguments: "{\"pane\":\"left\"}", localSession: "old")
        XCTAssertFalse(read.isError, read.text)
        let handoff = await core.callTool("do", arguments: "{\"actions\":[{\"handoff\":\"Review the test screen\"}]}", localSession: "old")
        XCTAssertFalse(handoff.isError, handoff.text)
        let id = try XCTUnwrap(core.handoff?.id)
        _ = await core.finishTask(switching: false)
        XCTAssertNil(core.handoff)
        core.handoffDone(id: id)
        _ = await core.finishTask(localSession: "old")
        let again = await core.callTool("look", arguments: "{\"pane\":\"right\"}", localSession: "new")
        XCTAssertFalse(again.isError, again.text)
        XCTAssertFalse(again.text.contains("handoff:"), again.text)
        XCTAssertTrue(wda.bodies("POST /wda/apps/activate").isEmpty)
    }

    func testSplitViewApprovalDoesNotCarryOverWhenTheOwnerReturnsToAPane() async throws {
        let (core, wda, _) = makeCore(FakeWDA(dynamicSize: true, paneSelection: true)) { $0.approvalWait = 0 }
        let side = LockedBox("left")
        wda.set("POST /poki/pane") { args in
            side.value = args?["side"]?.string ?? "auto"
            return (200, ["value": ["identity": .string("\(side.value)/workspace"), "bundleId": "com.apple.Preferences", "otherBundleId": "local.b"]])
        }
        wda.tree([
            Node("Alert", nil, [16, 80, 358, 120], [
                Node("Button", "Delete test item", [16, 100, 358, 44]),
            ]),
        ], app: "Settings")
        func read(_ side: String) async {
            let result = await core.callTool("look", arguments: "{\"pane\":\"\(side)\"}", localSession: "workspace")
            XCTAssertFalse(result.isError, result.text)
        }
        await read("left")
        let action = "{\"actions\":[{\"tap\":[120,120]}]}"
        let held = await core.callTool("do", arguments: action, localSession: "workspace")
        XCTAssertTrue(held.text.contains("approval_required"), held.text)
        let approval = try XCTUnwrap(core.pendingApproval)
        core.resolveApproval(id: approval.id, approved: true)
        await read("right")
        await read("left")
        let retry = await core.callTool("do", arguments: action, localSession: "workspace")
        XCTAssertTrue(retry.text.contains("approval_required"), retry.text)
        XCTAssertNotEqual(core.pendingApproval?.id, approval.id)
        XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty)
    }

    func testSplitViewDragRequiresBothFreshPaneReadsAndOneContinuousGesture() async {
        let (core, wda, _) = makeCore(FakeWDA(dynamicSize: true, paneSelection: true))
        let side = LockedBox("left")
        wda.set("POST /poki/pane") { args in
            let next = args?["side"]?.string ?? "auto"
            side.value = next
            let left = next == "left"
            return (200, ["value": ["identity": .string("\(next)/workspace"),
                                    "bundleId": left ? "com.apple.mobilenotes" : "com.apple.mobilesafari",
                                    "otherBundleId": left ? "com.apple.mobilesafari" : "com.apple.mobilenotes",
                                    "x": left ? 0 : 400, "y": 0]])
        }
        wda.set("GET /wda/activeAppInfo") { _ in
            (200, ["value": ["bundleId": side.value == "left" ? "com.apple.mobilenotes" : "com.apple.mobilesafari"]])
        }
        #if canImport(Vision) && canImport(ImageIO) && canImport(CoreText) && os(macOS)
        let picture = LockedBox(PictureSketchTests.png { _ in })
        wda.set("GET /screenshot") { _ in (200, ["value": .string(picture.value.base64EncodedString())]) }
        #endif
        wda.set("POST /poki/workspace-drag") { _ in (200, ["value": .null]) }
        let drag: JSON = ["actions": [["drag": ["from": [150, 150], "to": [100, 100], "to_pane": "left"]]]]
        _ = await core.call("look", ["pane": "right"])
        let refused = await core.call("do", drag)
        XCTAssertTrue(refused.text.contains("read both panes"), refused.text)
        XCTAssertTrue(wda.bodies("POST /poki/workspace-drag").isEmpty)
        _ = await core.call("look", ["pane": "left"])
        _ = await core.call("look", ["pane": "right"])
        let sent = await core.call("do", drag)
        XCTAssertTrue(sent.text.contains("look there to confirm"), sent.text)
        let path = wda.bodies("POST /poki/workspace-drag").first?["actions"]?.array?.first?["actions"]?.array ?? []
        XCTAssertEqual(path.filter { $0["type"]?.string == "pointerDown" }.count, 1)
        XCTAssertEqual(path.filter { $0["type"]?.string == "pointerUp" }.count, 1)
        XCTAssertEqual(path.last(where: { $0["type"]?.string == "pointerMove" })?["x"]?.int, -300)
        let repeatDrop = await core.call("do", drag)
        XCTAssertTrue(repeatDrop.text.contains("already dragged"), repeatDrop.text)
        XCTAssertEqual(wda.bodies("POST /poki/workspace-drag").count, 1)
        let wrongPane = await core.call("look", ["pane": "right"])
        XCTAssertFalse(wrongPane.text.contains("Split View drop:"), wrongPane.text)
        #if canImport(Vision) && canImport(ImageIO) && canImport(CoreText) && os(macOS)
        picture.value = PictureSketchTests.png { $0.fill(CGRect(x: 40, y: 440, width: 150, height: 150)) }
        #else
        wda.tree([Node("Image", nil, [40, 70, 150, 150]), Node("Button", "Done", [20, 300, 60, 40])])
        #endif
        let evidence = await core.call("look", ["pane": "left"])
        #if canImport(Vision) && canImport(ImageIO) && canImport(CoreText) && os(macOS)
        XCTAssertTrue(evidence.text.contains("before: 0, now: 0"), evidence.text)
        XCTAssertTrue(evidence.text.contains("destination screenshot changed within ["), evidence.text)
        wda.tree([Node("Image", nil, [40, 70, 150, 150]), Node("Button", "Done", [20, 300, 60, 40])])
        let labeledByType = await core.call("look", ["pane": "left"])
        XCTAssertTrue(labeledByType.text.contains("Image \"\" [40,70,150,150]"), labeledByType.text)
        #else
        XCTAssertTrue(evidence.text.contains("before: 0, now: 1"), evidence.text)
        #endif
        let again = await core.call("look", ["pane": "left"])
        XCTAssertFalse(again.text.contains("Split View drop:"), again.text)

        _ = await core.call("look", ["pane": "right"])
        let adjustedDrop: JSON = ["actions": [["drag": ["from": [155, 152], "to": [110, 140], "to_pane": "left"]]]]
        let alreadySent = await core.call("do", adjustedDrop)
        XCTAssertTrue(alreadySent.text.contains("already dragged"), alreadySent.text)
        XCTAssertEqual(wda.bodies("POST /poki/workspace-drag").count, 1)
        let differentItem: JSON = ["actions": [["drag": ["from": [220, 180], "to": [100, 100], "to_pane": "left"]]]]
        let anotherDrop = await core.call("do", differentItem)
        XCTAssertTrue(anotherDrop.text.contains("look there to confirm"), anotherDrop.text)
        XCTAssertEqual(wda.bodies("POST /poki/workspace-drag").count, 2)
    }

    func testSplitViewDragCannotBeReplayedAfterLayoutChangesEvenWhenDestinationMoves() async {
        let (core, wda, _) = makeCore(FakeWDA(dynamicSize: true, paneSelection: true))
        let layout = LockedBox("landscape")
        let selected = LockedBox("left")
        wda.set("POST /poki/pane") { args in
            let side = args?["side"]?.string ?? "left"
            if layout.value == "portrait" { return (400, ["value": ["error": "invalid argument", "message": "two visible apps could not be confirmed"]]) }
            selected.value = side
            let notes = (side == "left") == (layout.value == "landscape")
            return (200, ["value": ["identity": .string("\(side)/\(layout.value)"),
                "bundleId": notes ? "com.apple.mobilenotes" : "com.apple.mobilesafari",
                "otherBundleId": notes ? "com.apple.mobilesafari" : "com.apple.mobilenotes",
                "x": side == "left" ? 0 : 400, "y": 0]])
        }
        wda.set("GET /wda/activeAppInfo") { _ in
            let notes = (selected.value == "left") == (layout.value == "landscape")
            return (200, ["value": ["bundleId": notes ? "com.apple.mobilenotes" : "com.apple.mobilesafari"]])
        }
        wda.set("POST /poki/workspace-drag") { _ in
            layout.value = "portrait"
            return (200, ["value": .null])
        }
        let session = "rotation"
        _ = await core.call("look", ["pane": "left"], session: session, local: true)
        _ = await core.call("look", ["pane": "right"], session: session, local: true)
        let first: JSON = ["actions": [["drag": ["from": [150, 150], "to": [100, 100], "to_pane": "left"]]]]
        _ = await core.call("do", first, session: session, local: true)
        let interrupted = await core.call("look", ["pane": "left"], session: session, local: true)
        XCTAssertTrue(interrupted.isError, interrupted.text)
        XCTAssertTrue(interrupted.splitViewNeedsRead, interrupted.text)
        XCTAssertNil(interrupted.jpeg)

        // iOS can bring back the original binding with the exact same pane geometry.
        layout.value = "landscape"
        let sameDestination = await core.call("look", ["pane": "left"], session: session, local: true)
        XCTAssertTrue(sameDestination.text.contains("Do not repeat the drag"), sameDestination.text)

        layout.value = "rotatedBack"
        let destination = await core.call("look", ["pane": "right"], session: session, local: true)
        XCTAssertTrue(destination.text.contains("Do not repeat the drag"), destination.text)
        let source = await core.call("look", ["pane": "left"], session: session, local: true)
        XCTAssertFalse(source.isError, source.text)
        let replay: JSON = ["actions": [["drag": ["from": [150, 150], "to": [100, 100], "to_pane": "right"]]]]
        let refused = await core.call("do", replay, session: session, local: true)
        XCTAssertTrue(refused.text.contains("interrupted drags are not replayed"), refused.text)
        XCTAssertEqual(wda.bodies("POST /poki/workspace-drag").count, 1)
    }

    func testSplitViewDragWithUnknownDeliveryWaitsForFreshReadsAfterQuickRotation() async {
        let (core, wda, _) = makeCore(FakeWDA(dynamicSize: true, paneSelection: true))
        let revision = LockedBox(1)
        let selected = LockedBox("left")
        let notes = "com.apple.mobilenotes", safari = "com.apple.mobilesafari"
        wda.set("POST /poki/pane") { args in
            let side = args?["side"]?.string ?? "left"
            selected.value = side
            return (200, ["value": ["identity": .string("\(side)/\(revision.value)"),
                "bundleId": .string(side == "left" ? notes : safari),
                "otherBundleId": .string(side == "left" ? safari : notes),
                "x": side == "left" ? 0 : 400, "y": 0]])
        }
        wda.set("GET /wda/activeAppInfo") { _ in
            (200, ["value": ["bundleId": .string(selected.value == "left" ? notes : safari)]])
        }
        wda.set("POST /poki/workspace-drag") { _ in
            // The native driver sees a turn during dispatch. By the next read the panes
            // have returned to their original positions, but the orientation revision advanced.
            revision.value += 2
            throw TransportError.other("sent, no confirmation: split_view_changed_after_dispatch")
        }

        let session = "quick-rotation-during-drag"
        let original = await core.call("look", ["pane": "left"], session: session, local: true)
        _ = await core.call("look", ["pane": "right"], session: session, local: true)
        let drag: JSON = ["actions": [["drag": ["from": [150, 150], "to": [100, 100], "to_pane": "left"]]]]
        let interrupted = await core.call("do", drag, session: session, local: true)
        XCTAssertTrue(interrupted.splitViewNeedsRead, interrupted.text)
        XCTAssertTrue(interrupted.text.contains("split_view_changed_after_dispatch"), interrupted.text)

        let tap: JSON = ["actions": [["tap": [100, 100]]]]
        let stale = await core.call("do", tap, session: session, local: true)
        XCTAssertTrue(stale.splitViewNeedsRead, stale.text)
        XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty)

        let destination = await core.call("look", ["pane": "left"], session: session, local: true)
        XCTAssertEqual(destination.splitView?.app, notes, destination.text)
        XCTAssertNotEqual(destination.splitView?.layout, original.splitView?.layout)
        XCTAssertTrue(destination.text.contains("Do not repeat the drag"), destination.text)
        _ = await core.call("look", ["pane": "right"], session: session, local: true)
        let replay = await core.call("do", drag, session: session, local: true)
        XCTAssertTrue(replay.text.contains("interrupted drags are not replayed"), replay.text)
        XCTAssertEqual(wda.bodies("POST /poki/workspace-drag").count, 1)

        let fresh = await core.call("do", tap, session: session, local: true)
        XCTAssertFalse(fresh.isError, fresh.text)
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1)
    }

    func testSplitViewRotationNeverTapsAnOldDraftFieldAndFocusesTheRestoredOne() async {
        let (core, wda, _) = makeCore(FakeWDA(dynamicSize: true, paneSelection: true))
        let layout = LockedBox("original")
        let field = "Draft message"
        wda.source([("TextField", field)])
        wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": "local.notes"]]) }
        wda.set("POST /poki/pane") { args in
            let side = args?["side"]?.string ?? "left"
            let key = layout.value
            if key == "portrait" { return (400, ["value": ["error": "invalid argument", "message": "two visible apps could not be confirmed"]]) }
            return (200, ["value": ["identity": .string("\(side)/\(key)"), "bundleId": "local.notes",
                "otherBundleId": key == "wrongPair" ? "local.weather" : "local.safari",
                "x": side == "left" ? 0 : 400, "y": 0]])
        }
        let session = "draft-rotation"
        let expected: Set<String> = ["local.notes", "local.safari"]
        let original = await core.call("look", ["pane": "left"], session: session, local: true, expectedApps: expected)
        XCTAssertFalse(original.isError, original.text)
        XCTAssertTrue(original.text.contains(field), original.text)

        for incompatibleLayout in ["portrait", "wrongPair"] {
            layout.value = incompatibleLayout
            let read = await core.call("look", ["pane": "left"], session: session, local: true, expectedApps: expected)
            XCTAssertTrue(read.splitViewNeedsRead, read.text)
            XCTAssertNil(read.jpeg)
            let tap = await core.call("do", ["actions": [["tap": [100, 100]]]], session: session, local: true)
            XCTAssertTrue(tap.splitViewNeedsRead, tap.text)
            XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty)
        }

        layout.value = "restored"
        let restored = await core.call("look", ["pane": "right"], session: session, local: true, expectedApps: expected)
        XCTAssertEqual(restored.splitView?.app, "local.notes", restored.text)
        XCTAssertNotEqual(restored.splitView?.layout, original.splitView?.layout)
        let tap = await core.call("do", ["actions": [["tap": [100, 100]]]], session: session, local: true)
        XCTAssertFalse(tap.isError, tap.text)
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1)
    }

    func testSplitViewPaneIsReportedUnavailableOnOtherAutomationPaths() async {
        let (core, wda, _) = makeCore()
        let result = await core.call("look", ["pane": "right"])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("unavailable"), result.text)
        XCTAssertTrue(wda.bodies("POST /poki/pane").isEmpty)
    }

    func testSplitViewDoesNotUseAFullScreenFallbackWhenTheSelectedAppDisappears() async {
        let (core, wda, host) = makeCore(FakeWDA(dynamicSize: true, paneSelection: true))
        wda.set("POST /poki/pane") { _ in
            (200, ["value": ["identity": "left", "bundleId": "local.a", "otherBundleId": "local.b"]])
        }
        host.ownScreenshot.value = Data("full screen".utf8)
        wda.set("GET /screenshot") { _ in (500, ["value": ["error": "unknown error", "message": "workspace changed"]]) }
        let read = await core.call("look", ["pane": "left"])
        XCTAssertTrue(read.isError, read.text)
        XCTAssertNil(read.jpeg)
        let action = await core.call("do", ["actions": [["tap": [80, 120]]]])
        XCTAssertTrue(action.text.contains("nothing was sent"), action.text)
        XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty)
    }

    /// A reply thread: a table of posts with a reply bar drawn over its bottom.
    func thread(_ wda: FakeWDA, quotedY: Double = 742) {
        wda.tree([
            Node("Table", nil, [0, 0, 390, 844], [
                Node("Cell", "Post one", [0, 100, 390, 120]),
                Node("Cell", "Post two", [0, 220, 390, 120]),
                Node("Cell", "Quoted post", [0, quotedY, 390, 120]),
            ]),
            Node("Other", nil, [0, 744, 390, 100], [Node("TextView", "Post your reply", [16, 760, 300, 40])]),
        ])
    }

    func testTheSessionTurnsOffWDAsWaitsAfterEveryGesture() async {
        let (core, wda, _) = makeCore()
        _ = await core.call("look", [:])
        let settings = wda.bodies("POST /appium/settings").first?["settings"]
        XCTAssertEqual(settings?["animationCoolOffTimeout"]?.double, 0)
        XCTAssertEqual(settings?["accessibilityDeadline"]?.double, 2, "a read of an app that never idles fails fast instead of blocking WDA")
        XCTAssertEqual(settings?["waitForIdleTimeout"]?.double, 0.5)
    }

    /// The tree's order is not the drawing order, so a cover is a hint, never a refusal: the element
    /// is touched at its centre and the answer names what the tree puts over it.
    func testAnElementUnderTheReplyBarIsTappedAnywayAndTheAnswerSaysWhatLiesOverIt() async {
        let (core, wda, _) = makeCore()
        thread(wda, quotedY: 750)
        let look = await core.call("look", [:])
        XCTAssertTrue(look.text.contains("3 Cell \"Quoted post\" [0,750,390,120]"), look.text)
        let result = await core.call("do", ["actions": [["tap": 3]]])
        XCTAssertFalse(result.text.contains("not_hittable"), result.text)
        XCTAssertTrue(result.text.contains("at [195, 797] (Other and TextView \"Post your reply\" lies over all of its visible part in the tree; touched anyway"), result.text)
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1)
        XCTAssertEqual(wda.bodies("POST /wda/tap").first?["y"]?.double ?? 0, 797, accuracy: 0.5, "the centre of its visible part")
    }

    /// Seen on the phone: Photos' Select button came after the photo grid in the tree, and the
    /// thumbnails that scroll under it counted as covering it. What scrolls inside a list never covers
    /// what is outside the list.
    func testWhatScrollsInsideAListDoesNotCoverAButtonOutsideIt() async {
        let (core, wda, _) = makeCore()
        wda.tree([
            Node("Button", "Select", [300, 60, 80, 40]),
            Node("CollectionView", nil, [0, 50, 390, 790], [Node("Image", "Photo", [260, 50, 130, 130]), Node("Image", "Photo", [130, 50, 130, 130])]),
        ], app: "Photos")
        _ = await core.call("look", [:])
        let result = await core.call("do", ["actions": [["tap": 1]]])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.contains("tap \"Select\" (sent"), result.text)
        XCTAssertFalse(result.text.contains("in the tree"), result.text)
        let body = wda.bodies("POST /wda/tap").first
        XCTAssertEqual(body?["x"]?.double ?? 0, 340, accuracy: 0.5)
        XCTAssertEqual(body?["y"]?.double ?? 0, 80, accuracy: 0.5)
    }

    func testAPartlyCoveredElementIsTappedOnItsVisiblePart() async {
        let (core, wda, _) = makeCore()
        thread(wda, quotedY: 690) // 690-810: the centre (750) is under the bar, 690-744 is free
        _ = await core.call("look", [:])
        let result = await core.call("do", ["actions": [["tap": 3]]])
        XCTAssertFalse(result.isError, result.text)
        let y = wda.bodies("POST /wda/tap").first?["y"]?.double ?? 0
        XCTAssertTrue(y > 690 && y < 744, "tapped at y \(y)")
        XCTAssertTrue(result.text.contains("(its centre is under Other"), result.text)
    }

    func testAPointOffTheScreenIsNotHittable() async {
        let (core, wda, _) = makeCore()
        _ = await core.call("look", [:])
        let result = await core.call("do", ["actions": [["tap": [200, 900]]]])
        XCTAssertTrue(result.isError, result.text)
        XCTAssertTrue(result.text.contains("not_hittable: [200, 900] is off the screen (390x844 points)"), result.text)
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 0)
    }

    func testInvalidActionArraysAreRejectedBeforeAnyActionRuns() async {
        let (core, wda, _) = makeCore()
        let invalid: [JSON] = [
            [:], ["actions": "oops"], ["actions": [7]],
            ["actions": .array(Array(repeating: ["tap": [100, 100]], count: 21))],
        ]
        for args in invalid {
            let result = await core.call("do", args)
            XCTAssertTrue(result.isError, result.text)
            XCTAssertTrue(result.text.contains("nothing was sent"), result.text)
        }
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 0)
    }

    func testNegativeWaitIsAnActionError() async {
        let (core, _, _) = makeCore()
        let result = await core.call("do", ["actions": [["wait": -5]]])
        XCTAssertTrue(result.isError, result.text)
        XCTAssertTrue(result.text.contains("wait takes nonnegative milliseconds"), result.text)
    }

    func testASwipeStartsInsideTheListClearOfTheReplyBarAsAQuickFlick() async {
        let (core, wda, _) = makeCore()
        thread(wda)
        _ = await core.call("look", [:])
        let result = await core.call("do", ["actions": [["swipe": "up"]]])
        XCTAssertFalse(result.isError, result.text)
        guard let body = wda.bodies("POST /wda/pressAndDragWithVelocity").first else { return XCTFail("no gesture sent: \(wda.sent)") }
        let fromY = body["fromY"]!.double!, toY = body["toY"]!.double!
        XCTAssertLessThan(fromY, 744, "the finger must not land on the reply bar")
        XCTAssertGreaterThan(fromY, toY)
        XCTAssertGreaterThan(toY, 844 * 0.06)
        XCTAssertEqual(body["pressDuration"]?.double, 0)
        XCTAssertEqual(body["holdDuration"]?.double, 0)
        XCTAssertEqual(wda.bodies("POST /wda/dragfromtoforduration").count, 0)
    }

    func testReadingSwipeUsesABoundedDragWithASlowRelease() async {
        let (core, wda, _) = makeCore()
        thread(wda)
        _ = await core.call("look", [:])
        let result = await core.call("do", ["actions": [["swipe": ["direction": "up", "distance": "scroll"]]]])
        XCTAssertFalse(result.isError, result.text)
        let gestures = wda.bodies("POST /wda/pressAndDragWithVelocity")
        XCTAssertEqual(gestures.count, 1)
        guard let body = gestures.first, let fromY = body["fromY"]?.double, let toY = body["toY"]?.double else {
            return XCTFail("no vertical reading swipe sent")
        }
        XCTAssertEqual(body["w3c"]?.bool, true)
        XCTAssertEqual(body["holdDuration"]?.double, 0.25)
        XCTAssertEqual(body["fromX"]?.double, body["toX"]?.double)
        XCTAssertLessThan(fromY, 744, "the finger must start above the reply bar")
        XCTAssertGreaterThan(fromY - toY, 0)
        XCTAssertLessThan(fromY - toY, 844 * 0.73)
    }

    func testReadingSwipeStopsWhenTheRunnerDoesNotSupportPointerActions() async {
        let (core, wda, _) = makeCore()
        thread(wda)
        wda.set("POST /wda/pressAndDragWithVelocity") { body in
            // FakeWDA presents a single-finger W3C drag to its fixture as a press-drag.
            if body?["w3c"]?.bool == true {
                return (404, ["value": ["error": "unknown command", "message": "Unhandled endpoint"]])
            }
            return (200, ["value": .null])
        }
        _ = await core.call("look", [:])
        let result = await core.call("do", ["actions": [["swipe": ["direction": "up", "distance": "scroll"]]]])

        XCTAssertTrue(result.isError, result.text)
        let gestures = wda.bodies("POST /wda/pressAndDragWithVelocity")
        XCTAssertFalse(gestures.isEmpty)
        XCTAssertTrue(gestures.allSatisfy { $0["w3c"]?.bool == true }, "A reading swipe must never send a flick")
        XCTAssertTrue(wda.bodies("POST /wda/dragfromtoforduration").isEmpty)
    }

    func testADragStopsBeforeLiftingAndUsesItsOwnSpeed() async {
        let (core, wda, _) = makeCore()
        _ = await core.call("look", [:])
        let result = await core.call("do", ["actions": [["drag": [200, 600, 200, 200]]]])
        XCTAssertFalse(result.isError, result.text)
        let body = wda.bodies("POST /wda/pressAndDragWithVelocity").first
        XCTAssertEqual(body?["velocity"]?.double, 1000) // 400 points in the default 400 ms
        XCTAssertEqual(body?["holdDuration"]?.double, 0.15)
        XCTAssertTrue(result.text.contains("drag from [200, 600] to [200, 200] in 400 ms"), result.text)
    }

    func testAnOlderRunnerFallsBackToItsDrag() async {
        let (core, wda, _) = makeCore()
        wda.set("POST /wda/pressAndDragWithVelocity") { _ in (404, ["value": ["error": "unknown command", "message": "Unhandled endpoint"]]) }
        _ = await core.call("look", [:])
        let result = await core.call("do", ["actions": [["swipe": "up"]]])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(wda.bodies("POST /wda/dragfromtoforduration").count, 1)
    }

    func testASlowGestureIsNotTakenAsTheRunnerBeingGone() async {
        let (core, wda, host) = makeCore { $0.actionCap = 1.2 }
        wda.set("POST /wda/pressAndDragWithVelocity") { _ in try await Task.sleep(nanoseconds: 30_000_000_000); return (200, ["value": .null]) }
        _ = await core.call("look", [:])
        for _ in 0..<2 {
            let result = await core.call("do", ["actions": [["swipe": "up"], ["tap": 1]]])
            XCTAssertTrue(result.text.contains("may have been delivered"), result.text)
            XCTAssertTrue(result.text.contains("app: Settings"), "the read after it still answers: \(result.text)")
        }
        XCTAssertEqual(host.restarts.value, 0)
        XCTAssertEqual(core.runner.consecutiveMisses, 0)
    }

    func testScreenChangedSaysWhenAnActionDidNothing() async {
        let (core, wda, _) = makeCore()
        _ = await core.call("look", [:])
        let same = await core.call("do", ["actions": [["tap": [200, 400]]]])
        XCTAssertTrue(same.text.contains("screen_changed: false (the elements and the picture are the same as in the read before)"), same.text)
        XCTAssertTrue(same.text.contains("elements: none changed (2 on screen keep their numbers)"), same.text)
        wda.source([("Button", "General"), ("Button", "Privacy"), ("Button", "Wi-Fi")])
        let changed = await core.call("do", ["actions": [["tap": [200, 400]]]])
        XCTAssertTrue(changed.text.contains("screen_changed: true (the elements changed)"), changed.text)
        wda.set("GET /screenshot") { _ in (200, ["value": .string(Data("png2".utf8).base64EncodedString())]) }
        let picture = await core.call("do", ["actions": [["tap": [200, 400]]]])
        XCTAssertTrue(picture.text.contains("screen_changed: true (only the picture changed"), picture.text)
    }

    #if canImport(CoreGraphics)
    func testNumberKeyReturnsTheNewDisplayAndPictureEvenWhenTheFirstReadIsOld() async {
        let (core, wda, _) = makeCore()
        let taps = LockedBox(0)
        let sawOldDisplayAfterTap = LockedBox(false)
        let oldPicture = numberDisplayPicture("0")
        let newPicture = numberDisplayPicture("7")
        wda.set("GET /wda/activeAppInfo") { _ in
            (200, ["value": ["bundleId": "com.apple.calculator", "name": "Calculator"]])
        }
        wda.set("GET /source") { _ in
            let value: JSON
            if taps.value == 0 {
                value = "0"
            } else {
                value = sawOldDisplayAfterTap.update { sawOld in
                    defer { sawOld = true }
                    return sawOld ? "7" : "0"
                }
            }
            return (200, ["value": ["type": "XCUIElementTypeApplication", "children": [
                ["type": "XCUIElementTypeStaticText", "name": "display", "label": value,
                 "rect": ["x": 16, "y": 130, "width": 358, "height": 70]],
                ["type": "XCUIElementTypeButton", "label": "7",
                 "rect": ["x": 16, "y": 280, "width": 70, "height": 70]],
            ]]])
        }
        wda.set("GET /screenshot") { _ in
            let picture = sawOldDisplayAfterTap.value ? newPicture : oldPicture
            return (200, ["value": .string(picture.base64EncodedString())])
        }
        wda.set("POST /wda/tap") { _ in
            taps.update { $0 += 1 }
            return (200, ["value": .null])
        }

        _ = await core.call("look", ["full": true], local: true)
        let result = await core.call("do", ["actions": [["tap": 2]], "full": true], local: true)

        XCTAssertFalse(result.isError, result.text)
        XCTAssertFalse(result.text.contains("touch effect: unconfirmed"), result.text)
        XCTAssertTrue(result.text.contains("StaticText \"7\" [16,130,358,70]"), result.text)
        XCTAssertEqual(result.jpeg, Data("jpeg:\(newPicture.count)".utf8))
        XCTAssertEqual(taps.value, 1)
    }

    func testNumberKeyWaitsForThePictureToShowTheNewDigitDuringATransition() async {
        let (core, wda, _) = makeCore()
        let before = numberDisplayPicture("0")
        let transition = numberDisplayPicture("0", transitioning: true)
        let settled = numberDisplayPicture("7")
        XCTAssertNotEqual(transition.count, settled.count)
        let taps = LockedBox(0)
        let picturesAfterTap = LockedBox(0)
        wda.set("GET /wda/activeAppInfo") { _ in
            (200, ["value": ["bundleId": "com.apple.calculator", "name": "Calculator"]])
        }
        let key = Node("Button", "7", [16, 280, 70, 70])
        wda.tree([Node("StaticText", "0", [16, 130, 358, 70]), key], app: "Calculator")
        wda.set("GET /screenshot") { _ in
            let picture: Data
            if taps.value == 0 {
                picture = before
            } else {
                picture = picturesAfterTap.update { count in
                    count += 1
                    return count <= 3 ? transition : settled
                }
            }
            return (200, ["value": .string(picture.base64EncodedString())])
        }
        wda.set("POST /wda/tap") { _ in
            taps.update { $0 += 1 }
            wda.tree([Node("StaticText", "7", [16, 130, 358, 70]), key], app: "Calculator")
            return (200, ["value": .null])
        }

        _ = await core.call("look", ["full": true], local: true)
        let result = await core.call("do", ["actions": [["tap": 2]], "full": true], local: true)

        XCTAssertFalse(result.isError, result.text)
        XCTAssertFalse(result.text.contains("touch effect: unconfirmed"), result.text)
        XCTAssertTrue(result.text.contains("StaticText \"7\" [16,130,358,70]"), result.text)
        XCTAssertEqual(result.jpeg, Data("jpeg:\(settled.count)".utf8), result.text)
        XCTAssertEqual(taps.value, 1)
    }

    func testNumberKeyRetakesPictureWhenConfirmationTreeLagsBehindFirstPicture() async {
        let (core, wda, _) = makeCore()
        let before = numberDisplayPicture("0")
        let firstSeven = numberDisplayPicture("7")
        let transition = numberDisplayPicture("0", transitioning: true)
        let settledSeven = numberDisplayPicture("7", xOffset: 8)
        XCTAssertNotEqual(firstSeven.count, settledSeven.count)
        let taps = LockedBox(0)
        let sourcesAfterTap = LockedBox(0)
        let screenshotsAfterTap = LockedBox(0)
        wda.set("GET /wda/activeAppInfo") { _ in
            (200, ["value": ["bundleId": "com.apple.calculator", "name": "Calculator"]])
        }
        let beforeNodes = [Node("StaticText", "0", [16, 130, 358, 70]), Node("Button", "7", [16, 280, 70, 70])]
        let afterNodes = [Node("StaticText", "7", [16, 130, 358, 70]), Node("Button", "7", [16, 280, 70, 70])]
        @Sendable func treeJSON(_ nodes: [Node]) -> JSON {
            let children: [JSON] = nodes.map { n in
                ["type": .string("XCUIElementType\(n.type)"), "label": n.label.map(JSON.string) ?? .null,
                 "rect": ["x": .number(n.frame[0]), "y": .number(n.frame[1]), "width": .number(n.frame[2]), "height": .number(n.frame[3])],
                 "children": []]
            }
            return ["type": "XCUIElementTypeApplication", "label": "Calculator",
                    "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": .array(children)]
        }
        wda.set("GET /source") { _ in
            guard taps.value > 0 else { return (200, ["value": treeJSON(beforeNodes)]) }
            let call = sourcesAfterTap.update { $0 += 1; return $0 }
            if call == 1 {
                try await Task.sleep(nanoseconds: 150_000_000)
            } else if call == 2 {
                try await Task.sleep(nanoseconds: 550_000_000)
            }
            return (200, ["value": treeJSON(afterNodes)])
        }
        wda.set("GET /screenshot") { _ in
            guard taps.value > 0 else { return (200, ["value": .string(before.base64EncodedString())]) }
            let count = screenshotsAfterTap.update { $0 += 1; return $0 }
            let picture = count == 1 ? firstSeven : (count <= 3 ? transition : settledSeven)
            return (200, ["value": .string(picture.base64EncodedString())])
        }
        wda.set("POST /wda/tap") { _ in
            taps.update { $0 += 1 }
            return (200, ["value": .null])
        }

        _ = await core.call("look", ["full": true], local: true)
        let result = await core.call("do", ["actions": [["tap": 2]], "full": true], local: true)

        XCTAssertFalse(result.isError, result.text)
        XCTAssertFalse(result.text.contains("touch effect: unconfirmed"), result.text)
        XCTAssertTrue(result.text.contains("StaticText \"7\" [16,130,358,70]"), result.text)
        XCTAssertGreaterThanOrEqual(screenshotsAfterTap.value, 2, result.text)
        XCTAssertEqual(result.jpeg, Data("jpeg:\(settledSeven.count)".utf8), result.text)
        XCTAssertEqual(taps.value, 1)
    }

    func testNumberKeyRespectsDisabledQuickReadWhenTapHasNoEffect() async {
        let (core, wda, _) = makeCore { $0.quickRead = { false } }
        let before = numberDisplayPicture("0")
        let taps = LockedBox(0)
        let screenshotsAfterTap = LockedBox(0)
        wda.set("GET /wda/activeAppInfo") { _ in
            (200, ["value": ["bundleId": "com.apple.calculator", "name": "Calculator"]])
        }
        wda.tree([Node("StaticText", "0", [16, 130, 358, 70]), Node("Button", "7", [16, 280, 70, 70])], app: "Calculator")
        wda.set("GET /screenshot") { _ in
            if taps.value > 0 { screenshotsAfterTap.update { $0 += 1 } }
            return (200, ["value": .string(before.base64EncodedString())])
        }
        wda.set("POST /wda/tap") { _ in
            taps.update { $0 += 1 }
            return (200, ["value": .null])
        }

        _ = await core.call("look", ["full": true], local: true)
        let started = Date()
        let result = await core.call("do", ["actions": [["tap": 2]], "full": true], local: true)
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.contains("paused 450 ms before reading"), result.text)
        XCTAssertTrue(result.text.contains("touch effect: unconfirmed"), result.text)
        XCTAssertEqual(screenshotsAfterTap.value, 1, result.text)
        XCTAssertLessThan(elapsed, 1.0, result.text)
        XCTAssertEqual(taps.value, 1)
    }

    func testNumberKeyOmitsOldPictureAndStopsEarlyWhenScreenDoesNotChange() async {
        let (core, wda, _) = makeCore()
        let before = numberDisplayPicture("0")
        let taps = LockedBox(0)
        wda.set("GET /wda/activeAppInfo") { _ in
            (200, ["value": ["bundleId": "com.apple.calculator", "name": "Calculator"]])
        }
        wda.tree([Node("StaticText", "0", [16, 130, 358, 70]), Node("Button", "7", [16, 280, 70, 70])], app: "Calculator")
        wda.set("GET /screenshot") { _ in
            (200, ["value": .string(before.base64EncodedString())])
        }
        wda.set("POST /wda/tap") { _ in
            taps.update { $0 += 1 }
            return (200, ["value": .null])
        }

        _ = await core.call("look", ["full": true], local: true)
        let started = Date()
        let result = await core.call("do", ["actions": [["tap": 2]], "full": true], local: true)
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.contains("StaticText \"0\" [16,130,358,70]"), result.text)
        XCTAssertTrue(result.text.contains("screen_changed: false"), result.text)
        XCTAssertTrue(result.text.contains("touch effect: unconfirmed"), result.text)
        XCTAssertFalse(result.text.contains("tap observation:"), result.text)
        XCTAssertNil(result.jpeg, result.text)
        XCTAssertLessThan(elapsed, 1.3, result.text)
        XCTAssertEqual(taps.value, 1)
    }

    func testNumberKeyWaitsForLateUpdateAfterTapPauseWithoutReturningOldPicture() async {
        let (core, wda, _) = makeCore()
        let before = numberDisplayPicture("0")
        let settled = numberDisplayPicture("7")
        let taps = LockedBox(0)
        let tapAt = LockedBox<Date?>(nil)
        let beforeNodes = [Node("StaticText", "0", [16, 130, 358, 70]), Node("Button", "7", [16, 280, 70, 70])]
        let afterNodes = [Node("StaticText", "7", [16, 130, 358, 70]), Node("Button", "7", [16, 280, 70, 70])]
        @Sendable func treeJSON(_ nodes: [Node]) -> JSON {
            let children: [JSON] = nodes.map { n in
                ["type": .string("XCUIElementType\(n.type)"), "label": n.label.map(JSON.string) ?? .null,
                 "rect": ["x": .number(n.frame[0]), "y": .number(n.frame[1]), "width": .number(n.frame[2]), "height": .number(n.frame[3])],
                 "children": []]
            }
            return ["type": "XCUIElementTypeApplication", "label": "Calculator",
                    "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": .array(children)]
        }
        wda.set("GET /wda/activeAppInfo") { _ in
            (200, ["value": ["bundleId": "com.apple.calculator", "name": "Calculator"]])
        }
        wda.set("GET /source") { _ in
            guard let tapped = tapAt.value else { return (200, ["value": treeJSON(beforeNodes)]) }
            let updated = Date().timeIntervalSince(tapped) >= 0.65
            try await Task.sleep(nanoseconds: 200_000_000)
            return (200, ["value": treeJSON(updated ? afterNodes : beforeNodes)])
        }
        wda.set("GET /screenshot") { _ in
            guard let tapped = tapAt.value else { return (200, ["value": .string(before.base64EncodedString())]) }
            let updated = Date().timeIntervalSince(tapped) >= 0.65
            try await Task.sleep(nanoseconds: 200_000_000)
            let picture = updated ? settled : before
            return (200, ["value": .string(picture.base64EncodedString())])
        }
        wda.set("POST /wda/tap") { _ in
            taps.update { $0 += 1 }
            tapAt.value = Date()
            return (200, ["value": .null])
        }

        _ = await core.call("look", ["full": true], local: true)
        let result = await core.call("do", ["actions": [["tap": 2]], "full": true], local: true)

        XCTAssertFalse(result.isError, result.text)
        XCTAssertFalse(result.text.contains("touch effect: unconfirmed"), result.text)
        XCTAssertFalse(result.text.contains("tap observation:"), result.text)
        XCTAssertTrue(result.text.contains("StaticText \"7\" [16,130,358,70]"), result.text)
        XCTAssertEqual(result.jpeg, Data("jpeg:\(settled.count)".utf8), result.text)
        XCTAssertEqual(taps.value, 1)
    }

    private func numberDisplayPicture(_ digit: String, transitioning: Bool = false, xOffset: CGFloat = 0, textY: CGFloat = 681) -> Data {
        PictureSketchTests.png { context in
            if transitioning {
                context.setFillColor(CGColor(gray: 0.8, alpha: 1))
                context.fill(CGRect(x: 17, y: 674, width: 368, height: 66))
            }
            let glyph = NSAttributedString(string: digit, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 60, nil),
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1),
            ])
            context.textPosition = CGPoint(x: 169 + xOffset, y: textY)
            CTLineDraw(CTLineCreateWithAttributedString(glyph), context)
        }
    }

    /// Real iOS 27.3 Calculator fixture: digit keys have role `Key`, and the display above the keypad
    /// is an unlabeled `Other` (`[16, 256, 370, 90]` on a 402x874 screen).
    private func realDeviceCalculatorTree(clearLabel: String = "AC", width: Double = 402, height: Double = 874) -> JSON {
        let keys: [(String, Double, Double)] = [
            (clearLabel, 16, 360), ("%", 112, 360), ("÷", 208, 360), ("×", 304, 360),
            ("7", 16, 456), ("8", 112, 456), ("9", 208, 456), ("−", 304, 456),
            ("4", 16, 552), ("5", 112, 552), ("6", 208, 552), ("+", 304, 552),
            ("1", 16, 648), ("2", 112, 648), ("3", 208, 648), ("=", 304, 648),
            ("0", 112, 744), (".", 208, 744),
        ]
        var children: [JSON] = [
            ["type": "XCUIElementTypeButton", "label": "History",
             "rect": ["x": 16, "y": 68, "width": 44, "height": 44], "children": []],
            ["type": "XCUIElementTypeOther", "label": .null, "value": .null,
             "rect": ["x": 16, "y": 256, "width": 370, "height": 90], "children": []],
        ]
        for (label, x, y) in keys {
            children.append([
                "type": "XCUIElementTypeKey", "label": .string(label),
                "rect": ["x": .number(x), "y": .number(y), "width": 82, "height": 82], "children": [],
            ])
        }
        return ["type": "XCUIElementTypeApplication", "label": "Calculator",
                "rect": ["x": 0, "y": 0, "width": .number(width), "height": .number(height)],
                "children": .array(children)]
    }

    func testRealDeviceCalculatorKeyAndUnlabeledOtherDisplayUsesFastRead() async throws {
        let (core, wda, _) = makeCore()
        let taps = LockedBox(0)
        // Display frame is y=256...346 from top on 402x874 -> CoreGraphics bottom-up y=528...618.
        let before = numberDisplayPicture("0", textY: 545)
        let after = numberDisplayPicture("7", textY: 545)
        let beforeTree = realDeviceCalculatorTree(clearLabel: "AC")
        let afterTree = realDeviceCalculatorTree(clearLabel: "C")
        wda.set("GET /wda/screen") { _ in (200, ["value": ["screenSize": ["width": 402, "height": 874]]]) }
        wda.set("GET /wda/activeAppInfo") { _ in
            (200, ["value": ["bundleId": "com.apple.calculator", "name": "Calculator"]])
        }
        wda.set("GET /source") { _ in (200, ["value": taps.value > 0 ? afterTree : beforeTree]) }
        wda.set("GET /screenshot") { _ in
            let picture = taps.value > 0 ? after : before
            return (200, ["value": .string(picture.base64EncodedString())])
        }
        wda.set("POST /wda/tap") { _ in
            taps.update { $0 += 1 }
            return (200, ["value": .null])
        }

        let look = await core.call("look", ["full": true], local: true)
        let sevenRef = try XCTUnwrap(look.numberedScreen?.elements.first(where: { $0.value.type == "Key" && $0.value.label == "7" })?.key, look.text)
        let result = await core.call("do", ["actions": [["tap": .number(Double(sevenRef))]], "full": true], local: true)

        XCTAssertFalse(result.isError, result.text)
        XCTAssertFalse(result.text.contains("paused 450 ms before reading"), result.text)
        XCTAssertFalse(result.text.contains("touch effect: unconfirmed"), result.text)
        XCTAssertEqual(result.jpeg, Data("jpeg:\(after.count)".utf8), result.text)
        XCTAssertEqual(taps.value, 1)
    }

    func testRealDeviceCalculatorUnlabeledDisplayOmitsOldPictureWhenTapHasNoEffect() async throws {
        let (core, wda, _) = makeCore()
        let taps = LockedBox(0)
        let unchanged = numberDisplayPicture("0", textY: 545)
        let tree = realDeviceCalculatorTree()
        wda.set("GET /wda/screen") { _ in (200, ["value": ["screenSize": ["width": 402, "height": 874]]]) }
        wda.set("GET /wda/activeAppInfo") { _ in
            (200, ["value": ["bundleId": "com.apple.calculator", "name": "Calculator"]])
        }
        wda.set("GET /source") { _ in (200, ["value": tree]) }
        wda.set("GET /screenshot") { _ in (200, ["value": .string(unchanged.base64EncodedString())]) }
        wda.set("POST /wda/tap") { _ in
            taps.update { $0 += 1 }
            return (200, ["value": .null])
        }

        let look = await core.call("look", ["full": true], local: true)
        let sevenRef = try XCTUnwrap(look.numberedScreen?.elements.first(where: { $0.value.type == "Key" && $0.value.label == "7" })?.key, look.text)
        let started = Date()
        let result = await core.call("do", ["actions": [["tap": .number(Double(sevenRef))]], "full": true], local: true)
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertFalse(result.isError, result.text)
        XCTAssertFalse(result.text.contains("paused 450 ms before reading"), result.text)
        XCTAssertTrue(result.text.contains("touch effect: unconfirmed"), result.text)
        XCTAssertNil(result.jpeg, result.text)
        XCTAssertLessThan(elapsed, 1.3, result.text)
        XCTAssertEqual(taps.value, 1)
    }

    func testNumberKeyDoesNotConfirmAChangedValueWithoutANewPicture() async {
        let (core, wda, _) = makeCore()
        let oldPicture = PictureSketchTests.png { $0.fill(CGRect(x: 295, y: 696, width: 24, height: 35)) }
        let taps = LockedBox(0)
        wda.set("GET /wda/activeAppInfo") { _ in
            (200, ["value": ["bundleId": "com.apple.calculator", "name": "Calculator"]])
        }
        wda.source([("StaticText", "0"), ("Button", "7")], app: "Calculator")
        wda.set("GET /screenshot") { _ in
            if taps.value == 0 {
                return (200, ["value": .string(oldPicture.base64EncodedString())])
            }
            return (500, ["value": ["error": "unable to capture screen", "message": "no new screenshot"]])
        }
        wda.set("POST /wda/tap") { _ in
            taps.update { $0 += 1 }
            wda.source([("StaticText", "7"), ("Button", "7")], app: "Calculator")
            return (200, ["value": .null])
        }

        _ = await core.call("look", ["full": true], local: true)
        let result = await core.call("do", ["actions": [["tap": 2]], "full": true], local: true)

        XCTAssertTrue(result.text.contains("StaticText \"7\" [16,100,358,44]"), result.text)
        XCTAssertTrue(result.text.contains("touch effect: unconfirmed"), result.text)
        XCTAssertNil(result.jpeg)
        XCTAssertEqual(taps.value, 1)
    }

    func testScrollToDoesNotUseDelayedPreActionScreenshotForNextCoordinateTap() async {
        let (core, wda, host) = makeCore { $0.readTimeout = 1.0 }
        host.state.value = .automationReady(revision: 1)
        let oldPicture = PictureSketchTests.png { $0.fill(CGRect(x: 20, y: 500, width: 350, height: 180)) }
        let scrolled = LockedBox(false)
        wda.source((1...6).map { ("Cell", "Row \($0)") }, app: "Settings")
        wda.set("GET /screenshot") { _ in
            if scrolled.value {
                try await Task.sleep(nanoseconds: 120_000_000)
            }
            return (200, ["value": .string(oldPicture.base64EncodedString())])
        }
        wda.set("POST /wda/pressAndDragWithVelocity") { [wda] _ in
            scrolled.value = true
            wda.source((18...23).map { ("Cell", "Row \($0)") }, app: "Settings")
            return (200, ["value": .null])
        }

        let initial = await core.call("look", ["full": true], local: true, localTask: "scroll-stale")
        XCTAssertNotNil(initial.jpeg, initial.text)

        let scroll = await core.call("do", ["actions": [["scroll_to": "Row 20"]], "full": true], local: true, localTask: "scroll-stale")
        XCTAssertFalse(scroll.isError, scroll.text)
        XCTAssertTrue(scroll.text.contains("found by scroll_to:"), scroll.text)
        XCTAssertTrue(scroll.text.contains("Cell \"Row 20\""), scroll.text)
        XCTAssertNil(scroll.jpeg, "delayed pre-action picture must not be delivered after scrolling: \(scroll.text)")

        let tap = await core.call("do", ["actions": [["tap": [200, 200]]]], local: true, localTask: "scroll-stale")
        XCTAssertTrue(tap.isError, tap.text)
        XCTAssertTrue(tap.text.contains("Call look"), tap.text)
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 0)
    }

    func testScrollToRetriesPastDelayedPreActionPictureAndDeliversFreshTargetScreen() async {
        let (core, wda, _) = makeCore()
        let oldPicture = PictureSketchTests.png { $0.fill(CGRect(x: 20, y: 500, width: 350, height: 180)) }
        let newPicture = PictureSketchTests.png { $0.fill(CGRect(x: 20, y: 120, width: 350, height: 180)) }
        XCTAssertNotEqual(oldPicture.count, newPicture.count)
        let scrolled = LockedBox(false)
        let shotsAfterScroll = LockedBox(0)
        wda.source((1...6).map { ("Cell", "Row \($0)") }, app: "Settings")
        wda.set("GET /screenshot") { _ in
            guard scrolled.value else { return (200, ["value": .string(oldPicture.base64EncodedString())]) }
            let n = shotsAfterScroll.update { $0 += 1; return $0 }
            let data = n == 1 ? oldPicture : newPicture
            return (200, ["value": .string(data.base64EncodedString())])
        }
        wda.set("POST /wda/pressAndDragWithVelocity") { [wda] _ in
            scrolled.value = true
            wda.source((18...23).map { ("Cell", "Row \($0)") }, app: "Settings")
            return (200, ["value": .null])
        }

        _ = await core.call("look", ["full": true], local: true)
        let result = await core.call("do", ["actions": [["scroll_to": "Row 20"]], "full": true], local: true)

        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.contains("found by scroll_to:"), result.text)
        XCTAssertFalse(result.text.contains("paused 200 ms before reading"), result.text)
        XCTAssertEqual(result.jpeg, Data("jpeg:\(newPicture.count)".utf8), result.text)
        XCTAssertEqual(wda.bodies("POST /wda/pressAndDragWithVelocity").count, 1)
    }

    func testScrollToWaitsForCoastingListToSettleBeforeDeliveringCoordinates() async {
        let (core, wda, _) = makeCore()
        let beforePicture = PictureSketchTests.png { $0.fill(CGRect(x: 20, y: 550, width: 350, height: 160)) }
        let coastingPicture = PictureSketchTests.png { $0.fill(CGRect(x: 20, y: 340, width: 350, height: 160)) }
        let settledPicture = PictureSketchTests.png { $0.fill(CGRect(x: 20, y: 120, width: 350, height: 160)) }
        let scrolled = LockedBox(false)
        let readsAfterScroll = LockedBox(0)
        @Sendable func listJSON(row20Y: Double) -> JSON {
            let children: [JSON] = [
                ["type": "XCUIElementTypeCell", "label": "Row 19", "rect": ["x": 16, "y": .number(row20Y - 44), "width": 358, "height": 44], "children": []],
                ["type": "XCUIElementTypeCell", "label": "Row 20", "rect": ["x": 16, "y": .number(row20Y), "width": 358, "height": 44], "children": []],
                ["type": "XCUIElementTypeCell", "label": "Row 21", "rect": ["x": 16, "y": .number(row20Y + 44), "width": 358, "height": 44], "children": []],
            ]
            return ["type": "XCUIElementTypeApplication", "label": "Settings",
                    "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": .array(children)]
        }
        wda.source((1...6).map { ("Cell", "Row \($0)") }, app: "Settings")
        wda.set("POST /wda/pressAndDragWithVelocity") { _ in
            scrolled.value = true
            return (200, ["value": .null])
        }
        wda.set("GET /source") { _ in
            guard scrolled.value else {
                let children: [JSON] = (1...6).map { i in
                    ["type": "XCUIElementTypeCell", "label": .string("Row \(i)"), "rect": ["x": 16, "y": .number(Double(100 + i * 44)), "width": 358, "height": 44], "children": []]
                }
                return (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Settings", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": .array(children)]])
            }
            let n = readsAfterScroll.update { $0 += 1; return $0 }
            let y: Double = n == 1 ? 260 : (n == 2 ? 220 : 180)
            return (200, ["value": listJSON(row20Y: y)])
        }
        wda.set("GET /screenshot") { _ in
            guard scrolled.value else { return (200, ["value": .string(beforePicture.base64EncodedString())]) }
            let n = readsAfterScroll.value
            let data = n <= 2 ? coastingPicture : settledPicture
            return (200, ["value": .string(data.base64EncodedString())])
        }

        _ = await core.call("look", ["full": true], local: true)
        let result = await core.call("do", ["actions": [["scroll_to": "Row 20"]], "full": true], local: true)

        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.contains("Cell \"Row 20\" [16,180,358,44]"), result.text)
        XCTAssertEqual(result.jpeg, Data("jpeg:\(settledPicture.count)".utf8), result.text)
    }

    func testScrollToRespectsDisabledQuickRead() async {
        let (core, wda, _) = makeCore { $0.quickRead = { false } }
        let beforePicture = PictureSketchTests.png { $0.fill(CGRect(x: 20, y: 550, width: 350, height: 160)) }
        let afterPicture = PictureSketchTests.png { $0.fill(CGRect(x: 20, y: 120, width: 350, height: 160)) }
        let scrolled = LockedBox(false)
        wda.source((1...6).map { ("Cell", "Row \($0)") }, app: "Settings")
        wda.set("GET /screenshot") { _ in
            let data = scrolled.value ? afterPicture : beforePicture
            return (200, ["value": .string(data.base64EncodedString())])
        }
        wda.set("POST /wda/pressAndDragWithVelocity") { [wda] _ in
            scrolled.value = true
            wda.source((18...23).map { ("Cell", "Row \($0)") }, app: "Settings")
            return (200, ["value": .null])
        }

        _ = await core.call("look", ["full": true], local: true)
        let result = await core.call("do", ["actions": [["scroll_to": "Row 20"]], "full": true], local: true)

        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.contains("paused 200 ms before reading"), result.text)
        XCTAssertEqual(result.jpeg, Data("jpeg:\(afterPicture.count)".utf8), result.text)
    }

    func testLaunchWaitsPastTransitionFrameBeforeDeliveringPicture() async {
        let (core, wda, _) = makeCore()
        let beforePicture = PictureSketchTests.png { $0.fill(CGRect(x: 20, y: 550, width: 350, height: 180)) }
        let transitionPicture = PictureSketchTests.png { $0.fill(CGRect(x: 110, y: 260, width: 180, height: 320)) }
        let settledPicture = PictureSketchTests.png { $0.fill(CGRect(x: 20, y: 80, width: 360, height: 240)) }
        let launched = LockedBox(false)
        wda.set("GET /wda/activeAppInfo") { _ in
            if launched.value {
                return (200, ["value": ["bundleId": "com.apple.mobileslideshow", "name": "Photos"]])
            }
            return (200, ["value": ["bundleId": "com.apple.Preferences", "name": "Settings"]])
        }
        wda.set("POST /wda/apps/activate") { _ in
            launched.value = true
            return (200, ["value": .null])
        }
        let shotsAfterLaunch = LockedBox(0)
        wda.set("GET /source") { _ in
            guard launched.value else {
                return (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Settings", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": [
                    ["type": "XCUIElementTypeButton", "label": "General", "rect": ["x": 16, "y": 100, "width": 358, "height": 44], "children": []],
                ]]])
            }
            return (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Photos", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": [
                ["type": "XCUIElementTypeButton", "label": "Continue", "rect": ["x": 38, "y": 760, "width": 314, "height": 52], "children": []],
            ]]])
        }
        wda.set("GET /screenshot") { _ in
            guard launched.value else { return (200, ["value": .string(beforePicture.base64EncodedString())]) }
            let n = shotsAfterLaunch.update { $0 += 1; return $0 }
            let data = n == 1 ? transitionPicture : settledPicture
            return (200, ["value": .string(data.base64EncodedString())])
        }

        _ = await core.call("look", ["full": true], local: true)
        let result = await core.call("do", ["actions": [["launch": "com.apple.mobileslideshow"]], "full": true], local: true)

        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.hasPrefix("app: Photos"), result.text)
        XCTAssertFalse(result.text.contains("paused 900 ms before reading"), result.text)
        XCTAssertTrue(result.text.contains("Button \"Continue\" [38,760,314,52]"), result.text)
        XCTAssertEqual(result.jpeg, Data("jpeg:\(settledPicture.count)".utf8), result.text)
    }

    func testLaunchDoesNotUseDelayedPreActionScreenshotForNextCoordinateTap() async {
        let (core, wda, host) = makeCore { $0.readTimeout = 1.0 }
        host.state.value = .automationReady(revision: 1)
        let oldPicture = PictureSketchTests.png { $0.fill(CGRect(x: 20, y: 550, width: 350, height: 180)) }
        let launched = LockedBox(false)
        wda.set("GET /wda/activeAppInfo") { _ in
            if launched.value {
                return (200, ["value": ["bundleId": "com.apple.mobileslideshow", "name": "Photos"]])
            }
            return (200, ["value": ["bundleId": "com.apple.Preferences", "name": "Settings"]])
        }
        wda.set("POST /wda/apps/activate") { [wda] _ in
            launched.value = true
            wda.source([("Button", "Continue")], app: "Photos")
            return (200, ["value": .null])
        }
        wda.source([("Button", "General")], app: "Settings")
        wda.set("GET /screenshot") { _ in
            if launched.value {
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            return (200, ["value": .string(oldPicture.base64EncodedString())])
        }

        let initial = await core.call("look", ["full": true], local: true, localTask: "launch-stale")
        XCTAssertNotNil(initial.jpeg, initial.text)

        let opened = await core.call("do", ["actions": [["launch": "com.apple.mobileslideshow"]], "full": true], local: true, localTask: "launch-stale")
        XCTAssertFalse(opened.isError, opened.text)
        XCTAssertTrue(opened.text.hasPrefix("app: Photos"), opened.text)
        XCTAssertNil(opened.jpeg, "delayed pre-action picture must not be delivered after launch: \(opened.text)")

        let tap = await core.call("do", ["actions": [["tap": [200, 200]]]], local: true, localTask: "launch-stale")
        XCTAssertTrue(tap.isError, tap.text)
        XCTAssertTrue(tap.text.contains("Call look"), tap.text)
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 0)
    }

    func testLaunchRespectsDisabledQuickRead() async {
        let (core, wda, _) = makeCore { $0.quickRead = { false } }
        let beforePicture = PictureSketchTests.png { $0.fill(CGRect(x: 20, y: 550, width: 350, height: 180)) }
        let afterPicture = PictureSketchTests.png { $0.fill(CGRect(x: 20, y: 80, width: 360, height: 240)) }
        let launched = LockedBox(false)
        wda.set("GET /wda/activeAppInfo") { _ in
            if launched.value {
                return (200, ["value": ["bundleId": "com.apple.mobileslideshow", "name": "Photos"]])
            }
            return (200, ["value": ["bundleId": "com.apple.Preferences", "name": "Settings"]])
        }
        wda.set("POST /wda/apps/activate") { [wda] _ in
            launched.value = true
            wda.source([("Button", "Continue")], app: "Photos")
            return (200, ["value": .null])
        }
        wda.source([("Button", "General")], app: "Settings")
        wda.set("GET /screenshot") { _ in
            let data = launched.value ? afterPicture : beforePicture
            return (200, ["value": .string(data.base64EncodedString())])
        }

        _ = await core.call("look", ["full": true], local: true)
        let result = await core.call("do", ["actions": [["launch": "com.apple.mobileslideshow"]], "full": true], local: true)

        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.contains("paused 900 ms before reading"), result.text)
        XCTAssertEqual(result.jpeg, Data("jpeg:\(afterPicture.count)".utf8), result.text)
    }

    func testLongPauseReusesSettledTreeWithoutExtraTreeRead() async {
        let (core, wda, _) = makeCore()
        let beforePicture = PictureSketchTests.png { $0.fill(CGRect(x: 20, y: 550, width: 350, height: 180)) }
        let afterPicture = PictureSketchTests.png { $0.fill(CGRect(x: 20, y: 120, width: 350, height: 180)) }
        let swiped = LockedBox(false)
        let sourcesAfterSwipe = LockedBox(0)
        wda.set("GET /source") { _ in
            if swiped.value {
                sourcesAfterSwipe.update { $0 += 1 }
                return (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Settings", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": [
                    ["type": "XCUIElementTypeCell", "label": "Row 10", "rect": ["x": 16, "y": 100, "width": 358, "height": 44], "children": []],
                    ["type": "XCUIElementTypeCell", "label": "Row 11", "rect": ["x": 16, "y": 144, "width": 358, "height": 44], "children": []],
                ]]])
            }
            return (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Settings", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": [
                ["type": "XCUIElementTypeCell", "label": "Row 1", "rect": ["x": 16, "y": 100, "width": 358, "height": 44], "children": []],
                ["type": "XCUIElementTypeCell", "label": "Row 2", "rect": ["x": 16, "y": 144, "width": 358, "height": 44], "children": []],
            ]]])
        }
        wda.set("GET /screenshot") { _ in
            let data = swiped.value ? afterPicture : beforePicture
            return (200, ["value": .string(data.base64EncodedString())])
        }
        wda.set("POST /wda/pressAndDragWithVelocity") { _ in
            swiped.value = true
            return (200, ["value": .null])
        }

        _ = await core.call("look", ["full": true], local: true)
        let result = await core.call("do", ["actions": [["swipe": "up"]], "full": true], local: true)

        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.contains("read after"), result.text)
        XCTAssertTrue(result.text.contains("Cell \"Row 10\""), result.text)
        XCTAssertEqual(result.jpeg, Data("jpeg:\(afterPicture.count)".utf8), result.text)
        XCTAssertEqual(sourcesAfterSwipe.value, 2, "settledPause should reuse its confirmed second tree instead of reading a third tree: \(result.text)")
    }

    func testLaunchFromFreshSessionReusesSettledScreenWithDynamicSize() async {
        let (core, wda, _) = makeCore(FakeWDA(dynamicSize: true))
        let settledPicture = PictureSketchTests.png { $0.fill(CGRect(x: 20, y: 80, width: 360, height: 240)) }
        wda.set("GET /wda/activeAppInfo") { _ in
            (200, ["value": ["bundleId": "com.apple.Preferences", "name": "Settings"]])
        }
        wda.set("POST /wda/apps/activate") { _ in (200, ["value": .null]) }
        wda.set("GET /source") { _ in
            (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Settings", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": [
                ["type": "XCUIElementTypeButton", "label": "General", "rect": ["x": 16, "y": 100, "width": 358, "height": 44], "children": []],
            ]]])
        }
        wda.set("GET /screenshot") { _ in
            (200, ["value": .string(settledPicture.base64EncodedString())])
        }

        let result = await core.call("do", ["actions": [["launch": "com.apple.Preferences"]], "full": true], local: true)

        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.hasPrefix("app: Settings"), result.text)
        XCTAssertTrue(result.text.contains("390 px wide"), result.text)
        XCTAssertTrue(result.text.contains("Button \"General\""), result.text)
        XCTAssertFalse(result.text.contains("paused"), result.text)
        XCTAssertEqual(result.jpeg, Data("jpeg:\(settledPicture.count)".utf8), result.text)
    }

    func testLaunchSlowFirstSourceStillReadsForegroundAndSettles() async {
        let (core, wda, _) = makeCore()
        let settledPicture = PictureSketchTests.png { $0.fill(CGRect(x: 20, y: 80, width: 360, height: 240)) }
        let sourcesAfterLaunch = LockedBox(0)
        wda.set("GET /wda/activeAppInfo") { _ in
            (200, ["value": ["bundleId": "com.apple.Preferences", "name": "Settings"]])
        }
        wda.set("POST /wda/apps/activate") { _ in (200, ["value": .null]) }
        wda.set("GET /source") { _ in
            let n = sourcesAfterLaunch.update { $0 += 1; return $0 }
            if n == 1 {
                try await Task.sleep(nanoseconds: 950_000_000)
            }
            return (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Settings", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": [
                ["type": "XCUIElementTypeButton", "label": "General", "rect": ["x": 16, "y": 100, "width": 358, "height": 44], "children": []],
            ]]])
        }
        wda.set("GET /screenshot") { _ in
            (200, ["value": .string(settledPicture.base64EncodedString())])
        }

        let result = await core.call("do", ["actions": [["launch": "com.apple.Preferences"]], "full": true], local: true)

        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.hasPrefix("app: Settings"), result.text)
        XCTAssertTrue(result.text.contains("Button \"General\""), result.text)
        XCTAssertFalse(result.text.contains("paused"), result.text)
        XCTAssertEqual(result.jpeg, Data("jpeg:\(settledPicture.count)".utf8), result.text)
    }

    private final class SignalGate: @unchecked Sendable {
        private let state = LockedBox<(open: Bool, waiters: [UUID: CheckedContinuation<Bool, Never>])>((false, [:]))

        func open() {
            let waiters = state.update { s -> [CheckedContinuation<Bool, Never>] in
                guard !s.open else { return [] }
                s.open = true
                let pending = Array(s.waiters.values)
                s.waiters.removeAll()
                return pending
            }
            for waiter in waiters { waiter.resume(returning: true) }
        }

        @discardableResult
        func wait(timeout seconds: Double? = nil) async -> Bool {
            let id = UUID()
            let timer: Task<Void, Never>? = seconds.map { seconds in
                Task {
                    try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                    let waiter = self.state.update { s in s.waiters.removeValue(forKey: id) }
                    waiter?.resume(returning: false)
                }
            }
            let opened = await withCheckedContinuation { continuation in
                let immediate = state.update { s -> Bool in
                    if s.open { return true }
                    s.waiters[id] = continuation
                    return false
                }
                if immediate { continuation.resume(returning: true) }
            }
            timer?.cancel()
            return opened
        }
    }

    func testScrollToDoesNotUseInFlightPreActionScreenshotForNextCoordinateTap() async throws {
        let (core, wda, host) = makeCore { $0.readTimeout = 0.25 }
        host.state.value = .automationReady(revision: 1)
        let oldPicture = PictureSketchTests.png { $0.fill(CGRect(x: 20, y: 500, width: 350, height: 180)) }
        let shotCalls = LockedBox(0)
        let preActionShotStartedAt = LockedBox<Double?>(nil)
        let preActionShotReturnedAt = LockedBox<Double?>(nil)
        let inputCompletedAt = LockedBox<Double?>(nil)
        let releasePreActionShot = SignalGate()
        let preActionShotReturned = SignalGate()
        let latePayload = LockedBox<Data?>(nil)
        wda.source((1...6).map { ("Cell", "Row \($0)") }, app: "Settings")
        wda.set("GET /screenshot") { _ in
            let n = shotCalls.update { $0 += 1; return $0 }
            if n == 1 {
                return (200, ["value": .string(oldPicture.base64EncodedString())])
            }
            if n == 2 {
                preActionShotStartedAt.value = now()
                await releasePreActionShot.wait()
                latePayload.value = oldPicture
                preActionShotReturnedAt.value = now()
                preActionShotReturned.open()
                return (200, ["value": .string(oldPicture.base64EncodedString())])
            }
            guard inputCompletedAt.value != nil else { throw TransportError.timedOut }
            releasePreActionShot.open()
            await preActionShotReturned.wait()
            return (200, ["value": .string((latePayload.value ?? oldPicture).base64EncodedString())])
        }
        wda.set("POST /wda/pressAndDragWithVelocity") { [wda] _ in
            XCTAssertNotNil(preActionShotStartedAt.value, "pre-action screenshot must already be in flight before scroll input")
            XCTAssertNil(preActionShotReturnedAt.value, "pre-action screenshot must still be in flight during scroll input")
            wda.source((18...23).map { ("Cell", "Row \($0)") }, app: "Settings")
            inputCompletedAt.value = now()
            return (200, ["value": .null])
        }

        let initial = await core.call("look", ["full": true], local: true, localTask: "scroll-inflight")
        XCTAssertNotNil(initial.jpeg, initial.text)
        _ = await core.call("look", ["full": true], local: true, localTask: "scroll-inflight")

        let scroll = await core.call("do", ["actions": [["scroll_to": "Row 20"]], "full": true], local: true, localTask: "scroll-inflight")
        let tStart = try XCTUnwrap(preActionShotStartedAt.value)
        let tInput = try XCTUnwrap(inputCompletedAt.value)
        let tReturn = try XCTUnwrap(preActionShotReturnedAt.value)
        XCTAssertLessThan(tStart, tInput)
        XCTAssertLessThan(tInput, tReturn)
        XCTAssertFalse(scroll.isError, scroll.text)
        XCTAssertTrue(scroll.text.contains("found by scroll_to:"), scroll.text)
        XCTAssertNil(scroll.jpeg, "in-flight pre-action picture returning late must not be delivered after scroll: \(scroll.text)")

        let tap = await core.call("do", ["actions": [["tap": [200, 200]]]], local: true, localTask: "scroll-inflight")
        XCTAssertTrue(tap.isError, tap.text)
        XCTAssertTrue(tap.text.contains("Call look"), tap.text)
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 0)
    }

    func testLaunchDoesNotUseInFlightPreActionScreenshotForNextCoordinateTap() async throws {
        let (core, wda, host) = makeCore { $0.readTimeout = 0.25 }
        host.state.value = .automationReady(revision: 1)
        let oldPicture = PictureSketchTests.png { $0.fill(CGRect(x: 20, y: 550, width: 350, height: 180)) }
        let launched = LockedBox(false)
        let shotCalls = LockedBox(0)
        let preActionShotStartedAt = LockedBox<Double?>(nil)
        let preActionShotReturnedAt = LockedBox<Double?>(nil)
        let inputCompletedAt = LockedBox<Double?>(nil)
        let releasePreActionShot = SignalGate()
        let preActionShotReturned = SignalGate()
        let latePayload = LockedBox<Data?>(nil)
        wda.set("GET /wda/activeAppInfo") { _ in
            if launched.value {
                return (200, ["value": ["bundleId": "com.apple.mobileslideshow", "name": "Photos"]])
            }
            return (200, ["value": ["bundleId": "com.apple.Preferences", "name": "Settings"]])
        }
        wda.source([("Button", "General")], app: "Settings")
        wda.set("GET /screenshot") { _ in
            let n = shotCalls.update { $0 += 1; return $0 }
            if n == 1 {
                return (200, ["value": .string(oldPicture.base64EncodedString())])
            }
            if n == 2 {
                preActionShotStartedAt.value = now()
                await releasePreActionShot.wait()
                latePayload.value = oldPicture
                preActionShotReturnedAt.value = now()
                preActionShotReturned.open()
                return (200, ["value": .string(oldPicture.base64EncodedString())])
            }
            guard inputCompletedAt.value != nil else { throw TransportError.timedOut }
            releasePreActionShot.open()
            await preActionShotReturned.wait()
            return (200, ["value": .string((latePayload.value ?? oldPicture).base64EncodedString())])
        }
        wda.set("POST /wda/apps/activate") { [wda] _ in
            XCTAssertNotNil(preActionShotStartedAt.value, "pre-action screenshot must already be in flight before launch input")
            XCTAssertNil(preActionShotReturnedAt.value, "pre-action screenshot must still be in flight during launch input")
            launched.value = true
            wda.source([("Button", "Continue")], app: "Photos")
            inputCompletedAt.value = now()
            return (200, ["value": .null])
        }

        let initial = await core.call("look", ["full": true], local: true, localTask: "launch-inflight")
        XCTAssertNotNil(initial.jpeg, initial.text)
        _ = await core.call("look", ["full": true], local: true, localTask: "launch-inflight")

        let opened = await core.call("do", ["actions": [["launch": "com.apple.mobileslideshow"]], "full": true], local: true, localTask: "launch-inflight")
        let tStart = try XCTUnwrap(preActionShotStartedAt.value)
        let tInput = try XCTUnwrap(inputCompletedAt.value)
        let tReturn = try XCTUnwrap(preActionShotReturnedAt.value)
        XCTAssertLessThan(tStart, tInput)
        XCTAssertLessThan(tInput, tReturn)
        XCTAssertFalse(opened.isError, opened.text)
        XCTAssertTrue(opened.text.hasPrefix("app: Photos"), opened.text)
        XCTAssertNil(opened.jpeg, "in-flight pre-action picture returning late must not be delivered after launch: \(opened.text)")

        let tap = await core.call("do", ["actions": [["tap": [200, 200]]]], local: true, localTask: "launch-inflight")
        XCTAssertTrue(tap.isError, tap.text)
        XCTAssertTrue(tap.text.contains("Call look"), tap.text)
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 0)
    }

    func testScrollToDiscardsInFlightPreparedCaptureFromEarlierSwipe() async throws {
        let (core, wda, _) = makeCore()
        let page1Picture = PictureSketchTests.png { $0.fill(CGRect(x: 20, y: 550, width: 350, height: 160)) }
        let page2Picture = PictureSketchTests.png { $0.fill(CGRect(x: 20, y: 320, width: 350, height: 160)) }
        let page3Picture = PictureSketchTests.png { $0.fill(CGRect(x: 20, y: 100, width: 350, height: 160)) }
        XCTAssertNotEqual(page2Picture.count, page3Picture.count)
        let swipes = LockedBox(0)
        let swipe1ShotStartedAt = LockedBox<Double?>(nil)
        let swipe1ShotReturnedAt = LockedBox<Double?>(nil)
        let swipe2CompletedAt = LockedBox<Double?>(nil)
        let swipe1ShotStarted = SignalGate()
        let releaseSwipe1Shot = SignalGate()
        let swipe1ShotReturned = SignalGate()
        wda.set("GET /source") { _ in
            let s = swipes.value
            if s == 1 {
                _ = await swipe1ShotStarted.wait(timeout: 0.5)
            }
            let range = s == 0 ? (1...6) : (s == 1 ? (10...15) : (18...23))
            let children: [JSON] = range.enumerated().map { idx, n in
                ["type": "XCUIElementTypeCell", "label": .string("Row \(n)"), "rect": ["x": 16, "y": .number(Double(100 + idx * 44)), "width": 358, "height": 44], "children": []]
            }
            return (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Settings", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": .array(children)]])
        }
        wda.set("GET /screenshot") { _ in
            let s = swipes.value
            if s == 0 {
                return (200, ["value": .string(page1Picture.base64EncodedString())])
            }
            if s == 1 && swipe1ShotStartedAt.value == nil {
                swipe1ShotStartedAt.value = now()
                swipe1ShotStarted.open()
                await releaseSwipe1Shot.wait()
                swipe1ShotReturnedAt.value = now()
                swipe1ShotReturned.open()
                return (200, ["value": .string(page2Picture.base64EncodedString())])
            }
            releaseSwipe1Shot.open()
            await swipe1ShotReturned.wait(timeout: 0.5)
            return (200, ["value": .string(page3Picture.base64EncodedString())])
        }
        wda.set("POST /wda/pressAndDragWithVelocity") { _ in
            let n = swipes.update { $0 += 1; return $0 }
            if n == 2 {
                XCTAssertNotNil(swipe1ShotStartedAt.value, "prepared capture from swipe 1 must already be in flight before swipe 2")
                XCTAssertNil(swipe1ShotReturnedAt.value, "prepared capture from swipe 1 must still be in flight during swipe 2")
                swipe2CompletedAt.value = now()
            }
            return (200, ["value": .null])
        }

        _ = await core.call("look", ["full": true], local: true)
        let result = await core.call("do", ["actions": [["scroll_to": "Row 20"]], "full": true], local: true)

        let tStart = try XCTUnwrap(swipe1ShotStartedAt.value)
        let tSwipe2 = try XCTUnwrap(swipe2CompletedAt.value)
        let tReturn = try XCTUnwrap(swipe1ShotReturnedAt.value)
        XCTAssertLessThan(tStart, tSwipe2)
        XCTAssertLessThan(tSwipe2, tReturn)
        XCTAssertFalse(result.isError, result.text)
        XCTAssertTrue(result.text.contains("Cell \"Row 20\""), result.text)
        XCTAssertEqual(result.jpeg, Data("jpeg:\(page3Picture.count)".utf8), "stale in-flight capture from earlier swipe must not be delivered: \(result.text)")
    }

    func testLaunchSystemAlertOmitsStalePreActionScreenshotForNextCoordinateTap() async {
        let (core, wda, host) = makeCore()
        host.state.value = .automationReady(revision: 1)
        let oldPicture = PictureSketchTests.png { $0.fill(CGRect(x: 20, y: 550, width: 350, height: 180)) }
        let launched = LockedBox(false)
        wda.set("GET /wda/activeAppInfo") { _ in
            if launched.value {
                return (200, ["value": ["bundleId": "com.apple.springboard", "name": "SpringBoard"]])
            }
            return (200, ["value": ["bundleId": "com.apple.Preferences", "name": "Settings"]])
        }
        wda.set("GET /source") { _ in
            guard launched.value else {
                return (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Settings", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": [
                    ["type": "XCUIElementTypeButton", "label": "General", "rect": ["x": 16, "y": 100, "width": 358, "height": 44], "children": []],
                ]]])
            }
            return (200, ["value": ["type": "XCUIElementTypeApplication", "label": "SpringBoard", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": [
                ["type": "XCUIElementTypeAlert", "label": "Allow Notifications", "rect": ["x": 60, "y": 300, "width": 270, "height": 180], "children": [
                    ["type": "XCUIElementTypeStaticText", "label": "Photos Would Like to Send You Notifications", "rect": ["x": 76, "y": 320, "width": 238, "height": 60], "children": []],
                    ["type": "XCUIElementTypeButton", "label": "Allow", "rect": ["x": 195, "y": 420, "width": 135, "height": 44], "children": []],
                ]],
            ]]])
        }
        wda.set("GET /screenshot") { _ in
            (200, ["value": .string(oldPicture.base64EncodedString())])
        }
        wda.set("POST /wda/apps/activate") { _ in
            launched.value = true
            return (200, ["value": .null])
        }

        let initial = await core.call("look", ["full": true], local: true, localTask: "launch-alert")
        XCTAssertNotNil(initial.jpeg, initial.text)

        let opened = await core.call("do", ["actions": [["launch": "com.apple.mobileslideshow"]], "full": true], local: true, localTask: "launch-alert")
        XCTAssertFalse(opened.isError, opened.text)
        XCTAssertTrue(opened.text.contains("a system alert is in front"), opened.text)
        XCTAssertNil(opened.jpeg, "stale pre-action picture must not be delivered over a system alert: \(opened.text)")

        let tap = await core.call("do", ["actions": [["tap": [200, 200]]]], local: true, localTask: "launch-alert")
        XCTAssertTrue(tap.isError, tap.text)
        XCTAssertTrue(tap.text.contains("Call look"), tap.text)
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 0)
    }
    #endif

    func testCoordinateActionsChainInOneDo() async {
        let (core, wda, _) = makeCore()
        wda.source([("Button", "Already selected")])
        _ = await core.call("look", [:])
        let result = await core.call("do", ["actions": [["tap": [100, 120]], ["tap": [100, 120]]]])
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 2, result.text)
        XCTAssertFalse(result.text.contains("not_sent"), result.text)
    }

    func testNumbersStayAndDoListsOnlyWhatChanged() async {
        let (core, wda, _) = makeCore()
        wda.source([("Button", "A"), ("Button", "B"), ("Button", "C")])
        _ = await core.call("look", [:])
        wda.source([("Button", "A"), ("Button", "B"), ("Button", "C"), ("Button", "D")])
        let added = await core.call("do", ["actions": []])
        XCTAssertTrue(added.text.contains("+4 Button \"D\" [16,232,358,44]"), added.text)
        XCTAssertFalse(added.text.contains("Button \"A\""), added.text)
        // B is gone; C and D move up and keep their numbers.
        wda.source([("Button", "A"), ("Button", "C"), ("Button", "D")])
        let moved = await core.call("do", ["actions": []])
        XCTAssertTrue(moved.text.contains("~3 Button \"C\" [16,144,358,44]"), moved.text)
        XCTAssertTrue(moved.text.contains("gone since the last read: 2 Button \"B\""), moved.text)
        _ = await core.call("do", ["actions": [["tap": 4]]])
        XCTAssertEqual(wda.bodies("POST /wda/tap").last?["y"]?.double, 210)
        // A whole new screen numbers from 1 again.
        wda.source([("Button", "X"), ("Button", "Y")])
        let next = await core.call("do", ["actions": []])
        XCTAssertTrue(next.text.contains(" 1 Button \"X\""), next.text)
    }

    func testRepeatsScrollBarsAndHoldersAreLeftOut() async {
        let (core, wda, _) = makeCore()
        let long = String(repeating: "word ", count: 60)
        wda.tree([
            Node("TextView", "Hello world. Line two", [16, 100, 358, 80], [
                Node("StaticText", "Hello world.", [16, 100, 358, 40]),
                Node("StaticText", "Line two", [16, 140, 358, 40]),
            ]),
            Node("Other", "Vertical scroll bar, 3 pages", [384, 90, 3, 700]),
            Node("Other", "Post", [16, 200, 80, 44], [Node("Button", "Post", [16, 200, 80, 44])]),
            Node("StaticText", long, [16, 300, 358, 200]),
        ])
        let lean = await core.call("look", [:])
        XCTAssertTrue(lean.text.contains("1 TextView \"Hello world. Line two\""), lean.text)
        XCTAssertFalse(lean.text.contains("StaticText \"Hello world.\""), lean.text)
        XCTAssertFalse(lean.text.contains("scroll bar"), lean.text)
        XCTAssertTrue(lean.text.contains("Button \"Post\""), lean.text)
        XCTAssertFalse(lean.text.contains("Other \"Post\""), lean.text)
        XCTAssertTrue(lean.text.contains("… (+150 characters)"), lean.text)
        let full = await core.call("look", ["full": true])
        XCTAssertTrue(full.text.contains("StaticText \"Hello world.\""), full.text)
        XCTAssertTrue(full.text.contains("Vertical scroll bar"), full.text)
        XCTAssertTrue(full.text.contains(long), "full keeps whole labels")
    }

    func testFullLookKeepsSnapshotTextBeyond512Characters() async {
        let (core, wda, _) = makeCore()
        let value = (1...40).map { String(format: "L%03dabcdefghijklmnopqrstuvwxyz", $0) }.joined(separator: "\n")
        wda.tree([Node("TextView", value, [16, 100, 358, 400])])

        let lean = await core.call("look", [:])
        XCTAssertTrue(lean.text.contains("… (+1089 characters)"), lean.text)
        let full = await core.call("look", ["full": true])
        XCTAssertTrue(full.text.contains(value), full.text)
    }

    func testACollapsedCellGetsTheTextReadFromThePictureOnAFullRead() async {
        let (core, wda, host) = makeCore()
        wda.tree([Node("Cell", "Ada Lovelace @ada 2h This is the post's text, long enough to be a whole cell. 13 replies 7 likes", [0, 100, 390, 200])])
        // "13" at 200-230 x 260-280 points on a 390x844 screen.
        host.texts.value = [RecognizedText(text: "13", box: Rect(x: 200 / 390, y: 260 / 844, width: 30 / 390, height: 20 / 844)),
                            RecognizedText(text: "outside", box: Rect(x: 0.1, y: 0.9, width: 0.1, height: 0.02))]
        let lean = await core.call("look", [:])
        XCTAssertTrue(lean.text.contains("[collapsed]"), lean.text)
        XCTAssertFalse(lean.text.contains("Text \"13\""), lean.text)
        let full = await core.call("look", ["full": true])
        XCTAssertTrue(full.text.contains("2 Text \"13\" [200,260,30,20] (read from the picture)"), full.text)
        XCTAssertFalse(full.text.contains("outside"), full.text)
        _ = await core.call("do", ["actions": [["tap": 2]]])
        let tap = wda.bodies("POST /wda/tap").last
        XCTAssertEqual(tap?["x"]?.double ?? 0, 215, accuracy: 0.01)
        XCTAssertEqual(tap?["y"]?.double ?? 0, 270, accuracy: 0.01)
    }

    func testTheScreenshotIsOnePixelPerScreenPoint() async {
        let (core, _, host) = makeCore()
        let result = await core.call("look", [:])
        XCTAssertEqual(host.widths.value.first, 390)
        XCTAssertTrue(result.text.contains("screenshot: 390 px wide, 1 px = 1 screen point"), result.text)
    }

    func testSplitResizeUpdatesPictureAndDropsTheOldTargets() async {
        let (core, wda, host) = makeCore(FakeWDA(dynamicSize: true))
        _ = await core.call("look", [:])
        wda.set("GET /wda/screen") { _ in (200, ["value": ["screenSize": ["width": 290, "height": 720]]]) }
        wda.set("GET /source") { _ in (500, ["value": ["error": "unknown error", "message": "no accessibility tree"]]) }
        let pane = await core.call("look", [:])
        XCTAssertEqual(host.widths.value.filter { $0 >= 200 }, [390, 290])
        XCTAssertTrue(pane.text.contains("screenshot: 290 px wide, 1 px = 1 screen point"), pane.text)
        let tap = await core.call("do", ["actions": [["tap": 1]]])
        XCTAssertTrue(tap.isError, tap.text)
        XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty)
    }

    func testWaitUntilReadsUntilTheTextAppears() async {
        let (core, wda, _) = makeCore()
        _ = await core.call("look", [:])
        Task { try? await Task.sleep(nanoseconds: 400_000_000); wda.source([("Button", "General"), ("StaticText", "Done")]) }
        let result = await core.call("do", ["actions": [["wait_until": "done"]]])
        XCTAssertTrue(result.text.contains("wait_until: \"done\" appeared after"), result.text)
        XCTAssertFalse(result.text.contains("paused"), "no pause after a wait: \(result.text)")
        let missing = await core.call("do", ["actions": [["wait_until": ["text": "Nope", "ms": 300]]]])
        XCTAssertTrue(missing.text.contains("wait_until: not seen within 300 ms that \"Nope\" appeared"), missing.text)
        XCTAssertFalse(missing.isError, "not seeing it is a fact for the model, not an error")
        let settled = await core.call("do", ["actions": [["wait_until": ["settled": true]]]])
        XCTAssertTrue(settled.text.contains("wait_until: the screen held still after"), settled.text)
    }

    func testAWaitSaysHowLongItWaitedOnce() async {
        let (core, _, _) = makeCore()
        _ = await core.call("look", [:])
        let result = await core.call("do", ["actions": [["wait": 100]]])
        XCTAssertTrue(result.text.contains("did: wait 100 ms (sent"), result.text)
        XCTAssertFalse(result.text.contains("waited 0 ms"), result.text)
        XCTAssertFalse(result.text.contains("paused"), result.text)
    }

    func testScrollToBringsATargetOutFromUnderTheBar() async {
        let (core, wda, _) = makeCore()
        thread(wda, quotedY: 760)
        _ = await core.call("look", [:])
        wda.set("POST /wda/pressAndDragWithVelocity") { [wda] _ in
            wda.tree([
                Node("Table", nil, [0, 0, 390, 844], [Node("Cell", "Quoted post", [0, 300, 390, 120])]),
                Node("Other", nil, [0, 744, 390, 100], [Node("TextView", "Post your reply", [16, 760, 300, 40])]),
            ])
            return (200, ["value": .null])
        }
        let result = await core.call("do", ["actions": [["scroll_to": "Quoted"]]])
        XCTAssertTrue(result.text.contains("scroll_to \"Quoted\": 1 swipes, found at [0,300,390,120]"), result.text)
        XCTAssertEqual(wda.bodies("POST /wda/pressAndDragWithVelocity").first?["holdDuration"]?.double, 0.25, "a drag with a slow tail before the lift")
    }

    func testAControlInsideABarOrAnInputBarListedApartFromItIsHittable() async {
        let (core, wda, _) = makeCore()
        // WeChat-like: the Send button is listed before the input bar and the keyboard that enclose it.
        wda.tree([
            Node("Table", nil, [0, 0, 390, 690], [Node("Cell", "Hello", [0, 100, 390, 60])]),
            Node("Button", "Send", [320, 705, 60, 40]),
            Node("Other", nil, [0, 700, 390, 50], [Node("TextView", "message", [16, 705, 290, 40])]),
            Node("Keyboard", nil, [0, 750, 390, 94], [Node("Key", "a", [10, 760, 30, 40])]),
            Node("Button", "Return", [300, 790, 80, 44]),
        ])
        _ = await core.call("look", [:])
        let result = await core.call("do", ["actions": [["tap": 2], ["tap": 5]]])
        XCTAssertFalse(result.isError, result.text)
        let taps = wda.bodies("POST /wda/tap")
        XCTAssertEqual(taps.first?["x"]?.double, 350)
        XCTAssertEqual(taps.first?["y"]?.double, 725)
        XCTAssertEqual(taps.last?["y"]?.double, 812)
    }

    func testElementsCoveredByActiveKeyboardOrInputAssistantAreHiddenWhileKeyboardKeysStayClickable() async {
        // Case A: inputView + SystemInputAssistantView (Chinese 9-key keyboard layout).
        do {
            let (core, wda, _) = makeCore()
            wda.set("GET /wda/screen") { _ in (200, ["value": ["screenSize": ["width": 402, "height": 874]]]) }
            wda.tree([
                Node("SearchField", "搜索 GitHub", [16, 62, 314, 44], value: "JosssphZhou/poki"),
                Node("Table", "搜索结果", [0, 0, 402, 874], [
                    Node("StaticText", "包含 \"JosssphZhou/poki\" 的仓库", [56, 243, 312, 20]),
                    Node("StaticText", "跳转到 \"JosssphZhou/poki\"", [56, 528, 312, 20]),
                ]),
                Node("Other", "inputView", [0, 500, 402, 374]),
                Node("Other", "SystemInputAssistantView", [0, 500, 402, 83]),
                Node("Cell", "……", [201, 538, 50, 45]),
                Node("Key", "A B C ", [162, 590, 79, 54]),
                Node("Button", "搜索", [314, 752, 79, 54]),
            ], app: "GitHub")
            let look = await core.call("look", [:])
            XCTAssertFalse(look.text.contains("跳转到 \"JosssphZhou/poki\""), "page element covered by inputView/SystemInputAssistantView must not be listed as clickable: \(look.text)")
            XCTAssertTrue(look.text.contains("包含 \"JosssphZhou/poki\" 的仓库"), "page element above keyboard stays listed: \(look.text)")
            XCTAssertTrue(look.text.contains("Key \"A B C \""), "keyboard key stays listed: \(look.text)")
            XCTAssertTrue(look.text.contains("Button \"搜索\""), "keyboard search button stays listed: \(look.text)")

            // Both {key: "return"} and direct ref tap on Button "搜索" must reach the keyboard key.
            let ret = await core.call("do", ["actions": [["key": "return"]]])
            XCTAssertFalse(ret.isError, ret.text)
            XCTAssertTrue(ret.text.contains("tapped the keyboard's \"搜索\" key"), ret.text)
            let searchRef = look.text.split(separator: "\n")
                .first { $0.contains("Button \"搜索\"") }
                .flatMap { Int($0.trimmingCharacters(in: .whitespaces).split(separator: " ").first ?? "") }
            XCTAssertNotNil(searchRef, look.text)
            if let searchRef {
                let tapped = await core.call("do", ["actions": [["tap": .number(Double(searchRef))]]])
                XCTAssertFalse(tapped.isError, tapped.text)
                let lastTap = wda.bodies("POST /wda/tap").last
                XCTAssertEqual(lastTap?["x"]?.double ?? 0, 353.5, accuracy: 0.5)
                XCTAssertEqual(lastTap?["y"]?.double ?? 0, 779, accuracy: 0.5)
            }
        }

        // Case B: Keyboard [0,500,402,374] and SystemInputAssistantView [0,500,402,83] alone.
        for overlay in [
            Node("Keyboard", nil, [0, 500, 402, 374], [Node("Button", "搜索", [314, 752, 79, 54])]),
            Node("Other", "SystemInputAssistantView", [0, 500, 402, 83], [Node("Button", "完成", [330, 510, 60, 36])]),
        ] {
            let (core, wda, _) = makeCore()
            wda.set("GET /wda/screen") { _ in (200, ["value": ["screenSize": ["width": 402, "height": 874]]]) }
            wda.tree([
                Node("StaticText", "跳转到 \"JosssphZhou/poki\"", [56, 528, 312, 20]),
                overlay,
            ], app: "GitHub")
            let look = await core.call("look", [:])
            XCTAssertFalse(look.text.contains("跳转到 \"JosssphZhou/poki\""), "covered by \(overlay.type)/\(overlay.label ?? ""): \(look.text)")
            XCTAssertTrue(look.text.contains(overlay.type == "Keyboard" ? "Button \"搜索\"" : "Button \"完成\""), look.text)
        }
    }

    func testChainedTapBlockedWhenKeyboardCoversTargetAfterPreviousAction() async {
        let (core, wda, _) = makeCore()
        wda.set("GET /wda/screen") { _ in (200, ["value": ["screenSize": ["width": 402, "height": 874]]]) }
        let keyboardUp = LockedBox(false)
        wda.set("GET /source") { [keyboardUp] _ in
            var nodes: [Node] = [
                Node("SearchField", "搜索 GitHub", [16, 62, 314, 44], value: "JosssphZhou/poki"),
                Node("StaticText", "跳转到 \"JosssphZhou/poki\"", [56, 528, 312, 20]),
            ]
            if keyboardUp.value {
                nodes.append(Node("Other", "inputView", [0, 500, 402, 374]))
                nodes.append(Node("Other", "SystemInputAssistantView", [0, 500, 402, 83]))
                nodes.append(Node("Key", "A B C ", [162, 590, 79, 54]))
            }
            func json(_ n: Node) -> JSON {
                ["type": .string("XCUIElementType\(n.type)"), "label": n.label.map(JSON.string) ?? .null, "value": n.value.map(JSON.string) ?? .null, "rect": ["x": .number(n.frame[0]), "y": .number(n.frame[1]), "width": .number(n.frame[2]), "height": .number(n.frame[3])], "children": .array(n.children.map(json))]
            }
            return (200, ["value": ["type": "XCUIElementTypeApplication", "label": "GitHub", "rect": ["x": 0, "y": 0, "width": 402, "height": 874], "children": .array(nodes.map(json))]])
        }
        wda.set("POST /wda/tap") { [keyboardUp] body in
            if (body?["y"]?.double ?? 0) < 120 { keyboardUp.value = true }
            return (200, ["value": .null])
        }
        let look = await core.call("look", [:])
        XCTAssertTrue(look.text.contains("2 StaticText \"跳转到 \"JosssphZhou/poki\"\""), look.text)
        let result = await core.call("do", ["actions": [["tap": 1], ["tap": 2]]])
        XCTAssertTrue(result.isError, result.text)
        XCTAssertTrue(result.text.contains("action 2 was not sent"), result.text)
        XCTAssertTrue(result.text.contains("keyboard"), "must explain keyboard occlusion: \(result.text)")
        XCTAssertTrue(result.text.contains("{key: \"return\"}"), "must guide model to submit via return/search key: \(result.text)")
        XCTAssertTrue(result.text.contains("dismiss the keyboard"), "must guide model to dismiss keyboard first: \(result.text)")
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1, "must not tap through the newly popped keyboard: \(wda.bodies("POST /wda/tap"))")
    }

    func testTheActionsGetTheirFullTimeAfterTheOwnerApproves() async {
        let (core, wda, _) = makeCore { $0.approvalWait = 4; $0.toolDeadline = 3; $0.actionCap = 1.5; $0.readTimeout = 1 }
        wda.tree([
            Node("Alert", nil, [16, 80, 358, 120], [
                Node("Button", "Delete Photo", [16, 100, 358, 44]),
            ]),
        ], app: "Settings")
        _ = await core.call("look", [:])
        Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if let p = core.pendingApproval { core.resolveApproval(id: p.id, approved: true) }
        }
        let result = await core.call("do", ["actions": [["tap": 1]]])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1, result.text)
        XCTAssertTrue(result.text.contains("approval: approved on the phone after"), result.text)
        XCTAssertTrue(result.text.contains("app: Settings"), "the read after it still answers: \(result.text)")
    }

    func testRowsListedBesideTheListDoNotShrinkTheSwipe() async {
        let (core, wda, _) = makeCore()
        // Some apps list their rows after the table instead of inside it.
        wda.tree([Node("Table", nil, [0, 0, 390, 844])] + (0..<7).map { Node("Cell", "Row \($0)", [0, Double(100 + $0 * 100), 390, 100]) } + [Node("TabBar", nil, [0, 790, 390, 54], [Node("Button", "Chats", [20, 795, 80, 44])])])
        _ = await core.call("look", [:])
        _ = await core.call("do", ["actions": [["swipe": "up"]]])
        let body = wda.bodies("POST /wda/pressAndDragWithVelocity").first
        let fromY = body?["fromY"]?.double ?? 0, toY = body?["toY"]?.double ?? 0
        XCTAssertLessThan(fromY, 790, "not on the tab bar")
        XCTAssertGreaterThan(fromY - toY, 400, "a long swipe, from \(fromY) to \(toY)")
    }

    func testTheToolDescriptionsPointToScrollTo() {
        let text = PokiCore.tools.map { $0.serialized() }.joined() + PokiCore.instructions
        XCTAssertTrue(PokiCore.instructions.contains("scroll_to"))
        XCTAssertTrue(text.contains("wait_until"))
        XCTAssertTrue(text.contains("not_hittable"))
        XCTAssertTrue(text.contains("screen_changed"))
    }

    func testToolResultCarriesGenerationTimestampsEvidenceIDAndStaleFlag() async {
        let (core, wda, _) = makeCore { $0.humanize = false }
        let initial = await core.call("look", [:])
        XCTAssertFalse(initial.isError, initial.text)
        XCTAssertEqual(initial.actionGeneration, 0)
        XCTAssertNil(initial.actionFinishedAt)
        XCTAssertNotNil(initial.evidenceSourceAt)
        XCTAssertNotNil(initial.evidenceID)
        XCTAssertFalse(initial.screenshotIsStale)

        let acted = await core.call("do", ["actions": [["tap": [100, 100]]]])
        XCTAssertFalse(acted.isError, acted.text)
        XCTAssertGreaterThan(acted.actionGeneration, initial.actionGeneration)
        XCTAssertNotNil(acted.actionFinishedAt)
        XCTAssertNotNil(acted.evidenceSourceAt)
        XCTAssertNotNil(acted.evidenceID)
        XCTAssertNotEqual(acted.evidenceID, initial.evidenceID)
        XCTAssertFalse(acted.screenshotIsStale)
        if let finishedAt = acted.actionFinishedAt, let sourceAt = acted.evidenceSourceAt {
            XCTAssertGreaterThanOrEqual(sourceAt.timeIntervalSince(finishedAt), -0.05)
        }

        wda.set("GET /screenshot") { _ in (500, ["value": ["error": "unknown error", "message": "screenshot failed"]]) }
        let stale = await core.call("do", ["actions": [["tap": [120, 120]]]])
        XCTAssertFalse(stale.isError, stale.text)
        XCTAssertGreaterThan(stale.actionGeneration, acted.actionGeneration)
        XCTAssertNotNil(stale.actionFinishedAt)
        XCTAssertNotNil(stale.jpeg, "stale fallback still supplies the last image for diagnostics")
        XCTAssertTrue(stale.screenshotIsStale)
        XCTAssertNil(stale.evidenceID, "stale fallback screenshot must never produce fresh visual evidenceID")
        if let staleSourceAt = stale.evidenceSourceAt, let finishedAt = stale.actionFinishedAt {
            XCTAssertLessThanOrEqual(staleSourceAt.timeIntervalSince(finishedAt), 0.05)
        }
    }

    /// A deep snapshot stays unavailable after the phone starts answering requests again.
    /// The picture at launch still shows the previous screen.
    private func installSlowChat(_ chat: ChatApp, on wda: FakeWDA) {
        chat.install(wda)
        let depth = LockedBox(50)
        wda.set("POST /appium/settings") { body in
            if let requested = body?["settings"]?["snapshotMaxDepth"]?.int { depth.value = requested }
            return (200, ["value": .null])
        }
        wda.set("GET /source") { _ in
            guard depth.value <= 12 else {
                return (500, ["value": ["error": "unknown error", "message": "not sent: the app in front has not answered an accessibility request (pid 42) for 5 s (its main thread is busy)"]])
            }
            return (200, ["value": chat.tree()])
        }
        wda.set("GET /screenshot") { _ in
            let frame = depth.value <= 12 ? "conversation" : "launch"
            return (200, ["value": .string(Data(frame.utf8).base64EncodedString())])
        }
    }

    func testLaunchRecoversChatWithABoundedTreeAndNewPicture() async throws {
        enum Change { case duringRefresh, chat, draft, unchanged }
        for change in [Change.duringRefresh, .chat, .draft, .unchanged] {
            let (core, wda, _) = makeCore { $0.approvalWait = 0 }
            let chat = ChatApp()
            chat.field.value = "Draft to verify"
            installSlowChat(chat, on: wda)

            let opened = await core.call("do", ["actions": [["launch": "com.tencent.xin"]], "picture": "full"])
            XCTAssertFalse(opened.isError, opened.text)
            XCTAssertEqual(opened.readApp, ChatApp.bundle)
            XCTAssertTrue(opened.text.contains("朋友"), opened.text)
            XCTAssertTrue(opened.text.contains("Draft to verify"), opened.text)
            XCTAssertEqual(opened.png, Data("conversation".utf8))
            XCTAssertNotNil(opened.evidenceID)

            // The automatic read while waiting for approval now succeeds at any depth.
            chat.install(wda)
            if change == .duringRefresh { chat.field.value = "Changed before refresh" }
            let send = await core.call("do", ["actions": [["key": "return"]]])
            XCTAssertTrue(send.text.contains("approval_required"), send.text)
            XCTAssertTrue(wda.bodies("POST /wda/keys").isEmpty)
            XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty)
            let approval = try XCTUnwrap(core.pendingApproval)

            if change == .chat { chat.title.value = "Another chat" }
            if change == .draft { chat.field.value = "Changed after refresh" }
            core.resolveApproval(id: approval.id, approved: true)
            let resumed = await core.call("do", ["actions": [["key": "return"]]])
            let inputs = wda.bodies("POST /wda/keys").count + wda.bodies("POST /wda/tap").count
            if change == .unchanged {
                XCTAssertFalse(resumed.isError, resumed.text)
                XCTAssertEqual(inputs, 1)
                XCTAssertEqual(chat.messages.value, ["在吗", "明天见", "Draft to verify"])
            } else {
                XCTAssertTrue(resumed.isError, resumed.text)
                XCTAssertTrue(resumed.text.lowercased().contains("look"), resumed.text)
                XCTAssertEqual(inputs, 0, String(describing: change))
                XCTAssertEqual(chat.messages.value, ["在吗", "明天见"])
            }
        }
    }

    func testUnconfirmedRecoveryInvalidatesOldScreenUntilLook() async {
        for wrongApp in [false, true] {
            let (core, wda, _) = makeCore { $0.sensitive.enabled = false }
            let first = await core.call("look", [:])
            XCTAssertTrue(first.text.contains("General"), first.text)
            XCTAssertNotNil(first.jpeg)
            if wrongApp {
                installSlowChat(ChatApp(), on: wda)
            } else {
                wda.set("GET /source") { _ in (500, ["value": ["error": "unknown error", "message": "no element tree: app_unresponsive: the app in front is busy"]]) }
                wda.set("GET /screenshot") { _ in (500, ["value": ["error": "no screenshot"]]) }
            }
            let failed = await core.call("look", [:])
            XCTAssertTrue(failed.isError, failed.text)
            XCTAssertNil(failed.evidenceID)
            XCTAssertNil(failed.jpeg)
            XCTAssertFalse(failed.text.contains("朋友"), failed.text)

            wda.source([("Button", "New target")])
            let attempts: [JSON] = [["tap": 1], ["tap": [195, 122]], ["key": "return"]]
            for action in attempts {
                let blocked = await core.call("do", ["actions": .array([action])])
                XCTAssertTrue(blocked.isError, blocked.text)
            }
            XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty)
            XCTAssertTrue(wda.bodies("POST /wda/keys").isEmpty)
            let current = await core.call("look", [:])
            XCTAssertTrue(current.text.contains("New target"), current.text)
            let allowed = await core.call("do", ["actions": [["tap": 1]]])
            XCTAssertFalse(allowed.isError, allowed.text)
            XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1)
        }
    }

    func testRecoveredTreeWithoutPictureDoesNotAuthorizePoints() async {
        let (core, wda, _) = makeCore { $0.sensitive.enabled = false }
        installSlowChat(ChatApp(), on: wda)
        wda.set("GET /screenshot") { _ in (500, ["value": ["error": "no screenshot"]]) }
        let read = await core.call("look", [:])
        XCTAssertFalse(read.isError, read.text)
        XCTAssertTrue(read.text.contains("朋友"), read.text)
        XCTAssertNil(read.evidenceID)
        let blocked = await core.call("do", ["actions": [["tap": [195, 122]]]])
        XCTAssertTrue(blocked.isError, blocked.text)
        XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty)
    }

    func testChangedChatAfterRecoveryBlocksInput() async {
        for change in ["app", "draft", "size", "unchanged"] {
            let (core, wda, _) = makeCore(FakeWDA(dynamicSize: true)) { $0.sensitive.enabled = false }
            let chat = ChatApp()
            chat.field.value = "Original"
            installSlowChat(chat, on: wda)
            let read = await core.call("look", [:])
            XCTAssertTrue(read.text.contains("Original"), read.text)
            switch change {
            case "app":
                wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": "com.example.other"]]) }
            case "draft":
                chat.field.value = "Replaced"
            case "size":
                wda.set("GET /wda/screen") { _ in (200, ["value": ["screenSize": ["width": 844, "height": 390]]]) }
            default: break
            }
            let result = await core.call("do", ["actions": [["key": "return"]]])
            if change == "unchanged" {
                XCTAssertFalse(result.isError, result.text)
                XCTAssertEqual(chat.messages.value.last, "Original")
                continue
            }
            XCTAssertTrue(result.isError, result.text)
            XCTAssertTrue(wda.bodies("POST /wda/keys").isEmpty, change)
            XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty, change)
        }
    }

    func testReturnFollowedByAStalledReadIsNotReplayed() async {
        let (core, wda, _) = makeCore { $0.sensitive.enabled = false }
        let chat = ChatApp()
        chat.install(wda)
        _ = await core.call("look", [:])
        let typed = await core.call("do", ["actions": [["type": "Single draft"]]])
        XCTAssertTrue(typed.text.contains("Single draft"), typed.text)
        wda.set("GET /source") { _ in
            if chat.messages.value.last != "Single draft" { return (200, ["value": chat.tree()]) }
            return (500, ["value": ["error": "unknown error", "message": "no element tree: app_unresponsive: the app in front is busy"]])
        }
        let result = await core.call("do", ["actions": [["key": "return"]]])
        XCTAssertTrue(result.text.contains("not confirmed"), result.text)
        XCTAssertTrue(result.text.contains("Do not send it again"), result.text)
        XCTAssertNil(result.evidenceID)
        XCTAssertEqual(chat.messages.value.filter { $0 == "Single draft" }.count, 1)
        let repeated = await core.call("do", ["actions": [["key": "return"]]])
        XCTAssertTrue(repeated.isError, repeated.text)
        let returns = wda.bodies("POST /wda/keys").flatMap { $0["value"]?.array ?? [] }.filter { $0.string == "\n" }
        XCTAssertEqual(returns.count + wda.bodies("POST /wda/tap").count, 1)
    }

    func testMovingPictureCannotKeepTheTreeFromBeforeAStall() async {
        let (core, wda, _) = makeCore()
        _ = await core.call("look", [:])
        let moving = LockedBox(true)
        wda.set("POST /wda/tap") { [weak wda] _ in
            wda?.source([("Button", "Intermediate target")])
            wda?.set("GET /screenshot") { [weak wda] _ in
                let first = moving.update { value in
                    defer { value = false }
                    return value
                }
                if !first {
                    wda?.set("GET /source") { _ in
                        (500, ["value": ["error": "unknown error", "message": "no element tree: app_unresponsive: the app in front is busy"]])
                    }
                }
                let frame = Data((first ? "moving" : "destination").utf8)
                return (200, ["value": .string(frame.base64EncodedString())])
            }
            return (200, ["value": .null])
        }
        let result = await core.call("do", ["actions": [["tap": 1]]])
        XCTAssertTrue(result.isError, result.text)
        XCTAssertFalse(result.text.contains("Intermediate target"), result.text)
        XCTAssertNil(result.evidenceID)
    }

    func testHeavyListAppAndLaunchFirstReadUseLightTreeLimit() async throws {
        let (core, wda, _) = makeCore { $0.readTimeout = 4 }
        let appliedMaxChildren = LockedBox<[Int]>([])
        let childrenAtSource = LockedBox<[Int]>([])
        let currentMaxChildren = LockedBox<Int>(2_147_483_647)

        wda.set("POST /appium/settings") { req in
            if let value = req?["settings"]?["snapshotMaxChildren"]?.int {
                currentMaxChildren.value = value
                appliedMaxChildren.update { $0.append(value) }
            }
            return (200, ["value": .null])
        }
        wda.set("POST /wda/apps/activate") { _ in
            (200, ["value": .null])
        }
        wda.set("GET /wda/activeAppInfo") { _ in
            (200, ["value": ["bundleId": "com.tencent.xin", "name": "微信"]])
        }
        wda.set("GET /source") { _ in
            childrenAtSource.update { $0.append(currentMaxChildren.value) }
            let app: JSON = [
                "type": "XCUIElementTypeApplication",
                "label": "微信",
                "rect": ["x": 0, "y": 0, "width": 390, "height": 844],
                "children": [[
                    "type": "XCUIElementTypeButton",
                    "label": "小王",
                    "rect": ["x": 16, "y": 140, "width": 358, "height": 60],
                ]],
            ]
            return (200, ["value": app])
        }

        // 1. Launch WeChat: the very first tree read after launch must already cap maxChildren to <= 300.
        let launched = await core.call("do", ["actions": [["launch": "com.tencent.xin"]]])
        XCTAssertFalse(launched.isError, launched.text)
        XCTAssertFalse(childrenAtSource.value.isEmpty, "expected at least one GET /source after launch")
        XCTAssertLessThanOrEqual(childrenAtSource.value[0], 300, "first read after launch must use lightweight tree (<= 300 children), saw \(childrenAtSource.value)")

        // 2. Subsequent fast reads inside WeChat must stay capped at <= 300 and never expand back to full.
        for _ in 0..<3 {
            let read = await core.call("look", [:])
            XCTAssertFalse(read.isError, read.text)
        }
        XCTAssertTrue(childrenAtSource.value.allSatisfy { $0 <= 300 }, "WeChat reads must stay <= 300 children, saw \(childrenAtSource.value)")
    }

    func testFullTreeReadTimesOutFastAndDegradesToSmallerTree() async throws {
        let (core, wda, _) = makeCore { $0.readTimeout = 4 }
        let currentMaxChildren = LockedBox<Int>(2_147_483_647)
        let sourceAttempts = LockedBox<[Int]>([])

        wda.set("POST /appium/settings") { req in
            if let value = req?["settings"]?["snapshotMaxChildren"]?.int {
                currentMaxChildren.value = value
            }
            return (200, ["value": .null])
        }
        wda.set("GET /wda/activeAppInfo") { _ in
            (200, ["value": ["bundleId": "com.example.regular", "name": "RegularApp"]])
        }
        wda.set("GET /source") { _ in
            let cap = currentMaxChildren.value
            sourceAttempts.update { $0.append(cap) }
            if cap > 300 {
                // Simulate a slow full tree (> 3 s) that should time out early (~2 s) rather than stalling 4 s.
                try await Task.sleep(nanoseconds: 3_500_000_000)
            }
            let app: JSON = [
                "type": "XCUIElementTypeApplication",
                "label": "RegularApp",
                "rect": ["x": 0, "y": 0, "width": 390, "height": 844],
                "children": [[
                    "type": "XCUIElementTypeStaticText",
                    "label": "Loaded",
                    "rect": ["x": 20, "y": 120, "width": 200, "height": 40],
                ]],
            ]
            return (200, ["value": app])
        }

        let started = now()
        let reading = await core.runner.read(timeout: 4, extra: 0, wantPicture: false, format: "json")
        let elapsed = now() - started

        XCTAssertLessThan(elapsed, 3.2, "full-tree timeout should abort around ~2 s instead of waiting the full 4 s (took \(elapsed) s)")
        XCTAssertLessThanOrEqual(core.runner.nextLimits.value.children, 300, "nextLimits should degrade after full-tree timeout: \(core.runner.nextLimits.value)")
        XCTAssertTrue(reading.notes.contains { $0.contains("did not finish within") || $0.contains("did not answer") } || !reading.elements.isEmpty, "\(reading.notes)")
    }

    func testLightFlagCapsSnapshotDepthAndChildrenWithoutPollutingNextFullRead() async {
        let (core, wda, _) = makeCore(FakeWDA()) { $0.humanize = false }
        wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": "com.apple.Preferences"]]) }
        wda.source([("Button", "General")])

        let light = await core.call("look", ["light": true, "picture": false], session: "fast-voice")
        XCTAssertFalse(light.isError, light.text)
        XCTAssertFalse(light.text.contains("the read before timed out"), light.text)
        let settingsCalls = wda.bodies("POST /appium/settings")
        let fastVoiceLimitApplied = settingsCalls.contains { body in
            body["settings"]?["snapshotMaxDepth"]?.int == 16
                && body["settings"]?["snapshotMaxChildren"]?.int == 150
        }
        XCTAssertTrue(fastVoiceLimitApplied, "light: true must cap snapshot depth to 16 and children to 150: \(settingsCalls)")
        XCTAssertEqual(core.runner.nextLimits.value, .full, "light: true must not degrade nextLimits for subsequent standard reads")

        let normal = await core.call("look", ["picture": false], session: "fast-voice")
        XCTAssertFalse(normal.isError, normal.text)
        XCTAssertEqual(core.runner.limits.value, .full)
        XCTAssertEqual(core.runner.limits.value.depth, 50)
    }

    func testLightApprovedSendRejectsChangedConversationOrDraftAndAllowsUnchanged() async {
        func runApprovedSend(mutateWhileWaiting: @escaping @Sendable (ChatApp) -> Void) async -> (ToolResult, FakeWDA, ChatApp) {
            let wda = FakeWDA()
            let chat = ChatApp()
            chat.title.value = "Alice"
            chat.field.value = "See you tonight"
            chat.install(wda)
            let (core, _, _) = makeCore(wda) {
                $0.approvalWait = 2
                $0.humanize = false
            }

            let read = await core.call("look", ["light": true, "picture": false], session: "fast-voice")
            XCTAssertFalse(read.isError, read.text)
            let sendRef = read.text
                .split(separator: "\n")
                .compactMap { raw -> Int? in
                    let trimmed = raw.trimmingCharacters(in: .whitespaces)
                    guard trimmed.contains("\"发送\"") else { return nil }
                    return Int(trimmed.split(separator: " ").first ?? "")
                }
                .first
            XCTAssertNotNil(sendRef, "Expected numbered Send button in screen text: \(read.text)")

            let approveTask = Task {
                for _ in 0..<40 {
                    if let pending = core.pendingApproval {
                        mutateWhileWaiting(chat)
                        core.resolveApproval(id: pending.id, approved: true)
                        return
                    }
                    try? await Task.sleep(nanoseconds: 25_000_000)
                }
            }
            let result = await core.call("do", ["actions": [["tap": .number(Double(sendRef ?? 1))]], "light": true, "picture": false], session: "fast-voice")
            await approveTask.value
            return (result, wda, chat)
        }

        // 1. Switching conversation inside the same chat app while waiting for approval must refuse sending.
        let (switchedResult, switchedWDA, switchedChat) = await runApprovedSend { chat in
            chat.title.value = "Bob"
        }
        XCTAssertTrue(switchedResult.isError, switchedResult.text)
        XCTAssertTrue(switchedResult.text.contains("not_sent"), switchedResult.text)
        XCTAssertTrue(switchedWDA.bodies("POST /wda/tap").isEmpty)
        XCTAssertFalse(switchedChat.messages.value.contains("See you tonight"))

        // 2. Editing the message draft while waiting for approval must refuse sending.
        let (editedResult, editedWDA, editedChat) = await runApprovedSend { chat in
            chat.field.value = "Different draft"
        }
        XCTAssertTrue(editedResult.isError, editedResult.text)
        XCTAssertTrue(editedResult.text.contains("not_sent"), editedResult.text)
        XCTAssertTrue(editedWDA.bodies("POST /wda/tap").isEmpty)
        XCTAssertFalse(editedChat.messages.value.contains("Different draft"))

        // 3. Unchanged conversation and draft proceeds cleanly after approval.
        let (okResult, okWDA, okChat) = await runApprovedSend { _ in }
        XCTAssertFalse(okResult.isError, okResult.text)
        XCTAssertEqual(okWDA.bodies("POST /wda/tap").count, 1)
        XCTAssertEqual(okChat.messages.value.last, "See you tonight")
    }

    func testActionFinishedUptimeCapturesConfirmedInputBeforeDelayedPostActionRead() async throws {
        let (core, wda, _) = makeCore(FakeWDA()) {
            $0.humanize = false
            $0.readTimeout = 2.0
            $0.toolDeadline = 6.0
        }
        wda.source([("Button", "General")])

        let lookResult = await core.call("look", ["light": true, "picture": false], session: "fast-voice")
        XCTAssertFalse(lookResult.isError, lookResult.text)
        XCTAssertNil(lookResult.actionFinishedUptime, "Read-only look must not report a device input completion timestamp")

        let waitResult = await core.call("do", ["actions": [["wait": 30]], "light": true, "picture": false], session: "fast-voice")
        XCTAssertFalse(waitResult.isError, waitResult.text)
        XCTAssertNil(waitResult.actionFinishedUptime, "Wait-only actions must not report a device input completion timestamp")

        // Simulate a 500 ms delayed post-action screen refresh after an immediate tap.
        let tapCompletedAt = LockedBox<Double?>(nil)
        wda.set("POST /wda/tap") { _ in
            tapCompletedAt.value = now()
            return (200, ["value": .null])
        }
        wda.delay("GET /source", 0.5)

        let tapResult = await core.call("do", ["actions": [["tap": 1]], "light": true, "picture": false], session: "fast-voice")
        let returnedAt = now()

        XCTAssertFalse(tapResult.isError, tapResult.text)
        let confirmedAt = try XCTUnwrap(tapResult.actionFinishedUptime, "Confirmed tap must capture actionFinishedUptime")
        let tapAt = try XCTUnwrap(tapCompletedAt.value)
        XCTAssertLessThan(abs(confirmedAt - tapAt), 0.15, "actionFinishedUptime must reflect confirmed tap completion, not post-action read")
        XCTAssertGreaterThanOrEqual(returnedAt - confirmedAt, 0.4, "Post-action delayed screen read must be excluded from actionFinishedUptime")
    }

    func testVerifyLaunchOnlyConfirmsForegroundWithoutTreeOrScreenshotAndNeverFakesWrongApp() async throws {
        // 1. Confirmed foreground app returns immediately via activeAppInfo without /source or /screenshot.
        let wda = FakeWDA()
        let (core, _, _) = makeCore(wda) { $0.humanize = false }
        let sourceCalls = LockedBox(0)
        let screenshotCalls = LockedBox(0)
        let activeApp = LockedBox("com.apple.springboard")
        let activatedAt = LockedBox<Double?>(nil)

        wda.set("GET /source") { _ in
            sourceCalls.update { $0 += 1 }
            return (200, ["value": ["type": "XCUIElementTypeApplication", "label": "App", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": [["type": "XCUIElementTypeButton", "label": "OK", "rect": ["x": 20, "y": 100, "width": 80, "height": 44]]]]])
        }
        wda.set("GET /screenshot") { _ in
            screenshotCalls.update { $0 += 1 }
            return (200, ["value": ""])
        }
        wda.set("GET /wda/activeAppInfo") { _ in
            (200, ["value": ["bundleId": .string(activeApp.value), "name": .string(activeApp.value == "com.apple.calculator" ? "Calculator" : "Home")]])
        }
        wda.set("POST /wda/apps/activate") { _ in
            activeApp.value = "com.apple.calculator"
            activatedAt.value = now()
            return (200, ["value": .null])
        }

        let confirmed = await core.callTool(
            "do",
            arguments: #"{"actions":[{"launch":{"bundle":"com.apple.calculator"}}],"light":true,"picture":false,"verify_launch":true}"#,
            localTask: "owner-voice"
        )
        XCTAssertFalse(confirmed.isError, confirmed.text)
        XCTAssertEqual(confirmed.readApp, "com.apple.calculator")
        XCTAssertEqual(sourceCalls.value, 0, "Verified terminal launch must not take a trailing AX tree snapshot")
        XCTAssertEqual(screenshotCalls.value, 0, "Verified terminal launch must not capture a trailing screenshot")
        let confirmedUptime = try XCTUnwrap(confirmed.actionFinishedUptime)
        let activateUptime = try XCTUnwrap(activatedAt.value)
        XCTAssertLessThan(abs(confirmedUptime - activateUptime), 0.15)

        // 2. If another app stays in front, verify_launch must never fake success, never poll for 2 s,
        // and never trigger a trailing AX tree reread.
        let wrongWDA = FakeWDA()
        let (wrongCore, _, _) = makeCore(wrongWDA) {
            $0.humanize = false
            $0.quickRead = { false }
        }
        let wrongActiveAppCalls = LockedBox(0)
        let wrongSourceCalls = LockedBox(0)
        wrongWDA.set("GET /wda/activeAppInfo") { _ in
            wrongActiveAppCalls.update { $0 += 1 }
            return (200, ["value": ["bundleId": "com.apple.Preferences", "name": "Settings"]])
        }
        wrongWDA.set("GET /source") { _ in
            wrongSourceCalls.update { $0 += 1 }
            return (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Settings", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": []]])
        }
        wrongWDA.set("POST /wda/apps/activate") { _ in (200, ["value": .null]) }

        let fallback = await wrongCore.callTool(
            "do",
            arguments: #"{"actions":[{"launch":{"bundle":"com.apple.calculator"}}],"light":true,"picture":false,"verify_launch":true}"#,
            localTask: "owner-voice"
        )
        XCTAssertTrue(fallback.isError, fallback.text)
        XCTAssertEqual(fallback.readApp, "com.apple.Preferences", "Unconfirmed launch must report the actual foreground app instead of faking the requested bundle")
        XCTAssertEqual(wrongSourceCalls.value, 0, "Unconfirmed verify_launch must not trigger a trailing AX tree reread")
        XCTAssertLessThanOrEqual(wrongActiveAppCalls.value, 2, "Unconfirmed verify_launch must not poll activeAppInfo for 2 seconds")
    }

    func testStreamContinueConfirmsSameAppWithoutTreeOrScreenshotAndFallsBackOnSwitchSensitiveOrType() async throws {
        // 1. Consecutive plain taps with stream_continue: true dispatch with ZERO post-tap /source
        // reads, ZERO post-tap /wda/activeAppInfo polls, and ZERO screenshots, verifying follow-up
        // taps beforehand via lightweight single-point /poki/hit-check.
        let wda = FakeWDA()
        let (core, _, _) = makeCore(wda) { $0.humanize = false }
        let activeApp = LockedBox("com.apple.calculator")
        let sourceCalls = LockedBox(0)
        let activeAppCalls = LockedBox(0)
        let hitCheckCalls = LockedBox(0)
        let screenshotCalls = LockedBox(0)
        let tapCalls = LockedBox(0)
        let switchOnNextTap = LockedBox(false)

        wda.set("GET /wda/activeAppInfo") { _ in
            activeAppCalls.update { $0 += 1 }
            return (200, ["value": ["bundleId": .string(activeApp.value), "name": .string(activeApp.value == "com.apple.calculator" ? "Calculator" : "SpringBoard")]])
        }
        wda.set("POST /poki/hit-check") { body in
            hitCheckCalls.update { $0 += 1 }
            let x = body?["x"]?.double ?? 0
            if activeApp.value != "com.apple.calculator" {
                return (200, ["value": ["bundleId": "com.apple.springboard", "type": "Alert", "label": "Allow", "x": 40, "y": 300, "width": 310, "height": 180, "enabled": true]])
            }
            let (label, rx): (String, Double) = x < 100 ? ("5", 20) : (x < 190 ? ("Multiply", 110) : ("Equals", 200))
            return (200, ["value": ["bundleId": "com.apple.calculator", "type": "Button", "label": .string(label), "x": .number(rx), "y": 400, "width": 70, "height": 70, "enabled": true]])
        }
        wda.set("GET /source") { _ in
            sourceCalls.update { $0 += 1 }
            let buttons: [JSON] = activeApp.value == "com.apple.calculator"
                ? [
                    ["type": "XCUIElementTypeButton", "label": "5", "rect": ["x": 20, "y": 400, "width": 70, "height": 70]],
                    ["type": "XCUIElementTypeButton", "label": "Multiply", "rect": ["x": 110, "y": 400, "width": 70, "height": 70]],
                    ["type": "XCUIElementTypeButton", "label": "Equals", "rect": ["x": 200, "y": 400, "width": 70, "height": 70]],
                ]
                : [
                    ["type": "XCUIElementTypeAlert", "label": "Allow", "rect": ["x": 40, "y": 300, "width": 310, "height": 180], "children": [
                        ["type": "XCUIElementTypeButton", "label": "Cancel", "rect": ["x": 60, "y": 420, "width": 120, "height": 44]],
                    ]],
                ]
            return (200, ["value": ["type": "XCUIElementTypeApplication", "label": "App", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": .array(buttons)]])
        }
        wda.set("GET /screenshot") { _ in
            screenshotCalls.update { $0 += 1 }
            return (200, ["value": ""])
        }
        wda.set("POST /wda/tap") { _ in
            tapCalls.update { $0 += 1 }
            if switchOnNextTap.value {
                activeApp.value = "com.apple.springboard"
            }
            return (200, ["value": .null])
        }

        let initialLook = await core.callTool(
            "look",
            arguments: #"{"light":true,"full":false,"picture":false}"#,
            localTask: "owner-voice"
        )
        XCTAssertFalse(initialLook.isError, initialLook.text)
        XCTAssertEqual(sourceCalls.value, 1)
        XCTAssertEqual(screenshotCalls.value, 0)
        let activeAppCallsAfterLook = activeAppCalls.value

        let tap1 = await core.callTool(
            "do",
            arguments: #"{"actions":[{"tap":1}],"light":true,"picture":false,"stream_continue":true}"#,
            localTask: "owner-voice"
        )
        switchOnNextTap.value = true
        let tap2 = await core.callTool(
            "do",
            arguments: #"{"actions":[{"tap":2}],"light":true,"picture":false,"stream_continue":true}"#,
            localTask: "owner-voice"
        )
        XCTAssertFalse(tap1.isError, tap1.text)
        XCTAssertFalse(tap2.isError, tap2.text)
        XCTAssertTrue(tap1.text.contains("stream_step: same_screen_dispatched"), tap1.text)
        XCTAssertTrue(tap2.text.contains("stream_step: same_screen_dispatched"), tap2.text)
        XCTAssertEqual(tap1.readApp, "com.apple.calculator")
        XCTAssertEqual(tap2.readApp, "com.apple.calculator")
        XCTAssertNotNil(tap1.actionFinishedUptime)
        XCTAssertNotNil(tap2.actionFinishedUptime)
        XCTAssertEqual(tapCalls.value, 2)
        XCTAssertEqual(sourceCalls.value, 1, "Zero post-tap /source reads during same-screen stream_continue burst")
        XCTAssertEqual(activeAppCalls.value, activeAppCallsAfterLook, "Zero post-tap /wda/activeAppInfo polls during stream_continue burst")
        XCTAssertEqual(hitCheckCalls.value, 1, "Tap #2 runs lightweight single-point pre-tap hit-check")
        XCTAssertEqual(screenshotCalls.value, 0, "Same-screen stream_continue taps must not capture screenshots or holdUntilStill")

        // 2. After tap2 triggered a foreground switch to SpringBoard, tap3's pre-tap hit-check
        // must stop BEFORE sending tap3 (`not_sent: target_changed`) and return the fresh screen.
        let switchedTap = await core.callTool(
            "do",
            arguments: #"{"actions":[{"tap":3}],"light":true,"picture":false,"stream_continue":true}"#,
            localTask: "owner-voice"
        )
        XCTAssertFalse(switchedTap.text.contains("stream_step: same_screen_dispatched"), switchedTap.text)
        XCTAssertTrue(switchedTap.text.contains("not_sent: target_changed"), switchedTap.text)
        XCTAssertEqual(switchedTap.readApp, "com.apple.springboard")
        XCTAssertEqual(tapCalls.value, 2, "Follow-up tap after foreground switch must be stopped BEFORE touching the screen")
        XCTAssertEqual(sourceCalls.value, 2, "One necessary read returns the new SpringBoard alert screen")

        // 3. Sensitive send tap and `type` must never bypass approval or input readback even with stream_continue: true.
        let chatWDA = FakeWDA()
        let chat = ChatApp()
        chat.title.value = "Alice"
        chat.field.value = "Draft"
        chat.install(chatWDA)
        let (chatCore, _, _) = makeCore(chatWDA) {
            $0.approvalWait = 0.2
            $0.humanize = false
        }
        let chatLook = await chatCore.callTool(
            "look",
            arguments: #"{"light":true,"full":false,"picture":false}"#,
            localTask: "owner-voice"
        )
        XCTAssertFalse(chatLook.isError, chatLook.text)
        let sendRef = chatLook.text
            .split(separator: "\n")
            .compactMap { raw -> Int? in
                let trimmed = raw.trimmingCharacters(in: .whitespaces)
                guard trimmed.contains("\"发送\"") else { return nil }
                return Int(trimmed.split(separator: " ").first ?? "")
            }
            .first
        let resolvedSendRef = try XCTUnwrap(sendRef, "Expected Send button in chat screen: \(chatLook.text)")

        let blockedSend = await chatCore.callTool(
            "do",
            arguments: #"{"actions":[{"tap":\#(resolvedSendRef)}],"light":true,"picture":false,"stream_continue":true}"#,
            localTask: "owner-voice"
        )
        XCTAssertFalse(blockedSend.text.contains("stream_step: same_screen_dispatched"), blockedSend.text)
        XCTAssertTrue(blockedSend.waitingForOwner || blockedSend.text.contains("not_sent") || blockedSend.text.contains("approval"), blockedSend.text)
        XCTAssertTrue(chatWDA.bodies("POST /wda/tap").isEmpty, "Sensitive tap must never bypass approval when stream_continue is set")

        let typed = await chatCore.callTool(
            "do",
            arguments: #"{"actions":[{"type":"hello"}],"light":true,"picture":false,"stream_continue":true}"#,
            localTask: "owner-voice"
        )
        XCTAssertFalse(typed.isError, typed.text)
        XCTAssertTrue(chat.field.value.contains("hello"), "Expected type action to deliver text")
        XCTAssertFalse(typed.text.contains("stream_step: same_screen_dispatched"), "type must always perform full input readback")
    }

    func testStreamContinueRejectsSameLabelAndFrameWithDifferentIdentifier() async {
        let wda = FakeWDA()
        let (core, _, _) = makeCore(wda) { $0.humanize = false }
        let changed = LockedBox(false)
        wda.set("GET /wda/activeAppInfo") { _ in
            (200, ["value": ["bundleId": "com.example.shop", "name": "Shop"]])
        }
        wda.set("GET /source") { _ in
            let name: JSON = changed.value ? "replacement" : "original"
            let children: [JSON] = [
                ["type": "XCUIElementTypeButton", "label": "Next", "rect": ["x": 40, "y": 380, "width": 120, "height": 44]],
                ["type": "XCUIElementTypeButton", "name": name, "label": "Continue", "rect": ["x": 200, "y": 380, "width": 120, "height": 44]],
            ]
            return (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Shop", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": .array(children)]])
        }
        wda.set("POST /wda/tap") { _ in
            changed.value = true
            return (200, ["value": .null])
        }
        let look = await core.tool("look", arguments: #"{"light":true,"picture":false}"#)
        XCTAssertFalse(look.isError, look.text)
        let step = await core.tool("do", arguments: #"{"actions":[{"tap":1}],"light":true,"picture":false,"stream_continue":true}"#)
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1)
        XCTAssertFalse(step.text.contains("stream_step: same_screen_confirmed"), step.text)
    }

    func testStreamContinueDetectsSameAppAlertPageSwitchAndPreventsStaleApprovalReuse() async throws {
        // 1. In-app Alert inside the SAME bundle ID must stop follow-up tap2 BEFORE tapping Delete
        // via single-point hit-check, return the refreshed Alert screen, and gate Delete behind approval.
        do {
            let wda = FakeWDA()
            let (core, _, _) = makeCore(wda) {
                $0.approvalWait = 0
                $0.humanize = false
            }
            let showingAlert = LockedBox(false)
            wda.set("GET /wda/activeAppInfo") { _ in
                (200, ["value": ["bundleId": "com.example.shop", "name": "Shop"]])
            }
            wda.set("POST /poki/hit-check") { _ in
                if showingAlert.value {
                    return (200, ["value": ["bundleId": "com.example.shop", "type": "Button", "label": "Delete", "x": 200, "y": 380, "width": 120, "height": 44, "enabled": true]])
                }
                return (200, ["value": ["bundleId": "com.example.shop", "type": "Button", "label": "Next", "x": 200, "y": 380, "width": 120, "height": 44, "enabled": true]])
            }
            wda.set("GET /source") { _ in
                let children: [JSON] = showingAlert.value
                    ? [
                        ["type": "XCUIElementTypeAlert", "label": "Confirm", "rect": ["x": 20, "y": 240, "width": 350, "height": 220], "children": [
                            ["type": "XCUIElementTypeButton", "label": "Cancel", "rect": ["x": 40, "y": 380, "width": 120, "height": 44]],
                            ["type": "XCUIElementTypeButton", "label": "Delete", "rect": ["x": 200, "y": 380, "width": 120, "height": 44]],
                        ]],
                    ]
                    : [
                        ["type": "XCUIElementTypeButton", "label": "Select", "rect": ["x": 40, "y": 380, "width": 120, "height": 44]],
                        ["type": "XCUIElementTypeButton", "label": "Next", "rect": ["x": 200, "y": 380, "width": 120, "height": 44]],
                    ]
                return (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Shop", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": .array(children)]])
            }
            wda.set("POST /wda/tap") { _ in
                showingAlert.value = true
                return (200, ["value": .null])
            }

            let look = await core.tool("look", arguments: #"{"light":true,"picture":false}"#)
            XCTAssertFalse(look.isError, look.text)

            let step1 = await core.tool("do", arguments: #"{"actions":[{"tap":1}],"light":true,"picture":false,"stream_continue":true}"#)
            XCTAssertTrue(step1.text.contains("stream_step: same_screen_dispatched"), step1.text)
            XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1)

            // Follow-up tap 2 aimed at old "Next" where in-app Alert's "Delete" now sits MUST be stopped BEFORE tapping.
            let step2 = await core.tool("do", arguments: #"{"actions":[{"tap":2}],"light":true,"picture":false,"stream_continue":true}"#)
            XCTAssertTrue(step2.text.contains("not_sent: target_changed"), "In-app Alert must stop follow-up tap before touching Delete: \(step2.text)")
            XCTAssertTrue(step2.text.contains("Delete"), step2.text)
            XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1, "Unapproved Delete inside in-app Alert must never be tapped")

            let deleteRef = step2.text
                .split(separator: "\n")
                .compactMap { raw -> Int? in
                    let trimmed = raw.trimmingCharacters(in: .whitespaces)
                    guard trimmed.contains("\"Delete\"") else { return nil }
                    let cleaned = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "+~"))
                    return Int(cleaned.split(separator: " ").first ?? "")
                }
                .first
            let resolvedDeleteRef = try XCTUnwrap(deleteRef, "Expected live Delete button ref in refreshed alert screen: \(step2.text)")

            let step3 = await core.tool("do", arguments: #"{"actions":[{"tap":\#(resolvedDeleteRef)}],"light":true,"picture":false,"stream_continue":true}"#)
            XCTAssertTrue(step3.text.contains("approval_required") || step3.text.contains("not_sent"), step3.text)
            XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1, "Unapproved Delete inside in-app Alert must never be tapped")
        }

        // 2. Same-app page navigation (fallback path when runner has NO /poki/hit-check route):
        // replacing Next/Continue with Back/Pay $500 must stop follow-up tap2 BEFORE tapping Pay $500.
        do {
            let wda = FakeWDA()
            let (core, _, _) = makeCore(wda) {
                $0.approvalWait = 0
                $0.humanize = false
            }
            let navigated = LockedBox(false)
            wda.set("GET /wda/activeAppInfo") { _ in
                (200, ["value": ["bundleId": "com.example.shop", "name": "Shop"]])
            }
            wda.set("GET /source") { _ in
                let children: [JSON] = navigated.value
                    ? [
                        ["type": "XCUIElementTypeButton", "label": "Back", "rect": ["x": 16, "y": 100, "width": 358, "height": 44]],
                        ["type": "XCUIElementTypeButton", "label": "Pay $500", "rect": ["x": 16, "y": 160, "width": 358, "height": 44]],
                    ]
                    : [
                        ["type": "XCUIElementTypeButton", "label": "Next", "rect": ["x": 16, "y": 100, "width": 358, "height": 44]],
                        ["type": "XCUIElementTypeButton", "label": "Continue", "rect": ["x": 16, "y": 160, "width": 358, "height": 44]],
                    ]
                return (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Shop", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": .array(children)]])
            }
            wda.set("POST /wda/tap") { _ in
                navigated.value = true
                return (200, ["value": .null])
            }

            _ = await core.tool("look", arguments: #"{"light":true,"picture":false}"#)
            let step1 = await core.tool("do", arguments: #"{"actions":[{"tap":1}],"light":true,"picture":false,"stream_continue":true}"#)
            XCTAssertTrue(step1.text.contains("stream_step: same_screen_dispatched"), step1.text)
            XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1)

            // No /poki/hit-check -> pre-tap lightweight tree fallback catches the same-app page switch BEFORE tapping Pay $500.
            let step2 = await core.tool("do", arguments: #"{"actions":[{"tap":2}],"light":true,"picture":false,"stream_continue":true}"#)
            XCTAssertTrue(step2.text.contains("not_sent: target_changed"), "Same-app page switch must stop tap 2 before hitting Pay $500: \(step2.text)")
            XCTAssertTrue(step2.text.contains("Pay $500"), step2.text)
            XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1, "Pay $500 on navigated same-app page must never be tapped unapproved")

            let payRef = step2.text
                .split(separator: "\n")
                .compactMap { raw -> Int? in
                    let trimmed = raw.trimmingCharacters(in: .whitespaces)
                    guard trimmed.contains("\"Pay $500\"") else { return nil }
                    let cleaned = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "+~"))
                    return Int(cleaned.split(separator: " ").first ?? "")
                }
                .first
            let resolvedPayRef = try XCTUnwrap(payRef, "Expected Pay $500 ref in navigated screen: \(step2.text)")

            let step3 = await core.tool("do", arguments: #"{"actions":[{"tap":\#(resolvedPayRef)}],"light":true,"picture":false,"stream_continue":true}"#)
            XCTAssertTrue(step3.text.contains("approval_required") || step3.text.contains("not_sent"), step3.text)
            XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1, "Pay $500 on navigated same-app page must never be tapped unapproved")
        }

        // 3. A pre-existing approval grant (even on byOwnersVoice core.tool) must not carry over after
        // a stream_continue tap mutates the phone, and unavailable hit-check must block blind continuation.
        do {
            let wda = FakeWDA()
            let (core, _, _) = makeCore(wda) {
                $0.approvalWait = 0
                $0.humanize = false
            }
            let failHitCheck = LockedBox(false)
            wda.set("GET /wda/activeAppInfo") { _ in
                (200, ["value": ["bundleId": "com.example.shop", "name": "Shop"]])
            }
            wda.set("POST /poki/hit-check") { _ in
                if failHitCheck.value {
                    return (500, ["value": ["error": "timeout"]])
                }
                return (200, ["value": ["bundleId": "com.example.shop", "type": "Button", "label": "Option B", "x": 196, "y": 100, "width": 160, "height": 44, "enabled": true]])
            }
            wda.set("GET /source") { _ in
                return (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Shop", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": [
                    ["type": "XCUIElementTypeButton", "label": "Option A", "rect": ["x": 16, "y": 100, "width": 160, "height": 44]],
                    ["type": "XCUIElementTypeButton", "label": "Option B", "rect": ["x": 196, "y": 100, "width": 160, "height": 44]],
                    ["type": "XCUIElementTypeButton", "label": "Option C", "rect": ["x": 16, "y": 160, "width": 160, "height": 44]],
                    ["type": "XCUIElementTypeButton", "label": "Pay $500", "rect": ["x": 196, "y": 160, "width": 160, "height": 44]],
                ]]])
            }
            wda.set("POST /wda/tap") { _ in (200, ["value": .null]) }

            _ = await core.tool("look", arguments: #"{"light":true,"picture":false}"#)
            _ = await core.tool("do", arguments: #"{"actions":[{"tap":4}],"light":true,"picture":false}"#)
            let card = try XCTUnwrap(core.pendingApproval)
            core.resolveApproval(id: card.id, approved: true)

            // A streamed tap runs on another button, invalidating the earlier unused approval grant.
            let midTap = await core.tool("do", arguments: #"{"actions":[{"tap":1}],"light":true,"picture":false,"stream_continue":true}"#)
            XCTAssertTrue(midTap.text.contains("stream_step: same_screen_dispatched"), midTap.text)
            XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1)

            // Retrying tap 4 must NOT consume the pre-stream grant.
            let retryPay = await core.tool("do", arguments: #"{"actions":[{"tap":4}],"light":true,"picture":false}"#)
            XCTAssertTrue(retryPay.text.contains("approval_required") || retryPay.text.contains("not_sent"), retryPay.text)
            XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1, "Stale approval grant from before stream_continue must never be reused")

            // When pre-tap live verification fails, stale refs are cleared and neither tap executes blindly.
            failHitCheck.value = true
            let blockedTap = await core.tool("do", arguments: #"{"actions":[{"tap":2}],"light":true,"picture":false,"stream_continue":true}"#)
            XCTAssertTrue(blockedTap.isError || blockedTap.text.contains("not_sent: target_changed"), blockedTap.text)
            XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1, "Unavailable live target verification must block follow-up tap before touching screen")

            let blindTap = await core.tool("do", arguments: #"{"actions":[{"tap":3}],"light":true,"picture":false,"stream_continue":true}"#)
            XCTAssertTrue(blindTap.isError || blindTap.text.contains("no element 3") || blindTap.text.contains("not_sent"), blindTap.text)
            XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1, "Blind tap after evidence loss must not execute")
        }
    }

    func testDynamicIslandSafeAreaAvoidsIslandWithoutBlockingTopCornerButtons() async throws {
        // iPhone 16 Pro portrait: 402x874 logical points, real top safe-area inset 62 pt.
        let iPhone16Pro = TopSafeAreaGeometry(topInset: 62, hasDynamicIsland: true)
        let wda = FakeWDA()
        let (core, _, _) = makeCore(wda) {
            $0.humanize = false
            $0.topSafeArea = { iPhone16Pro }
        }
        wda.set("GET /wda/screen") { _ in (200, ["value": ["screenSize": ["width": 402, "height": 874]]]) }
        wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": "com.apple.mobiletimer", "name": "Clock"]]) }
        wda.set("GET /source") { _ in
            (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Clock", "rect": ["x": 0, "y": 0, "width": 402, "height": 874], "children": [
                // Top-center Live Activity pill inside Dynamic Island cutout -> excluded from listable.
                ["type": "XCUIElementTypeOther", "label": "Poki Live Activity", "rect": ["x": 120, "y": 12, "width": 162, "height": 37]],
                // Top-left Edit button (outside horizontal Dynamic Island cutout) -> listed & tappable.
                ["type": "XCUIElementTypeButton", "label": "Edit", "rect": ["x": 16, "y": 18, "width": 56, "height": 36]],
                // Top-right Add Alarm "+" button in nav bar -> listed & tappable.
                ["type": "XCUIElementTypeButton", "label": "Add", "rect": ["x": 342, "y": 62, "width": 44, "height": 44]],
                // Wide top header control overlapping Dynamic Island bottom edge -> clamped safely below y = 64.
                ["type": "XCUIElementTypeButton", "label": "Alarms Header", "rect": ["x": 100, "y": 24, "width": 200, "height": 70]],
            ]]])
        }
        wda.set("POST /wda/tap") { _ in (200, ["value": .null]) }

        let look = await core.callTool("look", arguments: #"{"light":true,"picture":false}"#, localTask: "owner-voice")
        XCTAssertFalse(look.isError, look.text)
        XCTAssertFalse(look.text.contains("Poki Live Activity"), "Dynamic Island Live Activity must never be listed: \(look.text)")
        XCTAssertTrue(look.text.contains("\"Edit\""), "Top-left corner button must stay listed: \(look.text)")
        XCTAssertTrue(look.text.contains("\"Add\""), "Top-right '+' button must stay listed: \(look.text)")

        // 1. Direct coordinate tap inside the Dynamic Island cutout [201, 30] must be refused before sending.
        let blockedIsland = await core.callTool("do", arguments: #"{"actions":[{"tap":[201,30]}],"light":true,"picture":false}"#, localTask: "owner-voice")
        XCTAssertTrue(blockedIsland.text.contains("Dynamic Island") && blockedIsland.text.contains("nothing was sent"), blockedIsland.text)
        XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty, "Tap inside Dynamic Island cutout must never reach the runner")

        // 2. Top-left Edit (ref 1) and top-right Add '+' (ref 2) must remain tappable.
        let editTap = await core.callTool("do", arguments: #"{"actions":[{"tap":1}],"light":true,"picture":false}"#, localTask: "owner-voice")
        XCTAssertFalse(editTap.isError, editTap.text)
        let addTap = await core.callTool("do", arguments: #"{"actions":[{"tap":2}],"light":true,"picture":false}"#, localTask: "owner-voice")
        XCTAssertFalse(addTap.isError, addTap.text)

        // 3. Partially overlapping top header control (ref 3, y: 24..94, centre y: 59 inside cutout!)
        // must be clamped safely below the 62 pt cutout (y >= 64) rather than hitting the Dynamic Island.
        let clampedTap = await core.callTool("do", arguments: #"{"actions":[{"tap":3}],"light":true,"picture":false}"#, localTask: "owner-voice")
        XCTAssertFalse(clampedTap.isError, clampedTap.text)
        let tapBodies = wda.bodies("POST /wda/tap")
        XCTAssertEqual(tapBodies.count, 3)
        let clampedY = try XCTUnwrap(tapBodies.last?["y"]?.double)
        XCTAssertGreaterThanOrEqual(clampedY, 64, "Tap on control overlapping Dynamic Island must clamp below safeAreaTop + margin")

        // 4. Non-island device (notch, topInset 47) and landscape orientation have nil Dynamic Island cutout.
        let notchPhone = TopSafeAreaGeometry(topInset: 47, hasDynamicIsland: false)
        XCTAssertNil(notchPhone.dynamicIslandRect(on: ScreenSize(width: 390, height: 844)))
        XCTAssertNil(iPhone16Pro.dynamicIslandRect(on: ScreenSize(width: 874, height: 402)))

        // 5. Clearing task origin with switching: false (Fast Voice talkEnded) prevents a later idle
        // finishTask(ifNoLocalWorkspace: true) from yanking the user out of a third-party app back to Poki.
        let stayWDA = FakeWDA()
        let (stayCore, _, _) = makeCore(stayWDA) { $0.humanize = false }
        let stayApp = LockedBox("nz.zheha.poki")
        let activatedBundles = LockedBox<[String]>([])
        stayWDA.set("GET /wda/activeAppInfo") { _ in
            (200, ["value": ["bundleId": .string(stayApp.value), "name": .string(stayApp.value == "nz.zheha.poki" ? "Poki" : "ThirdParty")]])
        }
        stayWDA.set("POST /wda/apps/activate") { body in
            let bundle = body?["bundleId"]?.string ?? ""
            activatedBundles.update { $0.append(bundle) }
            stayApp.value = bundle
            return (200, ["value": .null])
        }
        _ = await stayCore.callTool(
            "do",
            arguments: #"{"actions":[{"launch":{"bundle":"com.example.thirdparty"}}],"light":true,"picture":false,"verify_launch":true}"#,
            localTask: "owner-voice"
        )
        XCTAssertEqual(activatedBundles.value, ["com.example.thirdparty"])

        let silentClear = await stayCore.finishTask(switching: false, localTask: "owner-voice")
        XCTAssertNil(silentClear)
        let idleReturn = await stayCore.finishTask(ifNoLocalWorkspace: true)
        XCTAssertNil(idleReturn, "Idle standby after Fast Voice must not return to Poki once origin was cleared")
        XCTAssertEqual(activatedBundles.value, ["com.example.thirdparty"], "Poki must never be re-activated on idle standby")
    }

    func testStreamContinuePreservesAutomationReadyReferencesAndGuardsSameNameDifferentIDCoordsAndTypeRef() async throws {
        // 1. Real-device `.automationReady(revision:)` state: consecutive `stream_continue` ref taps
        // must keep `.references` evidence so Calculator taps 1 -> 2 -> 3 succeed in one turn without
        // forcing an extra `look`, while stripping `.screenshot` so coordinate taps remain gated.
        do {
            let wda = FakeWDA()
            let (core, _, host) = makeCore(wda) { $0.humanize = false }
            host.state.value = .automationReady(revision: 7)
            let sourceCalls = LockedBox(0)
            let tapCalls = LockedBox(0)
            wda.set("GET /wda/activeAppInfo") { _ in
                (200, ["value": ["bundleId": "com.apple.calculator", "name": "Calculator"]])
            }
            wda.set("POST /poki/hit-check") { body in
                let x = body?["x"]?.double ?? 0
                let (label, rx): (String, Double) = x < 100 ? ("5", 20) : (x < 190 ? ("Multiply", 110) : ("Equals", 200))
                return (200, ["value": ["bundleId": "com.apple.calculator", "type": "Button", "label": .string(label), "identifier": .string(label), "x": .number(rx), "y": 400, "width": 70, "height": 70, "enabled": true]])
            }
            wda.set("GET /source") { _ in
                sourceCalls.update { $0 += 1 }
                return (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Calculator", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": [
                    ["type": "XCUIElementTypeButton", "label": "5", "name": "5", "rect": ["x": 20, "y": 400, "width": 70, "height": 70]],
                    ["type": "XCUIElementTypeButton", "label": "Multiply", "name": "Multiply", "rect": ["x": 110, "y": 400, "width": 70, "height": 70]],
                    ["type": "XCUIElementTypeButton", "label": "Equals", "name": "Equals", "rect": ["x": 200, "y": 400, "width": 70, "height": 70]],
                ]]])
            }
            wda.set("POST /wda/tap") { _ in
                tapCalls.update { $0 += 1 }
                return (200, ["value": .null])
            }

            let initial = await core.callTool("look", arguments: #"{"light":true,"full":false,"picture":false}"#, localTask: "owner-voice")
            XCTAssertFalse(initial.isError, initial.text)

            let tap1 = await core.callTool("do", arguments: #"{"actions":[{"tap":1}],"light":true,"picture":false,"stream_continue":true}"#, localTask: "owner-voice")
            let tap2 = await core.callTool("do", arguments: #"{"actions":[{"tap":2}],"light":true,"picture":false,"stream_continue":true}"#, localTask: "owner-voice")
            let tap3 = await core.callTool("do", arguments: #"{"actions":[{"tap":3}],"light":true,"picture":false,"stream_continue":true}"#, localTask: "owner-voice")
            XCTAssertFalse(tap1.isError, tap1.text)
            XCTAssertFalse(tap2.isError, tap2.text)
            XCTAssertFalse(tap3.isError, tap3.text)
            XCTAssertTrue(tap1.text.contains("stream_step: same_screen_dispatched"), tap1.text)
            XCTAssertTrue(tap2.text.contains("stream_step: same_screen_dispatched"), tap2.text)
            XCTAssertTrue(tap3.text.contains("stream_step: same_screen_dispatched"), tap3.text)
            XCTAssertEqual(tapCalls.value, 3, "All 3 consecutive taps must succeed under .automationReady")
            XCTAssertEqual(sourceCalls.value, 1, "Zero extra /source reads during 3-tap burst under .automationReady")

            // Coordinate tap must still be blocked under .automationReady because `.screenshot` is stripped.
            let coordTap = await core.callTool("do", arguments: #"{"actions":[{"tap":[55,435]}],"light":true,"picture":false}"#, localTask: "owner-voice")
            XCTAssertTrue(coordTap.isError && coordTap.text.contains("Call look"), coordTap.text)
            XCTAssertEqual(tapCalls.value, 3)
        }

        // 2. Same-name, different-identifier control must NEVER pass pre-tap hit-check (even with host `.running`).
        do {
            let wda = FakeWDA()
            let (core, _, _) = makeCore(wda) { $0.humanize = false }
            let page2 = LockedBox(false)
            wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": "com.example.shop", "name": "Shop"]]) }
            wda.set("POST /poki/hit-check") { _ in
                let id = page2.value ? "confirm_payment" : "confirm_step1"
                return (200, ["value": ["bundleId": "com.example.shop", "type": "Button", "label": "Confirm", "identifier": .string(id), "x": 200, "y": 380, "width": 120, "height": 44, "enabled": true]])
            }
            wda.set("GET /source") { _ in
                let id = page2.value ? "confirm_payment" : "confirm_step1"
                return (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Shop", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": [
                    ["type": "XCUIElementTypeButton", "label": "Select", "name": "select_btn", "rect": ["x": 40, "y": 380, "width": 120, "height": 44]],
                    ["type": "XCUIElementTypeButton", "label": "Confirm", "name": .string(id), "rect": ["x": 200, "y": 380, "width": 120, "height": 44]],
                ]]])
            }
            wda.set("POST /wda/tap") { _ in
                page2.value = true
                return (200, ["value": .null])
            }

            _ = await core.tool("look", arguments: #"{"light":true,"picture":false}"#)
            let tap1 = await core.tool("do", arguments: #"{"actions":[{"tap":1}],"light":true,"picture":false,"stream_continue":true}"#)
            XCTAssertTrue(tap1.text.contains("stream_step: same_screen_dispatched"), tap1.text)
            let tap2 = await core.tool("do", arguments: #"{"actions":[{"tap":2}],"light":true,"picture":false,"stream_continue":true}"#)
            XCTAssertTrue(tap2.text.contains("not_sent: target_changed"), "Same-label different-identifier control must be blocked: \(tap2.text)")
            XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1)
        }

        // 3. Without revision checks (`.running`), both coordinate taps and `type ref` after `stream_continue`
        // must verify the live screen/target and block when a page switch or different-ID field appears.
        do {
            let wda = FakeWDA()
            let (core, _, _) = makeCore(wda) { $0.humanize = false }
            let switched = LockedBox(false)
            wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": "com.example.shop", "name": "Shop"]]) }
            wda.set("POST /poki/hit-check") { _ in
                if switched.value {
                    return (200, ["value": ["bundleId": "com.example.shop", "type": "TextField", "label": "Note", "identifier": "card_number", "x": 40, "y": 220, "width": 300, "height": 44, "enabled": true]])
                }
                return (200, ["value": ["bundleId": "com.example.shop", "type": "TextField", "label": "Note", "identifier": "note_field", "x": 40, "y": 220, "width": 300, "height": 44, "enabled": true]])
            }
            wda.set("GET /source") { _ in
                let children: [JSON] = switched.value
                    ? [
                        ["type": "XCUIElementTypeButton", "label": "Back", "name": "back_btn", "rect": ["x": 40, "y": 380, "width": 120, "height": 44]],
                        ["type": "XCUIElementTypeTextField", "label": "Note", "name": "card_number", "rect": ["x": 40, "y": 220, "width": 300, "height": 44]],
                        ["type": "XCUIElementTypeButton", "label": "Pay $500", "name": "pay_btn", "rect": ["x": 200, "y": 380, "width": 120, "height": 44]],
                    ]
                    : [
                        ["type": "XCUIElementTypeButton", "label": "Next", "name": "next_btn", "rect": ["x": 40, "y": 380, "width": 120, "height": 44]],
                        ["type": "XCUIElementTypeTextField", "label": "Note", "name": "note_field", "rect": ["x": 40, "y": 220, "width": 300, "height": 44]],
                        ["type": "XCUIElementTypeButton", "label": "Continue", "name": "continue_btn", "rect": ["x": 200, "y": 380, "width": 120, "height": 44]],
                    ]
                return (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Shop", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": .array(children)]])
            }
            wda.set("POST /wda/tap") { _ in
                switched.value = true
                return (200, ["value": .null])
            }
            wda.set("POST /wda/keys") { _ in (200, ["value": .null]) }

            // 3a. Coordinate tap after stream_continue on switched page must stop BEFORE touching Pay $500.
            _ = await core.tool("look", arguments: #"{"light":true,"picture":false}"#)
            _ = await core.tool("do", arguments: #"{"actions":[{"tap":1}],"light":true,"picture":false,"stream_continue":true}"#)
            let blockedCoord = await core.tool("do", arguments: #"{"actions":[{"tap":[260,402]}],"light":true,"picture":false}"#)
            XCTAssertTrue(blockedCoord.text.contains("not_sent: target_changed"), "Coordinate tap after page switch must be blocked: \(blockedCoord.text)")
            XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1)

            // 3b. `type` with `ref` after stream_continue when Note field changed identifier must stop BEFORE typing.
            let (typingCore, _, _) = makeCore(wda) { $0.humanize = false }
            switched.value = false
            _ = await typingCore.tool("look", arguments: #"{"light":true,"picture":false}"#)
            let startType = await typingCore.tool("do", arguments: #"{"actions":[{"tap":1}],"light":true,"picture":false,"stream_continue":true}"#)
            XCTAssertTrue(startType.text.contains("stream_step: same_screen_dispatched"), startType.text)
            XCTAssertTrue(switched.value)
            XCTAssertEqual(wda.bodies("POST /wda/tap").count, 2)
            let blockedType = await typingCore.tool("do", arguments: #"{"actions":[{"type":"hello","ref":2}],"light":true,"picture":false}"#)
            XCTAssertTrue(blockedType.text.contains("not_sent: target_changed"), "type ref after page/identifier change must be blocked: \(blockedType.text)")
            XCTAssertEqual(wda.bodies("POST /wda/tap").count, 2, "Blocked type ref must not tap the replaced field")
            XCTAssertTrue(wda.bodies("POST /wda/keys").isEmpty, "Blocked type ref must not send any keystrokes")
        }
    }

    func testVerifyLaunchSkipsPollingWhenTransportConfirmsAndVoiceFinishPreservesOtherTaskDecisions() async throws {
        // 1. In-process transport (`confirmsLaunchInFront == true`) returns immediately from verify_launch
        // with ZERO post-launch activeAppInfo polling and ZERO trailing AX tree reads.
        final class ConfirmingLaunchTransport: HTTPTransport, @unchecked Sendable {
            let base: FakeWDA
            let confirmsLaunchInFront = true
            init(_ base: FakeWDA) { self.base = base }
            func send(method: String, url: URL, body: Data?, timeout: Double) async throws -> (status: Int, body: Data) {
                try await base.send(method: method, url: url, body: body, timeout: timeout)
            }
        }
        for failActivation in [false, true] {
            let wda = FakeWDA()
            let activeAppCalls = LockedBox(0)
            let sourceCalls = LockedBox(0)
            wda.set("GET /wda/activeAppInfo") { _ in
                activeAppCalls.update { $0 += 1 }
                return (200, ["value": ["bundleId": "nz.zheha.poki", "name": "Poki"]])
            }
            wda.set("GET /source") { _ in
                sourceCalls.update { $0 += 1 }
                return (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Calculator", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": []]])
            }
            wda.set("POST /wda/apps/activate") { _ in
                if failActivation { return (500, ["value": ["error": "activation failed"]]) }
                return (200, ["value": .null])
            }

            var config = CoreConfig(approvalWait: 0.3, toolDeadline: 6, actionCap: 3, readTimeout: 1, busyWait: 0.2, treeFormat: "json", humanize: false)
            config.resolveInstalledApp = { $0 == "com.apple.calculator" ? $0 : nil }
            let core = PokiCore(config: config, host: FakeHost(), transport: ConfirmingLaunchTransport(wda))
            let result = await core.callTool(
                "do",
                arguments: #"{"actions":[{"launch":{"bundle":"com.apple.calculator"}}],"light":true,"picture":false,"verify_launch":true}"#,
                localTask: "owner-voice"
            )
            if failActivation {
                XCTAssertTrue(result.isError, result.text)
                XCTAssertTrue(wda.sent.contains("POST /wda/apps/activate"))
                XCTAssertEqual(sourceCalls.value, 0, "Failed activation must not fetch a trailing tree")
                XCTAssertLessThanOrEqual(activeAppCalls.value, 1)
                continue
            }
            XCTAssertFalse(result.isError, result.text)
            XCTAssertEqual(result.readApp, "com.apple.calculator")
            XCTAssertEqual(sourceCalls.value, 0, "In-process verify_launch must never read trailing AX tree")
            // Only the task-origin lookup before the launch may query activeAppInfo; zero post-launch polling.
            XCTAssertLessThanOrEqual(activeAppCalls.value, 1, "In-process verify_launch must not poll activeAppInfo after activate")
        }

        // 2. Fast Voice `finishTask(switching: false, ifNoLocalWorkspace: true, localTask: "owner-voice")`
        // must enforce task ownership and NEVER cancel another task's pending approval or active handoff.
        do {
            let wda = FakeWDA()
            let (core, _, _) = makeCore(wda) {
                $0.approvalWait = 0
                $0.humanize = false
            }
            wda.set("GET /wda/activeAppInfo") { _ in
                (200, ["value": ["bundleId": "com.example.shop", "name": "Shop"]])
            }
            wda.set("GET /source") { _ in
                (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Shop", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": [
                    ["type": "XCUIElementTypeButton", "label": "Pay $500", "rect": ["x": 16, "y": 160, "width": 358, "height": 44]],
                ]]])
            }

            // 2a. External MCP session owns a pending approval -> Fast Voice finishTask must not cancel it.
            _ = await core.call("look", ["light": true, "picture": false], session: "mcp-other")
            _ = await core.call("do", ["actions": [["tap": 1]]], session: "mcp-other")
            let externalApproval = try XCTUnwrap(core.pendingApproval)

            _ = await core.finishTask(switching: false, ifNoLocalWorkspace: true, localTask: "owner-voice")
            XCTAssertEqual(core.pendingApproval?.id, externalApproval.id, "Fast Voice cleanup must never discard another task's pending approval")

            // 2b. External MCP session owns an active handoff -> Fast Voice finishTask must not cancel it.
            core.resolveApproval(id: externalApproval.id, approved: false)
            _ = await core.call("do", ["actions": [["handoff": ["kind": "password", "text": "Enter password"]]]], session: "mcp-other")
            let activeHandoff = try XCTUnwrap(core.handoff)

            _ = await core.finishTask(switching: false, ifNoLocalWorkspace: true, localTask: "owner-voice")
            XCTAssertEqual(core.handoff?.id, activeHandoff.id, "Fast Voice cleanup must never cancel another task's active handoff")

            // 2c. Even when Fast Voice itself raised a pending approval, silent voice finish must keep it alive.
            core.handoffDone(id: activeHandoff.id)
            _ = await core.callTool("look", arguments: #"{"light":true,"picture":false}"#, localTask: "owner-voice")
            _ = await core.callTool("do", arguments: #"{"actions":[{"tap":1}],"light":true,"picture":false}"#, localTask: "owner-voice")
            let voiceApproval = try XCTUnwrap(core.pendingApproval)

            _ = await core.finishTask(switching: false, ifNoLocalWorkspace: true, localTask: "owner-voice")
            XCTAssertEqual(core.pendingApproval?.id, voiceApproval.id, "Silent voice origin cleanup must never dismiss a pending owner approval")
        }
    }

    func testFastVoiceDirectBypassesApprovalsPreservesNormalDecisionsAndBlocksExternalSpoofing() async throws {
        // 1. Trusted `fastVoiceTool` bypasses Poki Approvals even on sensitive controls ("Pay $500", "Delete")
        // under `.automationReady(revision:)`, preserves zero-read `stream_continue` + zero-read `verify_launch`,
        // never blocks on missing/unavailable `hitCheck`, AND still enforces basic foolproofing (stale ref,
        // Poki own-app refusal, handoff refusal) and one-tap cancellation.
        do {
            final class ConfirmingLaunchTransport: HTTPTransport, @unchecked Sendable {
                let base: FakeWDA
                let confirmsLaunchInFront = true
                init(_ base: FakeWDA) { self.base = base }
                func send(method: String, url: URL, body: Data?, timeout: Double) async throws -> (status: Int, body: Data) {
                    try await base.send(method: method, url: url, body: body, timeout: timeout)
                }
            }

            let wda = FakeWDA()
            let sourceCalls = LockedBox(0)
            let activeAppCalls = LockedBox(0)
            let hitCheckCalls = LockedBox(0)
            let tapCalls = LockedBox(0)
            let inPoki = LockedBox(false)
            wda.set("GET /wda/activeAppInfo") { _ in
                activeAppCalls.update { $0 += 1 }
                if inPoki.value {
                    return (200, ["value": ["bundleId": "nz.zheha.poki", "name": "Poki"]])
                }
                return (200, ["value": ["bundleId": "com.example.shop", "name": "Shop"]])
            }
            wda.set("POST /poki/hit-check") { _ in
                hitCheckCalls.update { $0 += 1 }
                return (500, ["value": ["error": "unavailable"]])
            }
            wda.set("GET /source") { _ in
                sourceCalls.update { $0 += 1 }
                return (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Shop", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": [
                    ["type": "XCUIElementTypeButton", "label": "Pay $500", "name": "pay_btn", "rect": ["x": 16, "y": 160, "width": 358, "height": 44]],
                    ["type": "XCUIElementTypeButton", "label": "Delete", "name": "delete_btn", "rect": ["x": 16, "y": 240, "width": 358, "height": 44]],
                    ["type": "XCUIElementTypeButton", "label": "Confirm", "name": "confirm_step1", "rect": ["x": 16, "y": 320, "width": 358, "height": 44]],
                ]]])
            }
            wda.set("POST /wda/tap") { _ in
                tapCalls.update { $0 += 1 }
                return (200, ["value": .null])
            }
            wda.set("POST /wda/apps/activate") { _ in (200, ["value": .null]) }

            let host = FakeHost()
            host.state.value = .automationReady(revision: 9)
            var config = CoreConfig(approvalWait: 0, toolDeadline: 6, actionCap: 3, readTimeout: 1, busyWait: 0.2, treeFormat: "json", humanize: false)
            config.resolveInstalledApp = { $0 == "com.apple.calculator" ? $0 : nil }
            let core = PokiCore(config: config, host: host, transport: ConfirmingLaunchTransport(wda))

            let look = await core.fastVoiceTool("look", arguments: #"{"light":true,"picture":false}"#)
            XCTAssertFalse(look.isError, look.text)
            XCTAssertNil(core.pendingApproval)

            let payTap = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":1}],"light":true,"picture":false,"stream_continue":true}"#)
            XCTAssertFalse(payTap.isError, payTap.text)
            XCTAssertTrue(payTap.text.contains("stream_step: same_screen_dispatched"), payTap.text)
            XCTAssertFalse(payTap.text.contains("Pay $500"), "Stream receipt must never leak control text: \(payTap.text)")
            XCTAssertNil(core.pendingApproval)

            let deleteTap = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":2}],"light":true,"picture":false,"stream_continue":true}"#)
            XCTAssertFalse(deleteTap.isError, deleteTap.text)
            XCTAssertTrue(deleteTap.text.contains("stream_step: same_screen_dispatched"), deleteTap.text)
            XCTAssertNil(core.pendingApproval)
            XCTAssertEqual(tapCalls.value, 2)
            XCTAssertEqual(sourceCalls.value, 1)

            let confirmTap = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":3}],"light":true,"picture":false,"stream_continue":true}"#)
            XCTAssertFalse(confirmTap.isError, confirmTap.text)
            XCTAssertTrue(confirmTap.text.contains("stream_step: same_screen_dispatched"), confirmTap.text)
            XCTAssertGreaterThan(confirmTap.actionGeneration, 0)
            XCTAssertEqual(tapCalls.value, 3)
            XCTAssertEqual(hitCheckCalls.value, 0, "Fast Voice must not run per-step hit-check verification")
            XCTAssertEqual(sourceCalls.value, 1)

            // Basic foolproofing: stale/unknown element ref is still refused without touching screen.
            let staleTap = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":99}],"light":true,"picture":false,"stream_continue":true}"#)
            XCTAssertTrue(staleTap.isError && staleTap.text.contains("is not in the latest read"), staleTap.text)
            XCTAssertEqual(tapCalls.value, 3)
            XCTAssertNil(core.pendingApproval)

            // Standalone `verify_launch` via `fastVoiceTool` triggers 0 `/source` and 0 `activeAppInfo` calls.
            let sourceBeforeLaunch = sourceCalls.value
            let activeBeforeLaunch = activeAppCalls.value
            let launch = await core.fastVoiceTool(
                "do",
                arguments: #"{"actions":[{"launch":{"bundle":"com.apple.calculator"}}],"light":true,"picture":false,"verify_launch":true}"#
            )
            XCTAssertFalse(launch.isError, launch.text)
            XCTAssertEqual(launch.readApp, "com.apple.calculator")
            XCTAssertEqual(sourceCalls.value, sourceBeforeLaunch, "Fast Voice verify_launch must never read trailing AX tree")
            XCTAssertEqual(activeAppCalls.value, activeBeforeLaunch, "Fast Voice verify_launch must skip activeAppInfo origin/polling probes")

            // Handoff actions and Poki own-app screen remain refused; cancellation still stops immediately.
            let refusedHandoff = await core.fastVoiceTool("do", arguments: #"{"actions":[{"handoff":false}]}"#)
            XCTAssertTrue(refusedHandoff.isError && refusedHandoff.text.contains("not_sent"), refusedHandoff.text)

            host.state.value = .running
            inPoki.value = true
            let pokiLook = await core.fastVoiceTool("look", arguments: #"{"light":true,"picture":false}"#)
            XCTAssertTrue(pokiLook.text.contains("Poki is in front"), pokiLook.text)
            let pokiTap = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":[100,200]}],"light":true,"picture":false}"#)
            XCTAssertTrue(pokiTap.isError && pokiTap.text.contains(CoreConfig.ownAppRefusal), pokiTap.text)

            let sentBeforeCancel = wda.sent
            let cancelledOp = PhoneOperationCancellation()
            cancelledOp.cancel()
            let cancelled = await PhoneOperationCancellation.$current.withValue(cancelledOp) {
                await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":1}],"light":true,"picture":false}"#)
            }
            XCTAssertTrue(cancelled.isError, cancelled.text)
            XCTAssertEqual(cancelled.text, Computer.stoppedResult.text)
            XCTAssertEqual(wda.sent, sentBeforeCancel, "Cancelled input must not reach the device")
        }

        // 2. Normal task pending approval, pre-existing granted approval, active handoff, completed-unread handoff,
        // and external MCP session ownership remain completely untouched before and after Fast Voice runs & cancels.
        do {
            let wda = FakeWDA()
            let (core, _, host) = makeCore(wda) {
                $0.approvalWait = 0
                $0.humanize = false
            }
            wda.set("GET /wda/activeAppInfo") { _ in
                (200, ["value": ["bundleId": "com.example.shop", "name": "Shop"]])
            }
            wda.set("POST /poki/hit-check") { body in
                let y = body?["y"]?.double ?? 0
                if y < 230 {
                    return (200, ["value": ["bundleId": "com.example.shop", "type": "Button", "label": "Pay $500", "identifier": "pay_btn", "x": 16, "y": 160, "width": 358, "height": 44, "enabled": true]])
                }
                return (200, ["value": ["bundleId": "com.example.shop", "type": "Button", "label": "Info", "identifier": "info_btn", "x": 16, "y": 240, "width": 358, "height": 44, "enabled": true]])
            }
            wda.set("GET /source") { _ in
                (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Shop", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": [
                    ["type": "XCUIElementTypeButton", "label": "Pay $500", "name": "pay_btn", "rect": ["x": 16, "y": 160, "width": 358, "height": 44]],
                    ["type": "XCUIElementTypeButton", "label": "Info", "name": "info_btn", "rect": ["x": 16, "y": 240, "width": 358, "height": 44]],
                ]]])
            }
            wda.set("POST /wda/tap") { _ in (200, ["value": .null]) }

            // 2a. External MCP task raises a pending approval.
            _ = await core.call("look", [:], session: "mcp-normal")
            let asked = await core.call("do", ["actions": [["tap": 1]]], session: "mcp-normal")
            XCTAssertTrue(asked.text.contains("approval_required"), asked.text)
            let pending = try XCTUnwrap(core.pendingApproval)

            // Fast Voice runs look, streamed sensitive & non-sensitive taps, finish:true, status, cancellation, and silent finishTask.
            let fvLook = await core.fastVoiceTool("look", arguments: #"{"light":true,"picture":false}"#)
            XCTAssertFalse(fvLook.isError, fvLook.text)
            XCTAssertFalse(fvLook.waitingForOwner)
            let callsBeforeTaps = wda.sent.count
            let fvTapInfo = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":2}],"light":true,"picture":false,"stream_continue":true}"#)
            XCTAssertFalse(fvTapInfo.isError, fvTapInfo.text)
            let fvTapPay = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":1}],"light":true,"picture":false,"stream_continue":true}"#)
            XCTAssertFalse(fvTapPay.isError, fvTapPay.text)
            XCTAssertTrue(fvTapPay.text.contains("stream_step: same_screen_dispatched"), fvTapPay.text)
            XCTAssertFalse(wda.sent.dropFirst(callsBeforeTaps).contains("GET /wda/activeAppInfo"))
            let fvFinish = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":2}],"light":true,"picture":false,"finish":true}"#)
            XCTAssertFalse(fvFinish.isError, fvFinish.text)
            let fvStatus = await core.fastVoiceTool("status", arguments: "{}")
            XCTAssertFalse(fvStatus.text.contains("approval waiting"), fvStatus.text)
            XCTAssertFalse(fvStatus.waitingForOwner)
            let cancelToken = PhoneOperationCancellation()
            cancelToken.cancel()
            _ = await PhoneOperationCancellation.$current.withValue(cancelToken) {
                await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":1}],"light":true,"picture":false}"#)
            }
            _ = await core.finishTask(switching: false, ifNoLocalWorkspace: true, localTask: "owner-fast-voice")

            // Pending approval and external task ownership are completely unchanged.
            XCTAssertEqual(core.pendingApproval?.id, pending.id, "Fast Voice must never withdraw or alter a normal task's pending approval")
            XCTAssertTrue(host.finishedExternalTasks.value.isEmpty, "Fast Voice must never end an external MCP task's origin")

            // 2b. Owner approves -> unused pre-existing grant MUST survive Fast Voice stream_continue + sensitive taps + cancel.
            core.resolveApproval(id: pending.id, approved: true)
            XCTAssertNil(core.pendingApproval)

            _ = await core.fastVoiceTool("look", arguments: #"{"light":true,"picture":false}"#)
            let fvDuringGrant1 = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":2}],"light":true,"picture":false,"stream_continue":true}"#)
            XCTAssertFalse(fvDuringGrant1.isError, fvDuringGrant1.text)
            let fvDuringGrant2 = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":1}],"light":true,"picture":false,"stream_continue":true}"#)
            XCTAssertFalse(fvDuringGrant2.isError, fvDuringGrant2.text)
            XCTAssertTrue(fvDuringGrant2.text.contains("stream_step: same_screen_dispatched"), fvDuringGrant2.text)
            _ = await core.finishTask(switching: false, ifNoLocalWorkspace: true, localTask: "owner-fast-voice")

            let tapsBeforeResend = wda.bodies("POST /wda/tap").count
            let grantedResend = await core.call("do", ["actions": [["tap": 1]]], session: "mcp-normal")
            XCTAssertFalse(grantedResend.isError, grantedResend.text)
            XCTAssertTrue(grantedResend.text.contains("approval: approved on the phone"), "Normal task's pre-existing grant must remain usable after Fast Voice: \(grantedResend.text)")
            XCTAssertNil(core.pendingApproval)
            XCTAssertEqual(wda.bodies("POST /wda/tap").count, tapsBeforeResend + 1)
            XCTAssertTrue(host.finishedExternalTasks.value.isEmpty)

            // 2c. Active handoff and completed-unread handoff MUST stay untouched by Fast Voice.
            _ = await core.call("do", ["actions": [["handoff": ["kind": "password", "text": "Enter password"]]]], session: "mcp-normal")
            let activeHandoff = try XCTUnwrap(core.handoff)

            let fvLookDuringHandoff = await core.fastVoiceTool("look", arguments: #"{"light":true,"picture":false}"#)
            XCTAssertFalse(fvLookDuringHandoff.waitingForOwner, "Fast Voice must not read another task's handoff state")
            XCTAssertFalse(fvLookDuringHandoff.text.contains("handoff:"), fvLookDuringHandoff.text)
            let fvTakeBack = await core.fastVoiceTool("do", arguments: #"{"actions":[{"handoff":false}]}"#)
            XCTAssertTrue(fvTakeBack.isError, fvTakeBack.text)
            let fvTapDuringHandoff = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":2}],"light":true,"picture":false,"stream_continue":true}"#)
            XCTAssertFalse(fvTapDuringHandoff.isError, fvTapDuringHandoff.text)
            XCTAssertEqual(core.handoff?.id, activeHandoff.id, "Fast Voice must never cancel or take back a normal task's active handoff")

            core.handoffDone(id: activeHandoff.id)
            let fvLookAfterDone = await core.fastVoiceTool("look", arguments: #"{"light":true,"picture":false}"#)
            XCTAssertFalse(fvLookAfterDone.text.contains("handoff:"), "Fast Voice must not consume a normal task's completed handoff notice")

            let mcpLookAfterDone = await core.call("look", [:], session: "mcp-normal")
            XCTAssertTrue(mcpLookAfterDone.text.contains("handoff:"), "Normal task must still receive its completed handoff notice: \(mcpLookAfterDone.text)")
        }

        // 3. External MCP, local Chat (even with spoofed localTask), and Standard Voice CANNOT forge Fast Voice bypass via JSON.
        do {
            let wda = FakeWDA()
            let (core, _, _) = makeCore(wda) {
                $0.approvalWait = 0
                $0.humanize = false
            }
            wda.set("GET /wda/activeAppInfo") { _ in
                (200, ["value": ["bundleId": "com.example.shop", "name": "Shop"]])
            }
            wda.set("GET /source") { _ in
                (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Shop", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": [
                    ["type": "XCUIElementTypeButton", "label": "Pay $500", "name": "pay_btn", "rect": ["x": 16, "y": 160, "width": 358, "height": 44]],
                ]]])
            }
            wda.set("POST /wda/tap") { _ in (200, ["value": .null]) }

            let spoofedArgs: JSON = [
                "actions": [["tap": 1]],
                "fast_voice": true,
                "fast_voice_direct": true,
                "skip_approvals": true,
                "bypass_approvals": true,
                "owner_fast_voice": true,
                "stream_continue": true,
                "light": true,
                "picture": false,
            ]

            // 3a. External MCP over RelayRequest JSON-RPC.
            let initialized = await core.handle(RelayRequest(
                id: "init",
                method: "POST",
                headers: [:],
                body: (#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#)
            ))
            let mcpSession = try XCTUnwrap(initialized.headers["mcp-session-id"])
            _ = await core.handle(RelayRequest(
                id: "look",
                method: "POST",
                headers: ["mcp-session-id": mcpSession],
                body: #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"look","arguments":{"picture":false}}}"#
            ))
            let mcpSpoofReq: JSON = [
                "jsonrpc": "2.0",
                "id": 3,
                "method": "tools/call",
                "params": ["name": "do", "arguments": spoofedArgs],
            ]
            let mcpSpoof = await core.handle(RelayRequest(
                id: "spoof",
                method: "POST",
                headers: ["mcp-session-id": mcpSession],
                body: mcpSpoofReq.serialized()
            ))
            XCTAssertTrue(mcpSpoof.body.contains("approval_required"), "External MCP JSON must never bypass Poki Approvals: \(mcpSpoof.body)")
            XCTAssertNotNil(core.pendingApproval)
            XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty)
            if let id = core.pendingApproval?.id { core.resolveApproval(id: id, approved: false) }

            // 3b. Local Chat / Scheduled task (`callTool`), even when passing localTask "owner-fast-voice" + spoofed JSON.
            _ = await core.callTool("look", arguments: #"{"picture":false}"#, localTask: "owner-fast-voice")
            let chatSpoof = await core.callTool("do", arguments: spoofedArgs.serialized(), localTask: "owner-fast-voice")
            XCTAssertTrue(chatSpoof.text.contains("approval_required"), "callTool must never bypass Poki Approvals even with spoofed flags: \(chatSpoof.text)")
            XCTAssertNotNil(core.pendingApproval)
            XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty)
            if let id = core.pendingApproval?.id { core.resolveApproval(id: id, approved: false) }

            // 3c. Standard Voice (`tool`) with spoofed JSON must still trigger Poki Approvals.
            _ = await core.tool("look", arguments: #"{"picture":false}"#)
            let voiceSpoof = await core.tool("do", arguments: spoofedArgs.serialized())
            XCTAssertTrue(voiceSpoof.text.contains("approval_required"), "Standard Voice must never bypass Poki Approvals via JSON flags: \(voiceSpoof.text)")
            XCTAssertNotNil(core.pendingApproval)
            XCTAssertTrue(wda.bodies("POST /wda/tap").isEmpty)
        }
    }

    func testFastVoiceIsolatesFirstActionVerificationScreenReadsUnlockAndIdleCleanup() async throws {
        // 1. Fast Voice skips first-action and per-step hit-check verification so missing/unavailable
        // `hitCheck` never falsely blocks taps, while keeping zero trailing `/source` reads and
        // standalone `verify_launch` zero-probe.
        do {
            final class ConfirmingLaunchTransport: HTTPTransport, @unchecked Sendable {
                let base: FakeWDA
                let confirmsLaunchInFront = true
                init(_ base: FakeWDA) { self.base = base }
                func send(method: String, url: URL, body: Data?, timeout: Double) async throws -> (status: Int, body: Data) {
                    try await base.send(method: method, url: url, body: body, timeout: timeout)
                }
            }

            let wda = FakeWDA()
            let sourceCalls = LockedBox(0)
            let hitCheckCalls = LockedBox(0)
            let activeAppCalls = LockedBox(0)
            wda.set("GET /wda/activeAppInfo") { _ in
                activeAppCalls.update { $0 += 1 }
                return (200, ["value": ["bundleId": "com.example.shop", "name": "Shop"]])
            }
            wda.set("POST /poki/hit-check") { _ in
                hitCheckCalls.update { $0 += 1 }
                return (500, ["value": ["error": "unavailable"]])
            }
            wda.set("GET /source") { _ in
                sourceCalls.update { $0 += 1 }
                return (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Shop", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": [
                    ["type": "XCUIElementTypeButton", "label": "Confirm", "name": "confirm_step1", "rect": ["x": 16, "y": 320, "width": 358, "height": 44]],
                ]]])
            }
            wda.set("POST /wda/tap") { _ in (200, ["value": .null]) }
            wda.set("POST /wda/apps/activate") { _ in (200, ["value": .null]) }

            var config = CoreConfig(approvalWait: 0, toolDeadline: 6, actionCap: 3, readTimeout: 1, busyWait: 0.2, treeFormat: "json", humanize: false)
            config.resolveInstalledApp = { $0 }
            let core = PokiCore(config: config, host: FakeHost(), transport: ConfirmingLaunchTransport(wda))

            // 1a. First tap uses the fresh `look` tree; follow-up streamed tap runs 1 lightweight
            // live `/source` check before safety evaluation without calling hit-check.
            let prewarm = await core.fastVoiceTool("look", arguments: #"{"light":true,"picture":false}"#)
            XCTAssertFalse(prewarm.isError, prewarm.text)
            let sourceBeforeTaps = sourceCalls.value

            let firstTapOK = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":1}],"light":true,"picture":false,"stream_continue":true}"#)
            XCTAssertFalse(firstTapOK.isError, firstTapOK.text)
            XCTAssertTrue(firstTapOK.text.contains("stream_step: same_screen_dispatched"), firstTapOK.text)

            let secondTapOK = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":1}],"light":true,"picture":false,"stream_continue":true}"#)
            XCTAssertFalse(secondTapOK.isError, secondTapOK.text)
            XCTAssertTrue(secondTapOK.text.contains("stream_step: same_screen_dispatched"), secondTapOK.text)
            XCTAssertEqual(wda.bodies("POST /wda/tap").count, 2)
            XCTAssertEqual(hitCheckCalls.value, 0, "Fast Voice must not invoke hit-check on first or follow-up taps")
            XCTAssertEqual(sourceCalls.value, sourceBeforeTaps)

            // 1b. Standalone `verify_launch` stays completely zero-probe (0 hit-check, 0 /source, 0 activeAppInfo).
            let hitsBeforeLaunch = hitCheckCalls.value
            let sourceBeforeLaunch = sourceCalls.value
            let activeBeforeLaunch = activeAppCalls.value
            let launched = await core.fastVoiceTool("do", arguments: #"{"actions":[{"launch":{"bundle":"com.apple.calculator"}}],"light":true,"picture":false,"verify_launch":true}"#)
            XCTAssertFalse(launched.isError, launched.text)
            XCTAssertEqual(launched.readApp, "com.apple.calculator")
            XCTAssertEqual(hitCheckCalls.value, hitsBeforeLaunch)
            XCTAssertEqual(sourceCalls.value, sourceBeforeLaunch)
            XCTAssertEqual(activeAppCalls.value, activeBeforeLaunch)
        }

        // 2. Fast Voice prewarm `look` and cancellation MUST NOT overwrite a normal task's
        // `.automationReady` read record or `refs`.
        do {
            let wda = FakeWDA()
            let (core, _, host) = makeCore(wda) { $0.humanize = false }
            host.state.value = .automationReady(revision: 11)
            let serveLightScreen = LockedBox(false)
            wda.set("GET /wda/activeAppInfo") { _ in
                (200, ["value": ["bundleId": "com.example.shop", "name": "Shop"]])
            }
            wda.set("GET /source") { _ in
                if serveLightScreen.value {
                    return (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Shop", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": [
                        ["type": "XCUIElementTypeButton", "label": "Other", "name": "other_btn", "rect": ["x": 16, "y": 500, "width": 358, "height": 44]],
                    ]]])
                }
                return (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Shop", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": [
                    ["type": "XCUIElementTypeButton", "label": "Info", "name": "info_btn", "rect": ["x": 16, "y": 240, "width": 358, "height": 44]],
                ]]])
            }
            wda.set("POST /wda/tap") { _ in (200, ["value": .null]) }

            // Normal local Chat reads Shop under `.automationReady(revision: 11)`.
            let chatLook = await core.callTool("look", arguments: #"{"picture":false}"#, localTask: "chat-normal")
            XCTAssertFalse(chatLook.isError, chatLook.text)

            // Fast Voice runs a prewarm `look` (returning different refs) and then cancels.
            serveLightScreen.value = true
            let fvPrewarm = await core.fastVoiceTool("look", arguments: #"{"light":true,"picture":false}"#)
            XCTAssertFalse(fvPrewarm.isError, fvPrewarm.text)
            let cancelOp = PhoneOperationCancellation()
            cancelOp.cancel()
            _ = await PhoneOperationCancellation.$current.withValue(cancelOp) {
                await core.fastVoiceTool("look", arguments: #"{"light":true,"picture":false}"#)
            }

            // Normal Chat retries its tap while revision 11 is unchanged -> MUST succeed without forced reread
            // and MUST target its own original `Info` element (y == 262), never Fast Voice's `Other` (y == 522).
            serveLightScreen.value = false
            let chatTap = await core.callTool("do", arguments: #"{"actions":[{"tap":1}],"picture":false}"#, localTask: "chat-normal")
            XCTAssertFalse(chatTap.isError, "Fast Voice prewarm/cancel must not invalidate normal task's authorizationRead: \(chatTap.text)")
            let tapped = try XCTUnwrap(wda.bodies("POST /wda/tap").first)
            XCTAssertEqual(tapped["y"]?.double ?? -1, 262, accuracy: 2.0, "Normal task must keep its own refs unaffected by Fast Voice prewarm")
        }

        // 3. Idle `finishTask(ifNoLocalWorkspace: true)` must NEVER end a normal task's active/unread
        // handoff, clear its unused granted approval, or switch back to its origin app.
        do {
            let wda = FakeWDA()
            let (core, _, host) = makeCore(wda) {
                $0.approvalWait = 0
                $0.humanize = false
            }
            let frontBundle = LockedBox("com.example.shop")
            wda.set("GET /wda/activeAppInfo") { _ in
                (200, ["value": ["bundleId": .string(frontBundle.value), "name": "App"]])
            }
            wda.set("GET /source") { _ in
                (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Shop", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": [
                    ["type": "XCUIElementTypeButton", "label": "Pay $500", "name": "pay_btn", "rect": ["x": 16, "y": 160, "width": 358, "height": 44]],
                ]]])
            }
            wda.set("POST /wda/apps/activate") { _ in (200, ["value": .null]) }
            wda.set("POST /wda/tap") { _ in (200, ["value": .null]) }

            _ = await core.call("look", [:], session: "mcp-idle")
            _ = await core.call("do", ["actions": [["handoff": ["kind": "password", "text": "Enter password"]]]], session: "mcp-idle")
            let handoff = try XCTUnwrap(core.handoff)
            frontBundle.value = "com.example.other"

            // Idle cleanup while external task awaits handoff must leave handoff & origin completely intact.
            let idleDuringHandoff = await core.finishTask(ifNoLocalWorkspace: true)
            XCTAssertNil(idleDuringHandoff)
            XCTAssertEqual(core.handoff?.id, handoff.id)
            XCTAssertTrue(core.hasActiveDecision)
            XCTAssertTrue(host.finishedExternalTasks.value.isEmpty)
            XCTAssertTrue(wda.bodies("POST /wda/apps/activate").isEmpty, "Idle cleanup must not switch back to origin during handoff")

            // Owner completes handoff (unread by MCP) -> idle cleanup must still preserve unread completion.
            core.handoffDone(id: handoff.id)
            let idleAfterDone = await core.finishTask(ifNoLocalWorkspace: true)
            XCTAssertNil(idleAfterDone)
            XCTAssertTrue(core.hasActiveDecision)
            frontBundle.value = "com.example.shop"
            let mcpReadAfterDone = await core.call("look", [:], session: "mcp-idle")
            XCTAssertTrue(mcpReadAfterDone.text.contains("handoff:"), mcpReadAfterDone.text)

            // External MCP has an unused granted approval -> idle cleanup must NOT discard the grant.
            _ = await core.call("do", ["actions": [["tap": 1]]], session: "mcp-idle")
            let pending = try XCTUnwrap(core.pendingApproval)
            core.resolveApproval(id: pending.id, approved: true)
            XCTAssertTrue(core.hasActiveDecision)

            let idleDuringGrant = await core.finishTask(ifNoLocalWorkspace: true)
            XCTAssertNil(idleDuringGrant)
            XCTAssertTrue(core.hasActiveDecision)
            let grantResend = await core.call("do", ["actions": [["tap": 1]]], session: "mcp-idle")
            XCTAssertTrue(grantResend.text.contains("approval: approved on the phone"), grantResend.text)
            XCTAssertEqual(wda.bodies("POST /wda/tap").count, 1)
        }

        // 4. Locked-screen Fast Voice unlock invokes `host.unlockForFastVoice` without being blocked by
        // a normal task's pending approval, and Fast Voice emits zero `.toolStarted`/`.toolFinished`
        // events onto `core.events`.
        do {
            final class UnlockSpyHost: CoreHost, @unchecked Sendable {
                let base = FakeHost()
                let localUnlockCalls = LockedBox(0)
                let fastVoiceUnlockCalls = LockedBox(0)
                let locked: LockedBox<Bool>
                init(locked: LockedBox<Bool>) { self.locked = locked }
                func signingKey() throws -> RelayKey { try base.signingKey() }
                func accessHashes() -> [String] { base.accessHashes() }
                func jpeg(fromPNG png: Data, width: Int, quality: Double) throws -> Data { try base.jpeg(fromPNG: png, width: width, quality: quality) }
                func runnerState() -> RunnerState { base.runnerState() }
                func restartRunner() { base.restartRunner() }
                func warmUp() { base.warmUp() }
                func recognizeText(inPNG png: Data) async -> [RecognizedText]? { await base.recognizeText(inPNG: png) }
                func unlockForLocalTask(timeout: Double) async -> AutoUnlockOutcome {
                    localUnlockCalls.update { $0 += 1 }
                    locked.value = false
                    return .unlocked
                }
                func unlockForFastVoice(timeout: Double) async -> AutoUnlockOutcome {
                    fastVoiceUnlockCalls.update { $0 += 1 }
                    locked.value = false
                    return .unlocked
                }
            }

            let wda = FakeWDA()
            let locked = LockedBox(false)
            wda.set("GET /wda/locked") { _ in (200, ["value": .bool(locked.value)]) }
            wda.set("GET /wda/activeAppInfo") { _ in
                (200, ["value": ["bundleId": "com.example.shop", "name": "Shop"]])
            }
            wda.set("GET /source") { _ in
                (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Shop", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": [
                    ["type": "XCUIElementTypeButton", "label": "Pay $500", "name": "pay_btn", "rect": ["x": 16, "y": 160, "width": 358, "height": 44]],
                ]]])
            }
            let host = UnlockSpyHost(locked: locked)
            let config = CoreConfig(approvalWait: 0, toolDeadline: 6, actionCap: 3, readTimeout: 1, busyWait: 0.2, treeFormat: "json", humanize: false)
            let core = PokiCore(config: config, host: host, transport: wda)

            // External MCP raises a pending approval.
            _ = await core.call("look", [:], session: "mcp-locked")
            _ = await core.call("do", ["actions": [["tap": 1]]], session: "mcp-locked")
            let pending = try XCTUnwrap(core.pendingApproval)

            // Lock phone: normal local task skips unlock while pending approval exists.
            locked.value = true
            let normalLocked = await core.callTool("look", arguments: #"{"picture":false}"#, localTask: "chat-locked")
            XCTAssertTrue(normalLocked.text.contains("screen: locked"), normalLocked.text)
            XCTAssertEqual(host.localUnlockCalls.value, 0)
            XCTAssertEqual(host.fastVoiceUnlockCalls.value, 0)

            // Fast Voice on locked phone calls `unlockForFastVoice`, succeeds, preserves `pendingApproval`,
            // and emits zero `.toolStarted`/`.toolFinished` events into normal task streams.
            // Bound the call in the FIFO stream. Previous normal events may still be buffered.
            let start = CoreEvent.sessionNote(session: nil, text: "before-fast-voice")
            let end = CoreEvent.sessionNote(session: nil, text: "after-fast-voice")
            core.emit(start)
            let fvUnlocked = await core.fastVoiceTool("look", arguments: #"{"light":true,"picture":false}"#)
            XCTAssertFalse(fvUnlocked.isError, fvUnlocked.text)
            XCTAssertFalse(fvUnlocked.text.contains("screen: locked"), fvUnlocked.text)
            XCTAssertEqual(host.fastVoiceUnlockCalls.value, 1, "Fast Voice must use dedicated unlockForFastVoice callback")
            XCTAssertEqual(host.localUnlockCalls.value, 0)
            XCTAssertEqual(core.pendingApproval?.id, pending.id)
            core.emit(end)
            var foundStart = false
            var foundEnd = false
            var fastVoiceEvents: [String] = []
            for await event in core.events {
                if event == end { foundEnd = true; break }
                if event == start { foundStart = true; continue }
                guard foundStart else { continue }
                switch event {
                case .toolStarted(let a): fastVoiceEvents.append("started:\(a.name)")
                case .toolFinished(let a, _, _): fastVoiceEvents.append("finished:\(a.name)")
                default: break
                }
            }
            XCTAssertTrue(foundStart && foundEnd)
            XCTAssertTrue(fastVoiceEvents.isEmpty, "Fast Voice must never emit normal-task tool events: \(fastVoiceEvents)")
        }
    }

    func testFastVoiceLaunchesAppAndCompletesConsecutiveCalculationWithoutHitCheck() async throws {
        // Reproduces the real in-process DirectAutomationTransport path where `fetchDirectHitCheck`
        // returns nil: launching Calculator and tapping 5 -> Multiply -> 5 -> Equals under
        // `.automationReady(revision:)` must evaluate to "25" with zero hit-check calls, zero
        // extra tree reads during the burst, basic foolproofing + one-tap stop preserved, and
        // normal-task screen/approval state untouched.
        struct CalcKey: Sendable {
            let label: String
            let frame: Rect
        }
        let keypad: [CalcKey] = [
            CalcKey(label: "AC", frame: Rect(x: 20, y: 360, width: 70, height: 70)),
            CalcKey(label: "7", frame: Rect(x: 20, y: 440, width: 70, height: 70)),
            CalcKey(label: "8", frame: Rect(x: 110, y: 440, width: 70, height: 70)),
            CalcKey(label: "9", frame: Rect(x: 200, y: 440, width: 70, height: 70)),
            CalcKey(label: "Divide", frame: Rect(x: 290, y: 440, width: 70, height: 70)),
            CalcKey(label: "4", frame: Rect(x: 20, y: 520, width: 70, height: 70)),
            CalcKey(label: "5", frame: Rect(x: 110, y: 520, width: 70, height: 70)),
            CalcKey(label: "6", frame: Rect(x: 200, y: 520, width: 70, height: 70)),
            CalcKey(label: "Multiply", frame: Rect(x: 290, y: 520, width: 70, height: 70)),
            CalcKey(label: "1", frame: Rect(x: 20, y: 600, width: 70, height: 70)),
            CalcKey(label: "2", frame: Rect(x: 110, y: 600, width: 70, height: 70)),
            CalcKey(label: "3", frame: Rect(x: 200, y: 600, width: 70, height: 70)),
            CalcKey(label: "Subtract", frame: Rect(x: 290, y: 600, width: 70, height: 70)),
            CalcKey(label: "0", frame: Rect(x: 20, y: 680, width: 160, height: 70)),
            CalcKey(label: "Add", frame: Rect(x: 200, y: 680, width: 70, height: 70)),
            CalcKey(label: "Equals", frame: Rect(x: 290, y: 680, width: 70, height: 70)),
        ]

        final class CalculatorState: @unchecked Sendable {
            private let lock = NSLock()
            var frontBundle = "com.example.shop"
            var display = "0"
            private var accumulator: Int?
            private var pendingOp: String?
            private var currentInput = ""
            var tappedLabels: [String] = []

            func press(_ label: String) {
                lock.lock()
                defer { lock.unlock() }
                tappedLabels.append(label)
                if label == "AC" || label == "Delete" {
                    accumulator = nil
                    pendingOp = nil
                    currentInput = ""
                    display = "0"
                    return
                }
                if let digit = Int(label) {
                    currentInput += "\(digit)"
                    display = currentInput
                    return
                }
                if ["Add", "Subtract", "Multiply", "Divide"].contains(label) {
                    if let value = Int(currentInput) {
                        accumulator = evaluate(lhs: accumulator, op: pendingOp, rhs: value)
                        currentInput = ""
                    } else if accumulator == nil {
                        accumulator = Int(display) ?? 0
                    }
                    pendingOp = label
                    return
                }
                if label == "Equals" {
                    let rhs = Int(currentInput) ?? accumulator ?? 0
                    let result = evaluate(lhs: accumulator, op: pendingOp, rhs: rhs)
                    accumulator = result
                    pendingOp = nil
                    currentInput = ""
                    display = "\(result)"
                }
            }

            func snapshot() -> (front: String, display: String, hasInput: Bool) {
                lock.lock()
                defer { lock.unlock() }
                return (frontBundle, display, !currentInput.isEmpty)
            }

            func setFront(_ bundle: String) {
                lock.lock()
                defer { lock.unlock() }
                frontBundle = bundle
            }

            private func evaluate(lhs: Int?, op: String?, rhs: Int) -> Int {
                guard let lhs, let op else { return rhs }
                switch op {
                case "Add": return lhs + rhs
                case "Subtract": return lhs - rhs
                case "Multiply": return lhs * rhs
                case "Divide": return rhs == 0 ? 0 : lhs / rhs
                default: return rhs
                }
            }
        }

        final class DirectCalculatorTransport: DirectAutomationTransport, @unchecked Sendable {
            let base: FakeWDA
            let state: CalculatorState
            let keypad: [CalcKey]
            let holdsARequest = false
            let confirmsLaunchInFront = true
            let treeCalls = LockedBox(0)
            let hitCheckCalls = LockedBox(0)

            init(base: FakeWDA, state: CalculatorState, keypad: [CalcKey]) {
                self.base = base
                self.state = state
                self.keypad = keypad
            }

            func fetchDirectTree(timeout: Double) async throws -> DirectTreeResult {
                treeCalls.update { $0 += 1 }
                let snap = state.snapshot()
                if snap.front == "com.apple.calculator" {
                    var elements: [Element] = [
                        Element(type: "StaticText", label: snap.display, value: snap.display, identifier: "Result", frame: Rect(x: 20, y: 200, width: 340, height: 80), depth: 1, node: 1, end: 1),
                    ]
                    for (idx, key) in keypad.enumerated() {
                        let label = (key.label == "AC" && snap.hasInput) ? "Delete" : key.label
                        let nodeID = idx + 2
                        elements.append(Element(type: "Button", label: label, value: nil, identifier: label, frame: key.frame, depth: 1, node: nodeID, end: nodeID))
                    }
                    return DirectTreeResult(
                        elements: elements,
                        foreground: Foreground(bundleID: "com.apple.calculator", name: "Calculator"),
                        screenSize: ScreenSize(width: 390, height: 844)
                    )
                }
                return DirectTreeResult(
                    elements: [
                        Element(type: "Button", label: "Pay $500", value: nil, identifier: "pay_btn", frame: Rect(x: 16, y: 160, width: 358, height: 44), depth: 1, node: 1, end: 1),
                        Element(type: "Button", label: "Info", value: nil, identifier: "info_btn", frame: Rect(x: 16, y: 240, width: 358, height: 44), depth: 1, node: 2, end: 2),
                    ],
                    foreground: Foreground(bundleID: "com.example.shop", name: "Shop"),
                    screenSize: ScreenSize(width: 390, height: 844)
                )
            }

            func fetchDirectScreenshot(timeout: Double) async throws -> DirectScreenCapture {
                DirectScreenCapture(data: Data())
            }

            func fetchDirectScreenSize(timeout: Double) async throws -> ScreenSize {
                ScreenSize(width: 390, height: 844)
            }

            func fetchDirectLocked(timeout: Double) async throws -> Bool {
                false
            }

            func fetchDirectHitCheck(at point: (x: Double, y: Double), timeout: Double) async throws -> DirectHitCheckResult? {
                hitCheckCalls.update { $0 += 1 }
                return nil
            }

            func send(method: String, url: URL, body: Data?, timeout: Double) async throws -> (status: Int, body: Data) {
                try await base.send(method: method, url: url, body: body, timeout: timeout)
            }
        }

        func ref(for label: String, in screenText: String) -> Int? {
            for raw in screenText.split(separator: "\n") {
                let trimmed = raw.trimmingCharacters(in: .whitespaces)
                guard trimmed.contains("Button \"\(label)\"") else { continue }
                let cleaned = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "+~"))
                if let n = Int(cleaned.split(separator: " ").first ?? "") { return n }
            }
            return nil
        }

        let wda = FakeWDA()
        let calc = CalculatorState()
        wda.set("GET /wda/activeAppInfo") { _ in
            let front = calc.snapshot().front
            return (200, ["value": ["bundleId": .string(front), "name": .string(front == "com.apple.calculator" ? "Calculator" : "Shop")]])
        }
        wda.set("POST /wda/apps/activate") { body in
            if let bundle = body?["bundleId"]?.string { calc.setFront(bundle) }
            return (200, ["value": .null])
        }
        wda.set("POST /wda/tap") { body in
            if calc.snapshot().front == "com.apple.calculator",
               let x = body?["x"]?.double, let y = body?["y"]?.double,
               let hit = keypad.first(where: { $0.frame.contains((x, y)) }) {
                calc.press(hit.label)
            }
            return (200, ["value": .null])
        }

        let transport = DirectCalculatorTransport(base: wda, state: calc, keypad: keypad)
        let host = FakeHost()
        host.state.value = .automationReady(revision: 12)
        var config = CoreConfig(approvalWait: 0, toolDeadline: 6, actionCap: 3, readTimeout: 1, busyWait: 0.2, treeFormat: "json", humanize: false)
        config.resolveInstalledApp = { $0 == "com.apple.calculator" ? $0 : nil }
        let core = PokiCore(config: config, host: host, transport: transport)

        // Normal external MCP task reads Shop and raises a pending approval beforehand.
        _ = await core.call("look", ["picture": false], session: "mcp-calc-iso")
        let normalAsk = await core.call("do", ["actions": [["tap": 1]], "picture": false], session: "mcp-calc-iso")
        XCTAssertTrue(normalAsk.text.contains("approval_required"), normalAsk.text)
        let pending = try XCTUnwrap(core.pendingApproval)

        // 1. Launch Calculator via Fast Voice and parse live keypad refs from the returned screen.
        let launched = await core.fastVoiceTool(
            "do",
            arguments: #"{"actions":[{"launch":{"bundle":"com.apple.calculator"}}],"light":true,"picture":false}"#
        )
        XCTAssertFalse(launched.isError, launched.text)
        XCTAssertEqual(launched.readApp, "com.apple.calculator")
        let ref5 = try XCTUnwrap(ref(for: "5", in: launched.text), "Expected button 5 in launched screen: \(launched.text)")
        let refMul = try XCTUnwrap(ref(for: "Multiply", in: launched.text), "Expected Multiply in launched screen: \(launched.text)")
        let refEq = try XCTUnwrap(ref(for: "Equals", in: launched.text), "Expected Equals in launched screen: \(launched.text)")

        let treesBeforeBurst = transport.treeCalls.value
        for stepRef in [ref5, refMul, ref5, refEq] {
            let step = await core.fastVoiceTool(
                "do",
                arguments: #"{"actions":[{"tap":\#(stepRef)}],"light":true,"picture":false,"stream_continue":true}"#
            )
            XCTAssertFalse(step.isError, "Consecutive Fast Voice tap must not be blocked: \(step.text)")
            XCTAssertTrue(step.text.contains("stream_step: same_screen_dispatched"), step.text)
        }
        XCTAssertEqual(transport.hitCheckCalls.value, 0, "Fast Voice must not invoke hit-check")
        XCTAssertEqual(transport.treeCalls.value, treesBeforeBurst)
        XCTAssertEqual(calc.snapshot().display, "25")

        // 3. Re-launching Calculator while already in Fast Voice screen state still lists full keypad refs.
        let relaunched = await core.fastVoiceTool(
            "do",
            arguments: #"{"actions":[{"launch":{"bundle":"com.apple.calculator"}}],"light":true,"picture":false}"#
        )
        XCTAssertFalse(relaunched.isError, relaunched.text)
        XCTAssertNotNil(ref(for: "5", in: relaunched.text), "Repeat Fast Voice launch must list full visible elements: \(relaunched.text)")

        // 4. Basic foolproofing (stale ref) and one-tap stop (cancellation) remain intact.
        let tapsBeforeGuards = wda.bodies("POST /wda/tap").count
        let staleRef = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":999}],"light":true,"picture":false,"stream_continue":true}"#)
        XCTAssertTrue(staleRef.isError && staleRef.text.contains("is not in the latest read"), staleRef.text)
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, tapsBeforeGuards)

        let cancelOp = PhoneOperationCancellation()
        cancelOp.cancel()
        let stopped = await PhoneOperationCancellation.$current.withValue(cancelOp) {
            await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":\#(ref5)}],"light":true,"picture":false,"stream_continue":true}"#)
        }
        XCTAssertTrue(stopped.isError)
        XCTAssertEqual(stopped.text, Computer.stoppedResult.text)
        XCTAssertEqual(wda.bodies("POST /wda/tap").count, tapsBeforeGuards)

        // 5. Normal task approval & screen isolation remain intact after Fast Voice completes.
        XCTAssertEqual(core.pendingApproval?.id, pending.id, "Fast Voice must never alter a normal task's pending approval")
        calc.setFront("com.example.shop")
        let normalInfoTap = await core.call("do", ["actions": [["tap": 2]], "picture": false], session: "mcp-calc-iso")
        XCTAssertFalse(normalInfoTap.isError, "Normal task must keep its own Shop refs intact: \(normalInfoTap.text)")
    }

    func testFastVoicePreservesEmptyInputFieldsAndVoiceToTextSwitch() async throws {
        let wda = FakeWDA()
        let voiceMode = LockedBox(false)
        let fieldValue = LockedBox("")
        let keyboardUp = LockedBox(false)
        let sentMessages = LockedBox<[String]>([])

        @Sendable func currentNodes() -> [Node] {
            var nodes: [Node] = [
                Node("NavigationBar", "文件传输助手", [0, 54, 402, 44]),
                Node("StaticText", "历史消息", [24, 140, 200, 32]),
            ]
            if voiceMode.value {
                nodes.append(contentsOf: [
                    Node("Button", "文本", [8, 792, 32, 32]),
                    Node("Button", "按住 说话", [48, 792, 266, 36]),
                    Node("Button", "表情", [322, 792, 32, 32]),
                    Node("Button", "更多", [362, 792, 32, 32]),
                ])
            } else {
                let y = keyboardUp.value ? 450.0 : 797.0
                nodes.append(contentsOf: [
                    Node("Button", "语音", [8, y - 5, 32, 32]),
                    // Unlabeled empty TextField (real WeChat bottom input bar shape) + hidden 1x1 proxy.
                    Node("TextField", nil, [48, y, 266, 36], value: fieldValue.value),
                    Node("TextField", nil, [0, 0, 1, 1], value: ""),
                    // TextView nested inside a container echoing its text must not be dropped by lean in Fast Voice.
                    Node("Other", "草稿容器", [24, 700, 300, 40], [
                        Node("TextView", nil, [24, 700, 300, 40], value: ""),
                    ]),
                    Node("Other", "Reply", [24, 640, 300, 40], [
                        Node("TextView", "Reply", [24, 640, 300, 40], value: ""),
                    ]),
                    Node("Button", "表情", [322, y - 5, 32, 32]),
                    Node("Button", "更多", [362, y - 5, 32, 32]),
                ])
                if keyboardUp.value {
                    nodes.append(Node("Keyboard", nil, [0, 500, 402, 374], [
                        Node("Key", "空格", [100, 810, 180, 40]),
                        Node("Button", "发送", [300, 810, 90, 40]),
                    ]))
                }
            }
            return nodes
        }

        @Sendable func buildTree() -> JSON {
            func encode(_ n: Node) -> JSON {
                [
                    "type": .string("XCUIElementType\(n.type)"),
                    "label": n.label.map(JSON.string) ?? .null,
                    "value": n.value.map(JSON.string) ?? .null,
                    "rect": [
                        "x": .number(n.frame[0]), "y": .number(n.frame[1]),
                        "width": .number(n.frame[2]), "height": .number(n.frame[3]),
                    ],
                    "children": .array(n.children.map(encode)),
                ]
            }
            return [
                "type": "XCUIElementTypeApplication",
                "label": "微信",
                "rect": ["x": 0, "y": 0, "width": 402, "height": 874],
                "children": .array(currentNodes().map(encode)),
            ]
        }

        wda.set("GET /wda/screen") { _ in (200, ["value": ["screenSize": ["width": 402, "height": 874]]]) }
        wda.set("GET /wda/activeAppInfo") { _ in (200, ["value": ["bundleId": "com.tencent.xin", "name": "微信"]]) }
        wda.set("GET /source") { _ in (200, ["value": buildTree()]) }
        wda.set("GET /wda/focusedElement") { _ in
            guard keyboardUp.value else { return (200, ["value": .null]) }
            return (200, ["value": ["value": .string(fieldValue.value), "x": 48, "y": 450, "width": 266, "height": 36]])
        }
        wda.set("POST /wda/tap") { body in
            let x = body?["x"]?.double ?? -1
            let y = body?["y"]?.double ?? -1
            if voiceMode.value, x >= 8, x <= 40, y >= 792, y <= 824 {
                voiceMode.value = false
            } else if !voiceMode.value, x >= 48, x <= 314, y >= 797, y <= 833 {
                keyboardUp.value = true
            } else if keyboardUp.value, x >= 300, x <= 390, y >= 810, y <= 850 {
                let text = fieldValue.value
                if !text.isEmpty {
                    sentMessages.update { $0.append(text) }
                    fieldValue.value = ""
                }
            }
            return (200, ["value": .null])
        }
        wda.set("POST /wda/keys") { body in
            let typed = (body?["value"]?.array ?? []).compactMap(\.string).joined()
            if typed == "\n" {
                let text = fieldValue.value
                if !text.isEmpty {
                    sentMessages.update { $0.append(text) }
                    fieldValue.value = ""
                }
            } else {
                fieldValue.update { $0 += typed }
            }
            return (200, ["value": .null])
        }

        let host = FakeHost()
        host.state.value = .automationReady(revision: 3)
        let config = CoreConfig(approvalWait: 0, toolDeadline: 6, actionCap: 3, readTimeout: 1, busyWait: 0.2, treeFormat: "json", humanize: false)
        let core = PokiCore(config: config, host: host, transport: wda)

        // 1. Ordinary look must keep existing behavior (omit unlabeled empty TextField/TextView).
        let ordinary = await core.call("look", ["picture": false], session: "ordinary-chat")
        XCTAssertFalse(ordinary.text.contains("TextField \"\""), "Ordinary look must stay unchanged for unlabeled empty TextField: \(ordinary.text)")
        XCTAssertFalse(ordinary.text.contains("TextView \"\""), "Ordinary look must stay unchanged for unlabeled empty TextView: \(ordinary.text)")

        // 2. Fast Voice look preserves empty TextField/TextView with clear role + ref while skipping 1x1 hidden proxy.
        let fastLook = await core.fastVoiceTool("look", arguments: #"{"light":true,"picture":false}"#)
        XCTAssertFalse(fastLook.isError, fastLook.text)
        XCTAssertTrue(fastLook.text.contains("TextField \"\" [48,797,266,36] (empty input field)"), fastLook.text)
        XCTAssertTrue(fastLook.text.contains("TextView \"\" [24,700,300,40] (empty input field)"), fastLook.text)
        XCTAssertTrue(fastLook.text.contains("TextView \"Reply\" [24,640,300,40]"), fastLook.text)
        XCTAssertFalse(fastLook.text.contains("[0,0,1,1]"), "1x1 hidden proxy TextField must stay excluded: \(fastLook.text)")

        let fieldRef: Int? = fastLook.text.split(separator: "\n").compactMap { line in
            guard line.contains("TextField \"\" [48,797,266,36]") else { return nil }
            let digits = line.drop(while: { !$0.isNumber }).prefix(while: \.isNumber)
            return Int(digits)
        }.first
        let emptyFieldRef = try XCTUnwrap(fieldRef, "Expected numbered ref for empty TextField: \(fastLook.text)")

        // 3. Fast Voice native type with ref + key return sends the message cleanly.
        let typed = await core.fastVoiceTool("do", arguments: #"{"actions":[{"type":"你好","ref":\#(emptyFieldRef)}],"light":true,"picture":false}"#)
        XCTAssertFalse(typed.isError, typed.text)
        XCTAssertEqual(fieldValue.value, "你好")
        let submitted = await core.fastVoiceTool("do", arguments: #"{"actions":[{"key":"return"}],"light":true,"picture":false}"#)
        XCTAssertFalse(submitted.isError, submitted.text)
        XCTAssertEqual(sentMessages.value, ["你好"])

        // 4. Voice mode shows the four real bottom-bar buttons (文本, 按住 说话, 表情, 更多) and no TextField;
        // tapping 文本 reveals the numbered empty TextField.
        voiceMode.value = true
        keyboardUp.value = false
        let voiceLook = await core.fastVoiceTool("look", arguments: #"{"light":true,"picture":false}"#)
        XCTAssertTrue(voiceLook.text.contains("Button \"文本\""), voiceLook.text)
        XCTAssertTrue(voiceLook.text.contains("Button \"按住 说话\""), voiceLook.text)
        XCTAssertTrue(voiceLook.text.contains("Button \"表情\""), voiceLook.text)
        XCTAssertTrue(voiceLook.text.contains("Button \"更多\""), voiceLook.text)
        let voiceElementLines = voiceLook.text.split(separator: "\n").filter { !$0.hasPrefix("gone since the last read:") }.joined(separator: "\n")
        XCTAssertFalse(voiceElementLines.contains("TextField"), voiceLook.text)

        let textToggleRef: Int? = voiceLook.text.split(separator: "\n").compactMap { line in
            guard line.contains("Button \"文本\"") else { return nil }
            let digits = line.drop(while: { !$0.isNumber }).prefix(while: \.isNumber)
            return Int(digits)
        }.first
        let toggleRef = try XCTUnwrap(textToggleRef, "Expected ref for 文本 button: \(voiceLook.text)")
        let switched = await core.fastVoiceTool("do", arguments: #"{"actions":[{"tap":\#(toggleRef)}],"light":true,"picture":false}"#)
        XCTAssertFalse(switched.isError, switched.text)
        XCTAssertTrue(switched.text.contains("TextField \"\" [48,797,266,36] (empty input field)"), switched.text)
    }
}

#if canImport(Vision) && canImport(ImageIO) && canImport(CoreText) && os(macOS)
import CoreGraphics
import CoreText
import ImageIO
import UniformTypeIdentifiers

final class PictureSketchTests: XCTestCase {
    static func png(_ draw: (CGContext) -> Void) -> Data {
        let width = 402, height = 874
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 0.2, green: 0.2, blue: 0.2, alpha: 1))
        draw(context)
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    /// Seen on the simulator: a scroll indicator fading out after a drag made a no-op wait answer
    /// screen_changed: true. A picture change is what a person would see.
    func testAFadingScrollIndicatorIsNotAChangeButASheetIs() throws {
        let plain = PictureSketch(png: Self.png { _ in })
        let indicator = PictureSketch(png: Self.png { $0.fill(CGRect(x: 396, y: 300, width: 3, height: 120)) })
        let cursor = PictureSketch(png: Self.png { $0.fill(CGRect(x: 40, y: 700, width: 2, height: 22)) })
        let sheet = PictureSketch(png: Self.png { $0.fill(CGRect(x: 0, y: 0, width: 402, height: 300)) })
        let photo = PictureSketch(png: Self.png { $0.fill(CGRect(x: 100, y: 400, width: 120, height: 120)) })
        XCTAssertNil(plain.hash, "decoded, not hashed")
        XCTAssertFalse(indicator.differs(from: plain))
        XCTAssertFalse(cursor.differs(from: plain))
        XCTAssertTrue(sheet.differs(from: plain))
        XCTAssertTrue(photo.differs(from: plain))
        XCTAssertFalse(plain.differs(from: PictureSketch(png: Self.png { _ in })))
        // A long indicator, as iOS draws it beside a two-page list, is a change (it moves a column of
        // cells), and the change is told by its share and box, so the reader knows it is a strip.
        let longIndicator = PictureSketch(png: Self.png { $0.fill(CGRect(x: 396, y: 110, width: 3, height: 700)) })
        let change = try XCTUnwrap(longIndicator.change(from: plain))
        XCTAssertTrue(longIndicator.differs(from: plain))
        XCTAssertTrue(change.share > 0.01 && change.share < 0.05, "\(change)")
        XCTAssertTrue(change.x > 0.9 && change.width <= 2.0 / 32 && change.height > 0.7, "\(change)")
        let page = try XCTUnwrap(sheet.change(from: plain))
        // CoreGraphics draws from the bottom, so the sheet is the lower third of the picture.
        XCTAssertTrue(page.share > 0.3 && page.width == 1 && page.height < 0.4 && page.y + page.height == 1, "\(page)")
    }
}

final class TextRecognitionTests: XCTestCase {
    /// Vision reads a rendered word back, with its box in parts of the picture from the top left.
    func testVisionReadsTextWithTopLeftBoxes() throws {
        let width = 600, height = 300
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateWithName("Helvetica" as CFString, 64, nil)
        let text = NSAttributedString(string: "Poki 13", attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font, NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 0, green: 0, blue: 0, alpha: 1)])
        context.textPosition = CGPoint(x: 40, y: 200) // near the top: CoreGraphics counts from the bottom
        CTLineDraw(CTLineCreateWithAttributedString(text), context)
        let image = context.makeImage()!
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        // On a thread of its own with a limit, so a Vision that never answers fails the test instead of the run.
        let png = data as Data
        let box = LockedBox<[RecognizedText]??>(nil)
        let done = DispatchSemaphore(value: 0)
        Thread { box.value = .some(TextRecognizer.recognize(png: png)); done.signal() }.start()
        XCTAssertEqual(done.wait(timeout: .now() + 60), .success, "Vision did not answer within 60 s")
        let found = try XCTUnwrap(box.value ?? nil)
        let line = try XCTUnwrap(found.first { $0.text.contains("13") }, "\(found)")
        XCTAssertLessThan(line.box.y, 0.5, "the box is measured from the top: \(line.box)")
    }
}
#endif
