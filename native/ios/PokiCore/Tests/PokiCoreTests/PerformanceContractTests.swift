import Foundation
import XCTest
@testable import PokiCore

/// Contract and regression tests protecting the fast control pipeline optimizations across JSON,
/// XML scanning, linear Layout indexing, event-driven Gate wakeup, picture omission, direct
/// in-process transport, and adaptive settle pacing.
final class PerformanceContractTests: XCTestCase {

    func testJSONFastParseAndSerializeMatchesCodableAndSpecialCharacters() throws {
        let payload: JSON = [
            "z": true,
            "a": false,
            "zero": 0,
            "one": 1,
            "neg": -42,
            "frac": 3.25,
            "nullVal": .null,
            "url": "https://example.com/a/b/c",
            "escaped": "line1\nline2\t\"q\"\\bs\u{08}ff\u{0C}cr\rctl\u{01}",
            "nested": [["k": "v"], [0, 1, true, false, .null]],
        ]

        let raw = payload.data()
        let text = String(decoding: raw, as: UTF8.self)
        // Keys must be sorted and forward slashes left unescaped (matching JSONEncoder [.sortedKeys, .withoutEscapingSlashes]).
        XCTAssertTrue(text.contains("\"https://example.com/a/b/c\""), text)
        XCTAssertTrue(text.contains("\\n") && text.contains("\\t") && text.contains("\\u0001"), text)
        let aIdx = try XCTUnwrap(text.range(of: "\"a\":")?.lowerBound)
        let zIdx = try XCTUnwrap(text.range(of: "\"z\":")?.lowerBound)
        XCTAssertLessThan(aIdx, zIdx, "keys must be serialized in sorted order")

        // Round-trip through JSON.parse must preserve bool vs 0/1 numeric distinction.
        let parsed = try JSON.parse(raw)
        XCTAssertEqual(parsed, payload)
        XCTAssertEqual(parsed["z"], .bool(true))
        XCTAssertEqual(parsed["a"], .bool(false))
        XCTAssertEqual(parsed["zero"], .number(0))
        XCTAssertEqual(parsed["one"], .number(1))

        // JSON fragments must parse cleanly.
        XCTAssertEqual(try JSON.parse("\"hello\""), .string("hello"))
        XCTAssertEqual(try JSON.parse("42"), .number(42))
        XCTAssertEqual(try JSON.parse("true"), .bool(true))
        XCTAssertEqual(try JSON.parse("null"), .null)

        // Non-finite numbers fall back to "null" matching JSONEncoder failure fallback.
        XCTAssertEqual(JSON.number(.infinity).serialized(), "null")
        XCTAssertEqual(JSON.number(.nan).serialized(), "null")
    }

    func testFlattenXMLFastMatchesFoundationOnEntitiesNestedTreeAndFallbacks() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <AppiumAUT>
          <XCUIElementTypeApplication type="XCUIElementTypeApplication" name="DemoApp" label="Demo" x="0" y="0" width="390" height="844">
            <XCUIElementTypeNavigationBar type="XCUIElementTypeNavigationBar" name="TopBar" label="A &amp; B &lt;1&gt; &quot;hi&quot; &apos;ok&apos;&#10;next &#x26;" x="0" y="44" width="390" height="44"/>
            <XCUIElementTypeCell type="XCUIElementTypeCell" name="Row1" label="Row 1" x="0" y="100" width="390" height="60" enabled="false" selected="true">
              <XCUIElementTypeButton type="XCUIElementTypeButton" name="Go" label="Go" value="ready" x="300" y="110" width="70" height="40"/>
              <XCUIElementTypeOther type="XCUIElementTypeOther" name="Zero" x="0" y="0" width="0" height="0"/>
            </XCUIElementTypeCell>
            <XCUIElementTypeButton type="XCUIElementTypeButton" name="Hidden" label="Hidden" visible="false" x="10" y="200" width="80" height="40"/>
          </XCUIElementTypeApplication>
        </AppiumAUT>
        """
        let parsed = try XCTUnwrap(flattenXML(Data(xml.utf8)))
        XCTAssertEqual(parsed.root.label, "Demo")
        XCTAssertEqual(parsed.root.name, "DemoApp")
        XCTAssertEqual(parsed.elements.count, 3)

        let nav = parsed.elements[0]
        XCTAssertEqual(nav.type, "NavigationBar")
        XCTAssertEqual(nav.label, "A & B <1> \"hi\" 'ok'\nnext &")
        XCTAssertEqual(nav.frame, Rect(x: 0, y: 44, width: 390, height: 44))
        XCTAssertEqual(nav.depth, 1)

        let cell = parsed.elements[1]
        let btn = parsed.elements[2]
        XCTAssertEqual(cell.type, "Cell")
        XCTAssertFalse(cell.enabled)
        XCTAssertTrue(cell.selected)
        XCTAssertTrue(cell.contains(btn), "parent Cell node..end range must contain child Button")
        XCTAssertEqual(btn.value, "ready")
        XCTAssertTrue(btn.enabled)
        XCTAssertFalse(btn.selected)

        // Comment forces fallback to Foundation XMLParser and must still parse identically.
        let withComment = xml.replacingOccurrences(of: "<AppiumAUT>", with: "<AppiumAUT><!-- comment -->")
        let fallbackParsed = try XCTUnwrap(flattenXML(Data(withComment.utf8)))
        XCTAssertEqual(fallbackParsed.elements, parsed.elements)
        XCTAssertEqual(fallbackParsed.root.label, parsed.root.label)

        // Malformed XML must return nil.
        XCTAssertNil(flattenXML(Data("<AppiumAUT><XCUIElementTypeButton x=\"1\"></AppiumAUT>".utf8)))
    }

    func testLayoutLinearIndexMatchesBruteForceReferenceOnDenseOverlappingTree() {
        let screen = ScreenSize(width: 390, height: 844)
        let screenRect = Rect(x: 0, y: 0, width: screen.width, height: screen.height)
        var elements: [Element] = []
        var counter = 1 // application root is 1

        func add(type: String, label: String?, frame: Rect, depth: Int, children: () -> Void = {}) {
            counter += 1
            let node = counter
            let idx = elements.count
            elements.append(Element(type: type, label: label, value: nil, identifier: label, frame: frame, depth: depth, node: node, end: node))
            children()
            elements[idx].end = counter
        }

        // ScrollView with 200 cells, some collapsed (long text with no text children), some expanded.
        add(type: "ScrollView", label: nil, frame: Rect(x: 0, y: 88, width: 390, height: 700), depth: 1) {
            for i in 0..<120 {
                let y = Double(96 + i * 56)
                let longLabel = i % 7 == 0 ? String(repeating: "Long collapsed summary text ", count: 3) + "#\(i)" : "Row \(i)"
                add(type: "Cell", label: longLabel, frame: Rect(x: 0, y: y, width: 390, height: 52), depth: 2) {
                    if i % 7 != 0 {
                        add(type: "Button", label: "Action \(i)", frame: Rect(x: 280, y: y + 6, width: 90, height: 40), depth: 3)
                    }
                }
            }
        }
        // Empty WebView covering > 1/3 of screen and an empty large Button covering > 1/3.
        add(type: "WebView", label: nil, frame: Rect(x: 0, y: 200, width: 390, height: 300), depth: 1)
        add(type: "Button", label: "PhotoGrid", frame: Rect(x: 0, y: 120, width: 390, height: 400), depth: 1)
        // Floating chrome bar + overlapping sheet drawn later in the tree.
        add(type: "TabBar", label: "Tabs", frame: Rect(x: 0, y: 760, width: 390, height: 84), depth: 1) {
            add(type: "Button", label: "HomeTab", frame: Rect(x: 20, y: 770, width: 80, height: 50), depth: 2)
        }
        add(type: "Other", label: "ReplyBar", frame: Rect(x: 0, y: 690, width: 390, height: 60), depth: 1)

        // Independent brute-force oracle mirroring the pre-optimization O(N) per-element covers() contract.
        let barTypes: Set<String> = ["NavigationBar", "TabBar", "Toolbar", "Keyboard", "StatusBar"]
        let scrollerTypes: Set<String> = ["ScrollView", "Table", "CollectionView", "WebView"]
        func bruteForceCovers(_ target: Element) -> [Element] {
            elements.filter { c in
                guard c.node != target.node, !c.contains(target), !target.contains(c), c.frame.intersects(target.frame) else { return false }
                let encloses = c.frame.x <= target.frame.x + 0.5 && c.frame.y <= target.frame.y + 0.5 && c.frame.maxX >= target.frame.maxX - 0.5 && c.frame.maxY >= target.frame.maxY - 0.5
                if encloses && (barTypes.contains(c.type) || c.text.isEmpty) { return false }
                if c.text.isEmpty && !elements.contains(where: { c.contains($0) && !$0.text.isEmpty }) { return false }
                if barTypes.contains(c.type) { return true }
                guard c.node > target.end, !scrollerTypes.contains(c.type) else { return false }
                if elements.contains(where: { scrollerTypes.contains($0.type) && $0.contains(c) && !$0.contains(target) }) { return false }
                return c.frame.area < 0.5 * screenRect.area
            }
        }

        let layout = Layout(all: elements, screen: screen)
        for e in elements {
            XCTAssertEqual(layout.covers(e), bruteForceCovers(e), "covers mismatch for \(e.type) node \(e.node)")
            XCTAssertEqual(layout.isCollapsed(e), isCollapsed(e, in: elements), "isCollapsed mismatch for \(e.type) node \(e.node)")
            XCTAssertEqual(layout.coversScreenAlone(e), coversScreenAlone(e, in: elements, screen: screen), "coversScreenAlone mismatch for \(e.type) node \(e.node)")
        }
    }

    func testGateWakesWaitingCallerImmediatelyOnLeaveAndRespectsTimeout() async {
        let gate = Gate()
        XCTAssertTrue(gate.tryEnter())

        // Timeout returns false promptly without leaking waiter state.
        let timedOut = await gate.enter(waiting: 0.02)
        XCTAssertFalse(timedOut)

        // When the holder leaves, a queued waiter wakes immediately rather than sleeping a 50 ms poll tick.
        let releaseAt = LockedBox<Double>(0)
        let waiter = Task { () -> (entered: Bool, wokenAt: Double) in
            let ok = await gate.enter(waiting: 1.0)
            return (ok, ProcessInfo.processInfo.systemUptime)
        }
        try? await Task.sleep(nanoseconds: 15_000_000)
        releaseAt.value = ProcessInfo.processInfo.systemUptime
        gate.leave()

        let result = await waiter.value
        XCTAssertTrue(result.entered)
        let wakeupMs = (result.wokenAt - releaseAt.value) * 1000
        XCTAssertLessThan(wakeupMs, 35, "event-driven Gate wakeup should be well below the old 50 ms polling interval (was \(wakeupMs) ms)")
        gate.leave()

        // Gate remains reusable after handoff.
        XCTAssertTrue(gate.tryEnter())
        gate.leave()
    }

    func testPictureFalseSkipsScreenshotCaptureAndFallbackCapturesWhenTreeFails() async {
        let (core, wda, host) = makeCore()
        let first = await core.call("look", ["picture": false])
        XCTAssertFalse(first.isError, first.text)
        XCTAssertNil(first.jpeg)
        XCTAssertTrue(first.text.contains("picture: left out (picture: false)"), first.text)
        XCTAssertEqual(wda.sent.filter { $0 == "GET /screenshot" }.count, 0, "picture: false must skip GET /screenshot")
        XCTAssertEqual(host.widths.value.count, 0, "picture: false must skip host JPEG encoding")

        // When the tree fails under picture: false, Core falls back to capturing a screenshot so the caller is never left blind.
        wda.set("GET /source") { _ in (500, ["value": ["error": "unknown error", "message": "tree unavailable"]]) }
        let degraded = await core.call("look", ["picture": false])
        XCTAssertGreaterThanOrEqual(wda.sent.filter { $0 == "GET /screenshot" }.count, 1, "tree failure under picture: false must fall back to capturing a screenshot")
        XCTAssertTrue(degraded.text.contains("tree unavailable"), degraded.text)
    }

    func testDirectAutomationTransportBypassesHTTPRoundTripsAndPreservesForegroundOnError() async {
        final class FakeDirectTransport: DirectAutomationTransport, @unchecked Sendable {
            private let lock = NSLock()
            var httpCalls: [String] = []
            var directTreeCalls = 0
            var directScreenCalls = 0
            var directSizeCalls = 0
            var directLockCalls = 0
            var failTree = false
            var holds = false

            var holdsARequest: Bool { lock.withLock { holds } }

            func fetchDirectTree(timeout: Double) async throws -> DirectTreeResult {
                let shouldFail = lock.withLock { directTreeCalls += 1; return failTree }
                if shouldFail {
                    var err = RunnerError(message: "the runner refused GET /source: no element tree: direct_fail", delivery: .notSent, status: 500, code: "unknown error")
                    err.foreground = Foreground(bundleID: "com.example.direct", name: "DirectApp")
                    throw err
                }
                let el = Element(type: "Button", label: "DirectBtn", value: nil, identifier: "DirectBtn", frame: Rect(x: 20, y: 120, width: 120, height: 44), depth: 1, node: 2, end: 2)
                return DirectTreeResult(elements: [el], foreground: Foreground(bundleID: "com.example.direct", name: "DirectApp"))
            }

            func fetchDirectScreenshot(timeout: Double) async throws -> DirectScreenCapture {
                lock.withLock { directScreenCalls += 1 }
                return DirectScreenCapture(data: Data("raw-direct-png".utf8))
            }

            func fetchDirectScreenSize(timeout: Double) async throws -> ScreenSize {
                lock.withLock { directSizeCalls += 1 }
                return ScreenSize(width: 390, height: 844)
            }

            func fetchDirectLocked(timeout: Double) async throws -> Bool {
                lock.withLock { directLockCalls += 1 }
                return false
            }

            func send(method: String, url: URL, body: Data?, timeout: Double) async throws -> (status: Int, body: Data) {
                let key = "\(method) \(url.path)"
                lock.withLock { httpCalls.append(key) }
                if method == "POST", url.path == "/session" {
                    let ok: JSON = ["value": ["sessionId": "s1"]]
                    return (200, ok.data())
                }
                if method == "POST", url.path.hasSuffix("/appium/settings") || url.path.hasSuffix("/wda/tap") {
                    let ok: JSON = ["value": .null]
                    return (200, ok.data())
                }
                let missing: JSON = ["value": ["error": "unknown command"]]
                return (404, missing.data())
            }
        }

        let transport = FakeDirectTransport()
        let host = FakeHost()
        var config = CoreConfig(approvalWait: 0.3, toolDeadline: 6, actionCap: 3, readTimeout: 1, busyWait: 0.2, treeFormat: "xml", humanize: false)
        config.sensitive.enabled = false
        let core = PokiCore(config: config, host: host, transport: transport)

        let looked = await core.call("look", [:])
        XCTAssertFalse(looked.isError, looked.text)
        XCTAssertTrue(looked.text.contains("DirectApp"), looked.text)
        XCTAssertTrue(looked.text.contains("DirectBtn"), looked.text)
        XCTAssertNotNil(looked.jpeg)
        XCTAssertEqual(transport.directTreeCalls, 1)
        XCTAssertEqual(transport.directScreenCalls, 1)
        XCTAssertEqual(transport.directSizeCalls, 1)
        XCTAssertFalse(transport.httpCalls.contains { $0.contains("/source") || $0.contains("/screenshot") || $0.contains("/wda/activeAppInfo") || $0.contains("/wda/screen") }, "HTTP read routes must be bypassed: \(transport.httpCalls)")

        let tapped = await core.call("do", ["actions": [["tap": 1]]])
        XCTAssertFalse(tapped.isError, tapped.text)
        XCTAssertGreaterThanOrEqual(transport.directLockCalls, 1)
        XCTAssertFalse(transport.httpCalls.contains { $0.contains("/wda/locked") }, "lock check must use fetchDirectLocked")

        // When direct tree fails, foreground attribution from RunnerError.foreground must survive.
        transport.failTree = true
        let failedLook = await core.call("look", [:])
        XCTAssertTrue(failedLook.text.contains("DirectApp"), failedLook.text)
        XCTAssertTrue(failedLook.text.contains("direct_fail"), failedLook.text)
    }

    func testQuickReadSettleExitsEarlyWhenScreenChangesAndHonorsLegacyModeWhenOff() async {
        // Quick read ON: tap that immediately changes the screen settles early instead of waiting 450 ms.
        let wdaFast = FakeWDA()
        let pageFast = LockedBox(0)
        wdaFast.set("GET /source") { _ in
            let title = pageFast.value == 0 ? "BeforeTap" : "AfterTap"
            let root: JSON = ["type": "XCUIElementTypeApplication", "label": "Settings", "rect": ["x": 0, "y": 0, "width": 390, "height": 844],
                              "children": [["type": "XCUIElementTypeButton", "label": .string(title), "rect": ["x": 20, "y": 120, "width": 200, "height": 44]]]]
            return (200, ["value": root])
        }
        wdaFast.set("POST /wda/tap") { _ in pageFast.value = 1; return (200, ["value": .null]) }
        let (coreFast, _, _) = makeCore(wdaFast) { $0.quickRead = { true } }
        _ = await coreFast.call("look", [:])
        let t0 = ProcessInfo.processInfo.systemUptime
        let fastRes = await coreFast.call("do", ["actions": [["tap": 1]]])
        let fastMs = (ProcessInfo.processInfo.systemUptime - t0) * 1000
        XCTAssertTrue(fastRes.text.contains("AfterTap"), fastRes.text)
        XCTAssertTrue(fastRes.text.contains("the screen had changed and held still"), fastRes.text)
        XCTAssertLessThan(fastMs, 350, "responsive tap under quickRead should settle well before the 450 ms fixed wait (took \(fastMs) ms)")

        // Quick read OFF: keeps legacy fixed 450 ms settle pause verbatim.
        let wdaLegacy = FakeWDA()
        let pageLegacy = LockedBox(0)
        wdaLegacy.set("GET /source") { _ in
            let title = pageLegacy.value == 0 ? "BeforeTap" : "AfterTap"
            let root: JSON = ["type": "XCUIElementTypeApplication", "label": "Settings", "rect": ["x": 0, "y": 0, "width": 390, "height": 844],
                              "children": [["type": "XCUIElementTypeButton", "label": .string(title), "rect": ["x": 20, "y": 120, "width": 200, "height": 44]]]]
            return (200, ["value": root])
        }
        wdaLegacy.set("POST /wda/tap") { _ in pageLegacy.value = 1; return (200, ["value": .null]) }
        let (coreLegacy, _, _) = makeCore(wdaLegacy) { $0.quickRead = { false } }
        _ = await coreLegacy.call("look", [:])
        let legacyRes = await coreLegacy.call("do", ["actions": [["tap": 1]]])
        XCTAssertTrue(legacyRes.text.contains("AfterTap"), legacyRes.text)
        XCTAssertTrue(legacyRes.text.contains("paused 450 ms before reading"), legacyRes.text)
    }

    func testMultiStepBatchWaitsForDelayedDeleteAlertAfterEarlierStepChangedScreen() async {
        let wda = FakeWDA()
        let stage = LockedBox(0)
        let taps = LockedBox(0)

        wda.set("GET /source") { _ in
            let children: [JSON]
            switch stage.value {
            case 0:
                children = [
                    ["type": "XCUIElementTypeButton", "label": "Photo 1", "rect": ["x": 20, "y": 120, "width": 200, "height": 44]],
                    ["type": "XCUIElementTypeButton", "label": "Trash", "rect": ["x": 20, "y": 220, "width": 200, "height": 44]],
                    ["type": "XCUIElementTypeButton", "label": "Info", "rect": ["x": 20, "y": 320, "width": 200, "height": 44]],
                ]
            case 1:
                children = [
                    ["type": "XCUIElementTypeButton", "label": "Selected 1", "rect": ["x": 20, "y": 120, "width": 200, "height": 44]],
                    ["type": "XCUIElementTypeButton", "label": "Trash", "rect": ["x": 20, "y": 220, "width": 200, "height": 44]],
                    ["type": "XCUIElementTypeButton", "label": "Info", "rect": ["x": 20, "y": 320, "width": 200, "height": 44]],
                ]
            default:
                children = [
                    ["type": "XCUIElementTypeAlert", "label": "Delete", "rect": ["x": 10, "y": 260, "width": 370, "height": 180], "children": [
                        ["type": "XCUIElementTypeStaticText", "label": "Delete this photo?", "rect": ["x": 20, "y": 276, "width": 300, "height": 36]],
                        ["type": "XCUIElementTypeButton", "label": "Delete Photo", "rect": ["x": 20, "y": 320, "width": 200, "height": 44]],
                    ]],
                ]
            }
            return (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Photos", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": .array(children)]])
        }
        wda.set("POST /wda/tap") { _ in
            let n = taps.update { $0 += 1; return $0 }
            if n == 1 {
                stage.value = 1
            } else if n == 2 {
                Task {
                    try? await Task.sleep(nanoseconds: 180_000_000)
                    stage.value = 2
                }
            }
            return (200, ["value": .null])
        }

        let (core, _, _) = makeCore(wda) {
            $0.quickRead = { true }
            $0.sensitive.enabled = true
        }
        _ = await core.call("look", [:])
        let res = await core.call("do", ["actions": [["tap": 1], ["tap": 2], ["tap": 3]]])

        XCTAssertEqual(taps.value, 2, "step 3 must be held back until the delayed delete confirmation alert is inspected: \(res.text)")
        XCTAssertTrue(res.isError, res.text)
        XCTAssertTrue(res.text.contains("action 3 was not sent"), res.text)
        XCTAssertTrue(res.text.contains("deleting"), res.text)
        XCTAssertTrue(res.text.contains("Delete Photo"), res.text)
    }

    func testApprovalSplitTailWaitsForDelayedConfirmationAlert() async {
        let wda = FakeWDA()
        let stage = LockedBox(0)
        let taps = LockedBox(0)

        wda.set("GET /source") { _ in
            let children: [JSON]
            switch stage.value {
            case 0:
                children = [
                    ["type": "XCUIElementTypeButton", "label": "Select Item", "rect": ["x": 20, "y": 120, "width": 200, "height": 44]],
                    ["type": "XCUIElementTypeButton", "label": "Pay $5", "rect": ["x": 20, "y": 220, "width": 200, "height": 44]],
                    ["type": "XCUIElementTypeButton", "label": "Details", "rect": ["x": 20, "y": 320, "width": 200, "height": 44]],
                ]
            case 1:
                children = [
                    ["type": "XCUIElementTypeButton", "label": "Item Selected", "rect": ["x": 20, "y": 120, "width": 200, "height": 44]],
                    ["type": "XCUIElementTypeButton", "label": "Pay $5", "rect": ["x": 20, "y": 220, "width": 200, "height": 44]],
                    ["type": "XCUIElementTypeButton", "label": "Details", "rect": ["x": 20, "y": 320, "width": 200, "height": 44]],
                ]
            default:
                children = [
                    ["type": "XCUIElementTypeAlert", "label": "Confirm", "rect": ["x": 10, "y": 260, "width": 370, "height": 180], "children": [
                        ["type": "XCUIElementTypeStaticText", "label": "Delete saved card?", "rect": ["x": 20, "y": 276, "width": 300, "height": 36]],
                        ["type": "XCUIElementTypeButton", "label": "Delete Card", "rect": ["x": 20, "y": 320, "width": 200, "height": 44]],
                    ]],
                ]
            }
            return (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Shop", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": .array(children)]])
        }
        wda.set("POST /wda/tap") { _ in
            let n = taps.update { $0 += 1; return $0 }
            if n == 1 {
                stage.value = 1
            } else if n == 2 {
                Task {
                    try? await Task.sleep(nanoseconds: 180_000_000)
                    stage.value = 2
                }
            }
            return (200, ["value": .null])
        }

        let (core, _, _) = makeCore(wda) {
            $0.quickRead = { true }
            $0.sensitive.enabled = true
            $0.approvalWait = 2
        }
        _ = await core.call("look", [:])
        let approver = Task {
            let appeared = await eventually(1.5) { core.approvals.pending != nil }
            if appeared, let id = core.approvals.pending?.id {
                core.approvals.resolve(id: id, approved: true)
            }
        }
        let res = await core.call("do", ["actions": [["tap": 1], ["tap": 2], ["tap": 3]]])
        await approver.value

        XCTAssertEqual(taps.value, 2, "step 3 after an approval split must still wait for the delayed alert: \(res.text)")
        XCTAssertTrue(res.isError, res.text)
        XCTAssertTrue(res.text.contains("action 3 was not sent"), res.text)
        XCTAssertTrue(res.text.contains("deleting"), res.text)
        XCTAssertTrue(res.text.contains("Delete Card"), res.text)
    }

    func testMultiStepTypeThenReturnWaitsForDelayedResultsInsteadOfReturningIntermediateScreen() async {
        let wda = FakeWDA()
        let stage = LockedBox(0)

        wda.set("GET /source") { _ in
            let children: [JSON]
            switch stage.value {
            case 0:
                children = [
                    ["type": "XCUIElementTypeSearchField", "label": "Search", "value": "", "rect": ["x": 20, "y": 100, "width": 350, "height": 44]],
                ]
            case 1:
                children = [
                    ["type": "XCUIElementTypeSearchField", "label": "Search", "value": "weather", "rect": ["x": 20, "y": 100, "width": 350, "height": 44]],
                    ["type": "XCUIElementTypeKeyboard", "rect": ["x": 0, "y": 540, "width": 390, "height": 304], "children": [
                        ["type": "XCUIElementTypeButton", "label": "Search", "rect": ["x": 300, "y": 780, "width": 80, "height": 44]],
                    ]],
                ]
            default:
                children = [
                    ["type": "XCUIElementTypeStaticText", "label": "Sunny 22C", "rect": ["x": 20, "y": 120, "width": 200, "height": 44]],
                ]
            }
            return (200, ["value": ["type": "XCUIElementTypeApplication", "label": "SearchApp", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": .array(children)]])
        }
        wda.set("POST /wda/tap") { body in
            let y = body?["y"]?.double ?? 0
            if y < 200 {
                stage.value = 1
            } else {
                Task {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    stage.value = 2
                }
            }
            return (200, ["value": .null])
        }
        wda.set("POST /wda/keys") { _ in
            stage.value = 1
            return (200, ["value": .null])
        }

        let (core, _, _) = makeCore(wda) {
            $0.quickRead = { true }
            $0.sensitive.enabled = false
        }
        _ = await core.call("look", [:])
        let res = await core.call("do", ["actions": [["type": "weather", "ref": 1], ["key": "return"]]])

        XCTAssertFalse(res.isError, res.text)
        XCTAssertTrue(res.text.contains("Sunny 22C"), "final settle after type + key return must wait for search results rather than returning intermediate typed screen: \(res.text)")
    }

    func testMultiStepTapThenTapAndTapThenTypeWaitForDelayedFinalScreen() async {
        // Case A: [tap 1, tap 2] where tap 1 immediately updates the screen and tap 2 loads page 2 after 150 ms.
        let wdaTap = FakeWDA()
        let tapStage = LockedBox(0)
        wdaTap.set("GET /source") { _ in
            let children: [JSON]
            switch tapStage.value {
            case 0:
                children = [
                    ["type": "XCUIElementTypeButton", "label": "Filter Off", "rect": ["x": 20, "y": 100, "width": 200, "height": 44]],
                    ["type": "XCUIElementTypeButton", "label": "About", "rect": ["x": 20, "y": 200, "width": 200, "height": 44]],
                ]
            case 1:
                children = [
                    ["type": "XCUIElementTypeButton", "label": "Filter On", "rect": ["x": 20, "y": 100, "width": 200, "height": 44]],
                    ["type": "XCUIElementTypeButton", "label": "About", "rect": ["x": 20, "y": 200, "width": 200, "height": 44]],
                ]
            default:
                children = [
                    ["type": "XCUIElementTypeStaticText", "label": "iOS 27.3", "rect": ["x": 20, "y": 120, "width": 200, "height": 44]],
                ]
            }
            return (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Settings", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": .array(children)]])
        }
        wdaTap.set("POST /wda/tap") { body in
            let y = body?["y"]?.double ?? 0
            if y < 160 {
                tapStage.value = 1
            } else {
                Task {
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    tapStage.value = 2
                }
            }
            return (200, ["value": .null])
        }

        let (coreTap, _, _) = makeCore(wdaTap) {
            $0.quickRead = { true }
            $0.sensitive.enabled = true
        }
        _ = await coreTap.call("look", [:])
        let tapRes = await coreTap.call("do", ["actions": [["tap": 1], ["tap": 2]]])
        XCTAssertFalse(tapRes.isError, tapRes.text)
        XCTAssertTrue(tapRes.text.contains("iOS 27.3"), "final settle after [tap, tap] must wait for page 2 instead of returning step 1's screen: \(tapRes.text)")

        // Case B: [tap 1, type "hi"] (no ref) where tap 1 immediately updates the screen and typed text commits after 150 ms.
        let wdaType = FakeWDA()
        let typeStage = LockedBox(0)
        wdaType.set("GET /source") { _ in
            let buttonLabel = typeStage.value == 0 ? "Draft Off" : "Draft On"
            let fieldValue = typeStage.value >= 2 ? "hi" : ""
            let children: [JSON] = [
                ["type": "XCUIElementTypeButton", "label": .string(buttonLabel), "rect": ["x": 20, "y": 100, "width": 200, "height": 44]],
                ["type": "XCUIElementTypeTextField", "label": "Note", "value": .string(fieldValue), "rect": ["x": 20, "y": 200, "width": 300, "height": 44]],
                ["type": "XCUIElementTypeKeyboard", "rect": ["x": 0, "y": 540, "width": 390, "height": 304], "children": [
                    ["type": "XCUIElementTypeButton", "label": "Done", "rect": ["x": 300, "y": 780, "width": 80, "height": 44]],
                ]],
            ]
            return (200, ["value": ["type": "XCUIElementTypeApplication", "label": "Notes", "rect": ["x": 0, "y": 0, "width": 390, "height": 844], "children": .array(children)]])
        }
        wdaType.set("POST /wda/tap") { _ in
            typeStage.value = 1
            return (200, ["value": .null])
        }
        wdaType.set("POST /wda/keys") { _ in
            Task {
                try? await Task.sleep(nanoseconds: 150_000_000)
                typeStage.value = 2
            }
            return (200, ["value": .null])
        }

        let (coreType, _, _) = makeCore(wdaType) {
            $0.quickRead = { true }
            $0.sensitive.enabled = true
        }
        _ = await coreType.call("look", [:])
        let typeRes = await coreType.call("do", ["actions": [["tap": 1], ["type": "hi"]]])
        XCTAssertFalse(typeRes.isError, typeRes.text)
        XCTAssertTrue(typeRes.text.contains("Note = hi"), "readAfterType after [tap, type] must not treat step 1's screen change as the type result: \(typeRes.text)")
    }

    func testQuickReadHeavyAppSettleReusesSingleChangedTreeWithoutRedundantReread() async {
        let wda = FakeWDA()
        let page = LockedBox(0)
        let sourceCalls = LockedBox(0)
        let screenshotCalls = LockedBox(0)

        wda.set("GET /source") { _ in
            sourceCalls.update { $0 += 1 }
            try await Task.sleep(nanoseconds: 330_000_000)
            let title = page.value == 0 ? "FeedCard" : "DetailPage"
            let root: JSON = ["type": "XCUIElementTypeApplication", "label": "HeavyApp", "rect": ["x": 0, "y": 0, "width": 390, "height": 844],
                              "children": [["type": "XCUIElementTypeButton", "label": .string(title), "rect": ["x": 20, "y": 120, "width": 200, "height": 44]]]]
            return (200, ["value": root])
        }
        wda.set("GET /screenshot") { _ in
            screenshotCalls.update { $0 += 1 }
            try await Task.sleep(nanoseconds: 40_000_000)
            let png = Data("png-\(page.value)-\(screenshotCalls.value)".utf8)
            return (200, ["value": .string(png.base64EncodedString())])
        }
        wda.set("POST /wda/tap") { _ in
            page.value = 1
            return (200, ["value": .null])
        }

        let (core, _, _) = makeCore(wda) { $0.quickRead = { true } }
        let lookRes = await core.call("look", [:])
        XCTAssertFalse(lookRes.isError, lookRes.text)
        XCTAssertTrue(lookRes.text.contains("FeedCard"), lookRes.text)

        let sourcesBeforeTap = sourceCalls.value
        let shotsBeforeTap = screenshotCalls.value
        let t0 = ProcessInfo.processInfo.systemUptime
        let tapRes = await core.call("do", ["actions": [["tap": 1]]])
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - t0) * 1000

        XCTAssertFalse(tapRes.isError, tapRes.text)
        XCTAssertTrue(tapRes.text.contains("DetailPage"), tapRes.text)
        XCTAssertNotNil(tapRes.jpeg, tapRes.text)
        let postTapSources = sourceCalls.value - sourcesBeforeTap
        let postTapShots = screenshotCalls.value - shotsBeforeTap
        XCTAssertEqual(postTapSources, 1, "heavy-app settle must reuse its single changed tree instead of timing out sample 2 and re-reading (got \(postTapSources) source calls): \(tapRes.text)")
        XCTAssertEqual(postTapShots, 1, "heavy-app settle must keep its prepared screenshot instead of cancelling and recapturing (got \(postTapShots) screenshots)")
        XCTAssertLessThan(elapsedMs, 750, "heavy-app tap settle should finish in ~370-500 ms instead of 1.1+ s (took \(Int(elapsedMs)) ms)")
    }

    func testDirectTreeScreenSizeSkipsExtraSizeRoundTripAndOverlapsFastVoiceJPEGEncode() async {
        final class PipelinedDirectTransport: DirectAutomationTransport, @unchecked Sendable {
            let usesDynamicScreenSize = true
            let holdsARequest = false
            let treeFinishedAt = LockedBox<Double>(0)
            let directSizeCalls = LockedBox(0)
            let currentWidth = LockedBox<Double>(402)
            let treeDelayNs = LockedBox<UInt64>(140_000_000)

            func fetchDirectTree(timeout: Double) async throws -> DirectTreeResult {
                try await Task.sleep(nanoseconds: treeDelayNs.value)
                treeFinishedAt.value = ProcessInfo.processInfo.systemUptime
                let w = currentWidth.value
                let el = Element(type: "Button", label: "Send", value: nil, identifier: "Send",
                                 frame: Rect(x: 20, y: 120, width: 100, height: 44), depth: 1, node: 2, end: 2)
                return DirectTreeResult(
                    elements: [el],
                    foreground: Foreground(bundleID: "com.example.chat", name: "Chat"),
                    screenSize: ScreenSize(width: w, height: 874)
                )
            }

            func fetchDirectScreenshot(timeout: Double) async throws -> DirectScreenCapture {
                try await Task.sleep(nanoseconds: 10_000_000)
                return DirectScreenCapture(data: Data("raw-frame-\(Int(currentWidth.value))".utf8))
            }

            func fetchDirectScreenSize(timeout: Double) async throws -> ScreenSize {
                directSizeCalls.update { $0 += 1 }
                return ScreenSize(width: currentWidth.value, height: 874)
            }

            func fetchDirectLocked(timeout: Double) async throws -> Bool { false }

            func send(method: String, url: URL, body: Data?, timeout: Double) async throws -> (status: Int, body: Data) {
                if method == "POST", url.path == "/session" {
                    return (200, (["value": ["sessionId": "s-pipe"]] as JSON).data())
                }
                return (200, (["value": .null] as JSON).data())
            }
        }

        final class TimingJPEGHost: CoreHost, @unchecked Sendable {
            let state = LockedBox<RunnerState>(.automationReady(revision: 1))
            let encodes = LockedBox<[(width: Int, quality: Double, finishedAt: Double)]>([])

            func unlockForLocalTask(timeout: Double) async -> AutoUnlockOutcome { .skipped }
            func warmUp() {}
            func externalTaskReturning(session: String) async {}
            func externalTaskFinished(session: String) async {}
            func recognizeText(inPNG png: Data) async -> [RecognizedText]? { nil }
            func signingKey() throws -> RelayKey { FakeKey() }
            func accessHashes() -> [String] { ["abc123"] }
            func jpeg(fromPNG png: Data, width: Int, quality: Double) throws -> Data {
                let ts = ProcessInfo.processInfo.systemUptime
                encodes.update { $0.append((width, quality, ts)) }
                return Data("jpeg:\(width):\(quality)".utf8)
            }
            var currentRunner: RunnerState { state.value }
            func runnerState() -> RunnerState { state.value }
            func restartRunner() {}
            func screenshotWithoutRunner() async -> Data? { nil }
        }

        let transport = PipelinedDirectTransport()
        let host = TimingJPEGHost()
        let config = CoreConfig(approvalWait: 0, toolDeadline: 6, actionCap: 3, readTimeout: 2, busyWait: 0.2, treeFormat: "json", humanize: false)
        let core = PokiCore(config: config, host: host, transport: transport)

        // First look learns screen size (402x874) directly from DirectTreeResult without calling fetchDirectScreenSize.
        let first = await core.fastVoiceTool("look", arguments: #"{"light":false,"full":false,"picture":true}"#)
        XCTAssertFalse(first.isError, first.text)
        XCTAssertEqual(transport.directSizeCalls.value, 0, "DirectTreeResult.screenSize must eliminate extra GET /wda/screen round-trips")
        XCTAssertEqual(host.encodes.value.last?.width, 402)
        XCTAssertEqual(host.encodes.value.last?.quality, 0.5)

        // Second look (size already known): JPEG encoding must run concurrently on the screenshot lane
        // and finish BEFORE the slower accessibility tree completes, with only a single encode call.
        host.encodes.value = []
        let second = await core.fastVoiceTool("look", arguments: #"{"light":false,"full":false,"picture":true}"#)
        XCTAssertFalse(second.isError, second.text)
        XCTAssertEqual(transport.directSizeCalls.value, 0)
        XCTAssertEqual(host.encodes.value.count, 1, "Pre-encoded JPEG matching width must be reused without encoding twice")
        if let encoded = host.encodes.value.first {
            XCTAssertLessThan(encoded.finishedAt, transport.treeFinishedAt.value,
                              "JPEG encoding must overlap with tree traversal instead of running serially afterward")
        }

        // Third look after a dynamic screen width change (e.g. rotation/split): must re-encode at the new width
        // instead of serving the stale 402px pre-encoded image.
        transport.currentWidth.value = 320
        host.encodes.value = []
        let resized = await core.fastVoiceTool("look", arguments: #"{"light":false,"full":false,"picture":true}"#)
        XCTAssertFalse(resized.isError, resized.text)
        XCTAssertEqual(host.encodes.value.last?.width, 320)
        XCTAssertEqual(resized.jpeg, Data("jpeg:320:0.5".utf8))
    }
}
