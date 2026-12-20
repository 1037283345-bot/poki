import Foundation

// The actions of `do`, as WebDriverAgent requests. Gestures are named verbs with defaults: the model
// names a direction or a target, never a path.
//
//   {tap: n | [x, y]}                          {type: "text", ref?, clear?}
//   {key: "return" | "delete" | ...}           {swipe: dir | {direction, in?, distance?}}
//   {scroll_to: "text" | {text | ref, in?, direction?, max_swipes?}}
//   {long_press: n | [x, y] | {ref | x, y, ms?}}   {drag: {from, to, ms?} | [x1, y1, x2, y2]}
//   {adjust: {ref, value, from?}}              sets a slider: value 0 to 1, "40%", or a number with min and max
//   {pinch: {ref | x, y, scale}}               {button: "home" | "lock" | "volume_up" | "volume_down"}
//   {launch: "bundle" | {bundle, fresh?}}      {wait: ms}       {back: true}
//   {handoff: {kind, text}} hands a step to the owner on the phone (no input until Done, or {handoff: false})
//   {wait_until: "text" | {text, gone?, ms?} | {settled: true, ms?}}
//   {path: {goal, steps: [{tap: "text", intent?}, {type: "…", into?: "text"}, …]}} steps written ahead, by text
//   intent: "why" on any action is kept with the step a routine saves

/// Every action `do` sends and a routine replays. An action is the first of these keys it holds, in
/// this order: `perform` sends it as that and the approval check (`Computer.sensitive`) judges it as
/// that, so a new kind of action is not sent before both say what it does.
enum ActionKind: String, CaseIterable {
    case run, path, tap, type, back, handoff, key, swipe, scrollTo = "scroll_to", longPress = "long_press", drag, adjust, pinch, button, launch, waitUntil = "wait_until", wait

    init?(_ action: JSON) {
        guard let kind = Self.allCases.first(where: { action[$0.rawValue] != nil }) else { return nil }
        self = kind
    }

    /// It sends touches or keys to the app in front, so the screen may change.
    var movesScreen: Bool {
        switch self {
        case .tap, .type, .back, .key, .swipe, .scrollTo, .longPress, .drag, .adjust, .pinch: true
        case .run, .path, .handoff, .button, .launch, .waitUntil, .wait: false
        }
    }

    /// After it, the screen may not be the one read: it sends input, opens an app or Home, or runs a
    /// routine.
    func changesScreen(_ action: JSON) -> Bool {
        switch self {
        case .launch, .run, .path: true
        case .button: action["button"]?.text?.lowercased() == "home"
        default: movesScreen
        }
    }

    /// It may put a finger down and lift it on an element (`Computer.presses`): after an action that may
    /// have changed the screen in the same do, it is judged again on a read of the screen it lands on.
    func presses(_ action: JSON) -> Bool {
        switch self {
        case .tap, .back, .swipe, .scrollTo, .longPress, .drag, .adjust, .pinch: true
        case .type: action["ref"] != nil
        case .run, .path, .handoff, .key, .button, .launch, .waitUntil, .wait: false
        }
    }
}

extension Computer {
    static let keyText: [String: String] = ["return": "\n", "enter": "\n", "delete": "\u{8}", "backspace": "\u{8}", "tab": "\t", "space": " ", "escape": "\u{1b}"]
    static let buttons: [String: String] = ["volume_up": "volumeUp", "volume-up": "volumeUp", "volume_down": "volumeDown", "volume-down": "volumeDown"]

    /// A target given by its text outside a path (models send {tap: "General"}): the refusal names
    /// the form that takes text, so the next call is not another guess.
    static let textTarget = "a target here is a number from the latest read, [x, y], {ref} or {x, y}; to tap by text, send the step in a path, for example: {\"actions\":[{\"path\":{\"goal\":\"Open General settings\",\"steps\":[{\"tap\":\"General\"}]}}]}"

    /// The point to touch for a target. A numbered element is touched where a tap reaches it: its
    /// centre, or the nearest part of it that is on screen and not under a bar or another element.
    /// None: not_hittable, and nothing is sent.
    func point(_ spec: JSON?, fastVoiceDirect: Bool = false) throws -> (x: Double, y: Double) {
        guard let spec else { throw ActionFailure(message: "no target given", delivery: .notSent) }
        if let a = spec.array, a.count >= 2, let x = a[0].double, let y = a[1].double { return try onScreen((x, y)) }
        if case .object = spec {
            if let ref = spec["ref"]?.int { return try reachable(ref, fastVoiceDirect: fastVoiceDirect) }
            if let x = spec["x"]?.double, let y = spec["y"]?.double { return try onScreen((x, y)) }
            let byText = spec["label"]?.string != nil || spec["contains"]?.string != nil
            throw ActionFailure(message: byText ? Self.textTarget : "a target is a number, [x, y], {ref} or {x, y}", delivery: .notSent)
        }
        guard let ref = spec.int else {
            throw ActionFailure(message: spec.string != nil ? Self.textTarget : "a target is a number, [x, y], {ref} or {x, y}", delivery: .notSent)
        }
        return try reachable(ref, fastVoiceDirect: fastVoiceDirect)
    }

    func onScreen(_ p: (x: Double, y: Double)) throws -> (x: Double, y: Double) {
        if let size, p.x < 0 || p.y < 0 || p.x > size.width || p.y > size.height {
            let w = Int(size.width.rounded()), h = Int(size.height.rounded())
            throw ActionFailure(message: "not_hittable: [\(Int(p.x)), \(Int(p.y))] is off the screen (\(w)x\(h) points); nothing was sent. Valid logical points: x 0..\(w), y 0..\(h) (never 0..1000 normalized); prefer element number {tap: n}", delivery: .notSent)
        }
        return p
    }

    /// Only an element with no part on the screen is refused. One that looks covered in the tree is
    /// still touched (at a free point of it when there is one, else at its centre) and the answer
    /// says what lay over it: the tree's order is not what is drawn on top (a Select button over a
    /// photo grid came after the photos in the tree), and the model sees from the read whether the
    /// touch landed.
    func reachable(_ ref: Int, fastVoiceDirect: Bool = false) throws -> (x: Double, y: Double) {
        try reachable(ref, element: element(ref), layout: layout(fastVoiceDirect: fastVoiceDirect))
    }

    private func reachable(_ ref: Int, element e: Element, layout: Layout) throws -> (x: Double, y: Double) {
        if e.fromPicture || size == nil { return e.frame.centre }
        if layout.isOccludedByKeyboard(e) {
            throw ActionFailure(message: "not_hittable: element \(ref) \(e.type) \"\(e.text.prefix(40))\" is covered by the active keyboard; nothing was sent. Use {key: \"return\"} to submit, tap a keyboard key, or dismiss the keyboard first", delivery: .notSent)
        }
        guard let hit = layout.touchPoint(e) else {
            throw ActionFailure(message: "not_hittable: element \(ref) \(e.type) \"\(e.text.prefix(40))\": \(layout.unreachable(e)); nothing was sent. Bring it into view first ({scroll_to: {ref: \(ref)}}) or touch a point you can see on the screenshot", delivery: .notSent)
        }
        return hit.point
    }

    /// " at [x, y] (…)" when the point touched is not the element's centre, or something in the tree
    /// lies over it.
    /// A container the size of the screen (a toolbar wrapper, a sheet's full-screen close control)
    /// has no centre worth tapping; the answer says where the tap went (seen on the phone: taps on a
    /// 402 by 874 "toolbar" element in a shop app).
    /// Types that hold other elements and take no tap of their own.
    static let containers: Set<String> = ["Alert", "Sheet", "Window", "Other", "Group", "Table", "CollectionView", "ScrollView", "NavigationBar", "Toolbar", "TabBar", "Application", "Dialog", "Popover", "WebView", "List"]

    /// A tap on a container (an alert, a sheet, a toolbar) does nothing by itself: name the listed
    /// elements inside it, so the model taps one of those next.
    func container(_ spec: JSON?) -> String {
        guard let spec, let ref = spec.int ?? spec["ref"]?.int, let e = refs[ref], !e.fromPicture, Self.containers.contains(e.type) else { return "" }
        let inside = listed.filter { $0.ref != ref && e.contains($0.element) }
        guard !inside.isEmpty else { return "" }
        let names = inside.prefix(8).map { "\($0.ref) \"\($0.element.text.prefix(30))\"" }.joined(separator: ", ")
        return " (this element is a \(e.type), a container; the elements inside it are \(names)\(inside.count > 8 ? ", …" : ""); tap one of those)"
    }

    func fillsScreen(_ spec: JSON?, _ p: (x: Double, y: Double)) -> String {
        guard let spec, let ref = spec.int ?? spec["ref"]?.int, let e = refs[ref], let size else { return "" }
        guard e.frame.width * e.frame.height >= 0.8 * size.width * size.height else { return "" }
        return " (this element fills the screen, so the tap went to its centre at [\(Int(p.x.rounded())), \(Int(p.y.rounded()))], whatever is drawn there; tap a smaller element, or a point on the picture)"
    }

    func offCentre(_ spec: JSON?, _ p: (x: Double, y: Double), fastVoiceDirect: Bool = false) -> String {
        guard let spec, let ref = spec.int ?? spec["ref"]?.int, let e = refs[ref], !e.fromPicture, size != nil else { return "" }
        let activeLayout = layout(fastVoiceDirect: fastVoiceDirect)
        guard let hit = activeLayout.touchPoint(e) else { return "" }
        let aim = activeLayout.tapFrame(e)
        let c = aim.centre
        let moved = abs(c.x - p.x) >= 0.5 || abs(c.y - p.y) >= 0.5
        let at = " at [\(Int(p.x.rounded())), \(Int(p.y.rounded()))]"
        guard hit.free else { return "\(at) (\(hit.over ?? "something") lies over all of its visible part in the tree; touched anyway: see whether it took)" }
        guard moved else { return aim == e.frame ? "" : "\(at) (where the switch is drawn inside its frame)" }
        return hit.over.map { "\(at) (its centre is under \($0) in the tree)" } ?? "\(at) (its centre is off the screen, so the centre of its visible part was tapped)"
    }

    func element(_ ref: Int) throws -> Element {
        guard let e = refs[ref] else { throw ActionFailure(message: "no element \(ref) in the latest read", delivery: .notSent) }
        return e
    }

    /// Where a swipe goes: inside the element named, or the biggest list on screen, less the bars
    /// and anything drawn over it (a reply bar), so the finger lands on what scrolls.
    func area(_ ref: JSON?, _ screen: ScreenSize) throws -> Rect {
        let named = try ref.flatMap { r -> Element? in try (r.int ?? r["ref"]?.int).map(element) }
        return Layout(all: lastAll, screen: screen).swipeArea(named)
    }

    func swipePath(_ area: Rect, _ direction: String, _ distance: String = "long") throws -> (Double, Double, Double, Double) {
        let d: (Double, Double)
        switch direction {
        case "up": d = (0, -1)
        case "down": d = (0, 1)
        case "left": d = (-1, 0)
        case "right": d = (1, 0)
        default: throw ActionFailure(message: "swipe must be up, down, left or right", delivery: .notSent)
        }
        let half = (d.0 != 0 ? area.width : area.height) * (distance == "short" ? 0.2 : distance == "scroll" ? 0.36 : 0.35)
        var (cx, cy) = area.centre
        // A scroll's drag runs from 8 % to 80 % of the area, not around its centre: a finger put
        // down low grabs what sits at the bottom (gym: Safari's address capsule, and the drag up
        // from it opened the tab overview).
        if distance == "scroll" {
            let shift = (d.0 != 0 ? area.width : area.height) * 0.06
            cx += d.0 * shift
            cy += d.1 * shift
        }
        return (cx - d.0 * half, cy - d.1 * half, cx + d.0 * half, cy + d.1 * half)
    }

    /// One touch from a point to another: down, `hold` seconds still, moving at a steady speed for
    /// `seconds`, then `rest` seconds still before lifting (no rest = a flick that keeps a list
    /// moving; a rest = the list stops where the finger stopped). XCTest's own press-drag through
    /// WDA's pressAndDragWithVelocity; its time limit is the gesture's own and a slow answer is not
    /// taken as the runner being gone.
    /// Shaped after a person's drag when `humanize` is on (`Humanize.drag`: minimum-jerk movement, a
    /// slight arc, uneven sampling; a flick still lifts at speed, a resting drag still ends still), sent
    /// as W3C pointer actions; a runner without `/actions` gets the two-point press-drag.
    func gesture(_ path: (Double, Double, Double, Double), seconds: Double, hold: Double = 0, rest: Double = 0, until: Double) async throws {
        let distance = max(1, hypot(path.2 - path.0, path.3 - path.1))
        let velocity = distance / max(0.05, seconds)
        let expected = hold + distance / velocity + rest + (humanize.enabled ? 0.04 : 0)
        // The runner's answer needs the gesture's own time and a margin for XCTest's own wait after
        // it (gym: a 0.85 s drag given 1 s near the end of a scroll came back unconfirmed).
        let timeout = max(expected + 1.5, min(expected + 5, until - now() - 0.2))
        do {
            var shaped = humanize.enabled
            if shaped {
                let finger = humanize.drag(from: (path.0, path.1), to: (path.2, path.3), seconds: seconds, hold: hold, rest: rest)
                do {
                    _ = try await runner.input("/actions", Humanize.actions([finger]), timeout: timeout, countsAsMiss: false)
                } catch let e as RunnerError where e.code == "unknown command" || e.code == "unknown method" {
                    shaped = false
                }
            }
            if !shaped {
                _ = try await runner.input("/wda/pressAndDragWithVelocity", ["fromX": .number(path.0), "fromY": .number(path.1), "toX": .number(path.2), "toY": .number(path.3), "pressDuration": .number(hold), "holdDuration": .number(rest), "velocity": .number(velocity.rounded())], timeout: timeout, countsAsMiss: false)
            }
            swipeUnread = true
        } catch let e as RunnerError where e.code == "unknown command" || e.code == "unknown method" {
            // A runner older than pressAndDragWithVelocity.
            _ = try await runner.input("/wda/dragfromtoforduration", ["fromX": .number(path.0), "fromY": .number(path.1), "toX": .number(path.2), "toY": .number(path.3), "duration": .number(max(0.05, hold))], timeout: timeout, countsAsMiss: false)
            swipeUnread = true
        } catch let e as RunnerError where e.delivery == .unknown {
            // The runner may still carry it out: the screen is read before anything is swiped again.
            swipeUnread = true
            throw e
        }
    }

    /// A scroll's drag: the finger moves at a steady speed for `seconds`, then the last 12 points
    /// over `rest` seconds, and lifts. XCTest's press-drag ends with a hold that is a move to the same
    /// point, which synthesis can drop, and the list took the lift as a flick: a 482 pt drag moved
    /// the gym's list 762 pt on both paths (17 rows for 15 on screen, 2 passed unread each swipe).
    /// The slow tail is real motion, so the lift finds a finger that all but stopped. Sent as W3C
    /// pointer actions, which both WebDriverAgent and the in-process path take; a runner without
    /// them gets the press-drag.
    func scrollDrag(_ path: (Double, Double, Double, Double), seconds: Double, rest: Double, until: Double,
                    allowFlickFallback: Bool = true) async throws {
        let distance = max(1, hypot(path.2 - path.0, path.3 - path.1))
        // The slow tail with shaped input too: the shaped resting drag moved the gym's list 392-640 pt
        // per swipe where the slow tail moved a steady 442-471 (run 42435103942), and scroll_to's
        // overshoot check fired on the spread. Shaped input varies the tail's points by a point or
        // two and its times by up to 10 %, so no two swipes are alike.
        if allowFlickFallback, distance <= 24 {
            return try await gesture(path, seconds: seconds, rest: rest, until: until)
        }
        var path = path, seconds = seconds, rest = rest
        if humanize.enabled, allowFlickFallback {
            path = (path.0 + humanize.uniform(-2, 2), path.1 + humanize.uniform(-2, 2), path.2 + humanize.uniform(-2, 2), path.3 + humanize.uniform(-2, 2))
            seconds *= humanize.uniform(0.92, 1.08)
            rest *= humanize.uniform(0.92, 1.08)
        }
        let tail = min(12, distance / 2)
        let near = (x: path.2 - (path.2 - path.0) / distance * tail, y: path.3 - (path.3 - path.1) / distance * tail)
        let expected = seconds + rest
        let timeout = max(expected + 1.5, min(expected + 5, until - now() - 0.2))
        let finger: JSON = ["type": "pointer", "id": "f1", "parameters": ["pointerType": "touch"], "actions": [
            ["type": "pointerMove", "duration": 0, "x": .number(path.0.rounded()), "y": .number(path.1.rounded())],
            ["type": "pointerDown", "button": 0],
            ["type": "pointerMove", "duration": .number((seconds * 1000).rounded()), "x": .number(near.x.rounded()), "y": .number(near.y.rounded())],
            ["type": "pointerMove", "duration": .number((rest * 1000).rounded()), "x": .number(path.2.rounded()), "y": .number(path.3.rounded())],
            ["type": "pointerUp", "button": 0],
        ]]
        do {
            _ = try await runner.input("/actions", ["actions": [finger]], timeout: timeout, countsAsMiss: false)
            swipeUnread = true
        } catch let e as RunnerError where allowFlickFallback && (e.code == "unknown command" || e.code == "unknown method") {
            try await gesture(path, seconds: seconds, rest: rest, until: until)
        } catch let e as RunnerError where e.delivery == .unknown {
            swipeUnread = true
            throw e
        }
    }

    /// A bare host typed into Safari's address field: the Go key did not navigate on it in the gym
    /// (3 of 3; the suggestions stayed), while the same with a scheme loaded the page in 2 s.
    func safariAddressNote(_ target: Element?, _ text: String) -> String {
        guard lastForeground?.bundleID == "com.apple.mobilesafari", let target, ["TextField", "SearchField"].contains(target.type) else { return "" }
        let t = text.trimmingCharacters(in: .whitespaces)
        guard !t.contains("://"), !t.contains(" "), t.contains("."), !t.hasSuffix(".") else { return "" }
        return "; a bare host in Safari's address field: the Go key did not open it in tests, so type it with its scheme (\"https://\(t)\") before the key"
    }

    /// Prevents taps from landing inside the device's real Dynamic Island Live Activity cutout
    /// while leaving top-left/top-right controls (e.g. Edit, Back, +, Save) and controls below the
    /// safe area completely tappable. When a control partially overlaps the cutout, clamps the tap
    /// point and humanize scatter bounds into its safe visible region instead of refusing.
    func avoidDynamicIsland(_ p: (x: Double, y: Double), within frame: Rect? = nil) throws -> (point: (x: Double, y: Double), frame: Rect?) {
        guard let screen = size, let cutout = dynamicIslandCutout else { return (p, frame) }
        let safeMargin = 2.0
        let paddedCutout = Rect(
            x: max(0, cutout.x - safeMargin),
            y: 0,
            width: min(screen.width, cutout.maxX + safeMargin) - max(0, cutout.x - safeMargin),
            height: min(screen.height, cutout.maxY + safeMargin)
        )
        let screenRect = Rect(x: 0, y: 0, width: screen.width, height: screen.height)
        if let frame {
            let visible = frame.intersection(screenRect)
            if !visible.intersects(paddedCutout) {
                return (p, frame)
            }
            // Collect safe sub-rects of this element outside the Dynamic Island cutout.
            let candidates: [Rect] = [
                // Below the top safe-area cutout (most common for top navigation bars / headers)
                Rect(
                    x: visible.x,
                    y: max(visible.y, paddedCutout.maxY),
                    width: visible.width,
                    height: max(0, visible.maxY - max(visible.y, paddedCutout.maxY))
                ),
                // Left of the Dynamic Island pill (e.g. Back / Edit)
                Rect(
                    x: visible.x,
                    y: visible.y,
                    width: max(0, min(visible.maxX, paddedCutout.x) - visible.x),
                    height: visible.height
                ),
                // Right of the Dynamic Island pill (e.g. + / Save)
                Rect(
                    x: max(visible.x, paddedCutout.maxX),
                    y: visible.y,
                    width: max(0, visible.maxX - max(visible.x, paddedCutout.maxX)),
                    height: visible.height
                ),
            ].filter { $0.width >= 4 && $0.height >= 4 }

            if !cutout.contains(p) {
                // Target point is already safely outside the Dynamic Island; clamp scatter bounds
                // so Humanize never drifts into the Live Activity pill.
                if let enclosing = candidates.first(where: { $0.contains(p) }) {
                    return (p, enclosing)
                }
                return (p, Rect(x: p.x, y: p.y, width: 0, height: 0))
            }
            if let best = candidates.max(by: { lhs, rhs in lhs.area < rhs.area }) {
                return (best.centre, best)
            }
            throw ActionFailure(
                message: "not_hittable: target falls inside the Dynamic Island safe-area cutout \(cutout.described); nothing was sent to avoid opening Poki's Live Activity. Tap a control outside the Dynamic Island",
                delivery: .notSent
            )
        }
        if cutout.contains(p) {
            throw ActionFailure(
                message: "not_hittable: [\(Int(p.x.rounded())), \(Int(p.y.rounded()))] falls inside the Dynamic Island safe-area cutout \(cutout.described); nothing was sent to avoid opening Poki's Live Activity. Tap a control outside the Dynamic Island",
                delivery: .notSent
            )
        }
        return (p, nil)
    }

    /// A tap at `p`, shaped after a person's when `humanize` is on (`Humanize.tap`: a press of 50-140 ms,
    /// a point or two of scatter kept inside `frame`'s middle, a drift before the lift); a runner
    /// without `/actions` gets WDA's tap.
    /// `fastTap` is used only by Fast Voice `stream_continue` same-screen bursts to avoid the extra
    /// humanized dwell while leaving standard mode untouched.
    func tap(_ p: (x: Double, y: Double), within frame: Rect? = nil, skipStillWait: Bool = false, fastTap: Bool = false) async throws {
        if !skipStillWait {
            await holdUntilStill()
        }
        if fastTap || !humanize.enabled {
            _ = try await runner.input("/wda/tap", ["x": .number(p.x), "y": .number(p.y)], timeout: 3)
            return
        }
        try await touch([humanize.tap(at: p, within: frame)], timeout: 3) { [self] in
            _ = try await runner.input("/wda/tap", ["x": .number(p.x), "y": .number(p.y)], timeout: 3)
        }
    }

    /// A finger held at `p` for `seconds` (shaped as `Humanize.longPress` when on; the hold is exact).
    func longPress(_ p: (x: Double, y: Double), seconds: Double, within frame: Rect? = nil) async throws {
        await holdUntilStill()
        guard humanize.enabled else {
            _ = try await runner.input("/wda/touchAndHold", ["x": .number(p.x), "y": .number(p.y), "duration": .number(seconds)], timeout: 3 + seconds)
            return
        }
        try await touch([humanize.longPress(at: p, seconds: seconds, within: frame)], timeout: 3 + seconds) { [self] in
            _ = try await runner.input("/wda/touchAndHold", ["x": .number(p.x), "y": .number(p.y), "duration": .number(seconds)], timeout: 3 + seconds)
        }
    }

    /// Fingers as W3C pointer actions; a runner that has no `/actions` gets `legacy` instead.
    func touch(_ fingers: [[Humanize.Sample]], timeout: Double, legacy: () async throws -> Void) async throws {
        do {
            _ = try await runner.input("/actions", Humanize.actions(fingers), timeout: timeout)
        } catch let e as RunnerError where e.code == "unknown command" || e.code == "unknown method" {
            try await legacy()
        }
    }

    /// The frame of the element a target names, for the tap's scatter to stay inside; nil for a point.
    func frame(of spec: JSON?) -> Rect? {
        guard let spec, let ref = spec.int ?? spec["ref"]?.int else { return nil }
        return refs[ref]?.frame
    }

    /// Returns the action's kind (for the settle pause) and what it did.
    func perform(_ action: JSON, until: Double, backTarget: BackTarget? = nil, skipStillWait: Bool = false, fastVoiceDirect: Bool = false, typingOrigin: TypingOrigin? = nil, onSkillReplayed: (@Sendable (String) -> Void)? = nil) async throws -> (String, String) {
        guard let kind = ActionKind(action) else { throw ActionFailure(message: "unknown action \(action.serialized())", delivery: .notSent) }
        let spec = action[kind.rawValue] ?? .null
        switch kind {
        case .run:
            runEndedOnARead = false
            let text = try await runSkill(spec, until: until, onCompleted: onSkillReplayed)
            // A run whose end check found its texts has read the screen it ends on: no pause before the read.
            return (runEndedOnARead ? "run_read" : "run", text)
        case .path:
            runEndedOnARead = false
            let text = try await runPath(spec, until: until)
            return (runEndedOnARead ? "run_read" : "run", text)
        case .tap:
            let rawPoint = try point(spec, fastVoiceDirect: fastVoiceDirect)
            let safe = try avoidDynamicIsland(rawPoint, within: frame(of: spec))
            try await tap(safe.point, within: safe.frame, skipStillWait: skipStillWait, fastTap: skipStillWait)
            return ("tap", "tap \(describe(action))\(offCentre(spec, safe.point, fastVoiceDirect: fastVoiceDirect))\(fillsScreen(spec, safe.point))\(container(spec))")
        case .type:
            lastTypeTree = nil
            guard let text = spec.text else { throw ActionFailure(message: "type takes the text to type", delivery: .notSent) }
            let via = action["via"]?.string == "paste" ? "pasted" : "typed"
            guard via == "pasted" || text.count <= 2000 else {
                throw ActionFailure(message: "at most 2000 characters at a time", delivery: .notSent)
            }
            let clear = action["clear"]?.bool ?? false
            let refNumber = action["ref"]?.int
            let target: Element? = try refNumber.map { try typingOrigin?.refs[$0] ?? element($0) }
            var clearedFromValue: String?
            if let ref = action["ref"], refNumber == nil || typingOrigin?.tapped != refNumber {
                let base: (x: Double, y: Double)
                if let typingOrigin, let refNumber, let target {
                    base = try reachable(refNumber, element: target, layout: typingOrigin.layout)
                } else {
                    base = try point(ref, fastVoiceDirect: fastVoiceDirect)
                }
                let safe: (point: (x: Double, y: Double), frame: Rect?)
                if clear, let target {
                    if !(target.value ?? "").isEmpty, let button = clearButton(for: target, in: lastAll) {
                        clearedFromValue = target.value
                        safe = try avoidDynamicIsland(button.frame.centre, within: button.frame)
                    } else {
                        safe = try avoidDynamicIsland(trailingTapPoint(for: target, fallback: base))
                    }
                } else {
                    safe = try avoidDynamicIsland(base, within: target?.frame ?? frame(of: ref))
                }
                try await Runner.$afterInput.withValue(nil) {
                    try await tap(safe.point, within: safe.frame, skipStillWait: fastVoiceDirect, fastTap: fastVoiceDirect)
                }
            }
            if fastVoiceDirect, via == "typed", !clear {
                try await sendFastVoiceKeys(text)
                return ("type", "type (typed)")
            }
            // Keys go to the focused field; a tap takes a moment to focus one (seen on the phone:
            // text typed right after the tap went nowhere). Wait for a field to be focused, up to
            // 2 s, then type anyway and say when none was.
            let focusWait = min(2, max(0.2, until - now() - 1))
            var focused = await waitForFocus(seconds: focusWait, target: target)
            if !focused, clearedFromValue != nil, let ref = action["ref"] {
                try await Runner.$afterInput.withValue(nil) {
                    let base = try point(ref, fastVoiceDirect: fastVoiceDirect)
                    let safe = try avoidDynamicIsland(base, within: frame(of: ref))
                    try await tap(safe.point, within: safe.frame)
                }
                focused = await waitForFocus(seconds: min(1, max(0.2, until - now() - 1)), target: target)
            }
            // The note stands only when the text did not read back: the keyboard of a search
            // field in a navigation bar came after the wait, and the text had landed (gym, Settings).
            func focusNote(_ landed: Bool) -> String { focused || landed ? "" : "; no field was focused when the text went (no keyboard came up in \(Int((focusWait * 1000).rounded())) ms), so it may have gone nowhere" }
            let hidden = describe(action).hasSuffix("(hidden)")
            var note = ""
            if via == "pasted" {
                note = try await paste(text, clear: clear, until: until, target: target, clearedFrom: clearedFromValue)
            } else {
                note = try await type(text, clear: clear, hidden: hidden, target: target, clearedFrom: clearedFromValue, until: until, fastVoiceDirect: fastVoiceDirect)
            }
            if fastVoiceDirect { return ("type", "type (\(via))") }
            // What the field holds now, so the model sees at once whether the text arrived whole.
            let reads = await fieldValue(target: target, holding: text, timeout: min(1.5, max(0.3, until - now() - 0.2)), recordTree: true)
            let readBack = reads.map { hidden ? "; the field now holds \($0.count) characters" : "; the field now reads \"\($0.count > 200 ? String($0.prefix(190)) + "…" : $0)\"" }
                ?? "; the field could not be read back (no focused field answered in time), so check the elements or the picture"
            if let ref = action["ref"]?.int { typedInto = (ref, text) }
            typedText = hidden ? nil : text
            return ("type", "\(describe(action)) (\(via))\(readBack)\(focusNote(reads.map { $0.contains(text) } ?? false))\(note)\(safariAddressNote(target, text))")
        case .back:
            return ("back", try await back(to: backTarget ?? currentBackTarget, until: until))
        case .handoff:
            if case .bool(false) = spec {
                guard let current = handoff.apply(.takeBack).takenBack else { return ("handoff", "handoff: nothing is handed to the owner") }
                return ("handoff", "handoff: taken back (\(current.kind): \"\(current.text.prefix(60))\"); inputs are sent again")
            }
            let kind = (spec["kind"]?.string ?? "other").lowercased()
            let kinds = ["passcode", "password", "verification", "payment", "other"]
            guard kinds.contains(kind) else { throw ActionFailure(message: "handoff kind is one of \(kinds.joined(separator: ", "))", delivery: .notSent) }
            guard let text = spec.text ?? spec["text"]?.text, !text.isEmpty else { throw ActionFailure(message: "handoff takes {kind, text}: what the owner must do themselves on the phone; or false to take the step back", delivery: .notSent) }
            let trimmed = String(text.prefix(300))
            handoff.apply(.request(id: UUID().uuidString, kind: kind, text: trimmed, app: lastForeground?.describe, now: Date()))
            return ("handoff", "handed to the owner (\(kind)): \"\(trimmed.prefix(80))\", shown on the phone with a Done button. Keep calling look every few seconds, or {wait_until: {handoff_done: true, ms: 10000}}; no input is sent until the owner taps Done or you send {handoff: false}; status shows handoff: waiting|done")
        case .key:
            guard let key = spec.text else { throw ActionFailure(message: "key takes a key name: return, delete, tab, space, escape or one character", delivery: .notSent) }
            let k = key.lowercased()
            guard let text = Self.keyText[k] ?? (key.count == 1 ? key : nil) else {
                throw ActionFailure(message: "key \(key) has no equivalent; use return, delete, tab, space, escape or one character", delivery: .notSent)
            }
            // Return as the keyboard's own key when one is up: the "\n" key event left Safari's
            // address bar with its suggestions on one gym run (the keyboard's Go key submits).
            if !fastVoiceDirect, text == "\n",
               let go = await keyboardReturnKey(timeout: min(1, max(0.3, until - now() - 1))) {
                try await tap(go.frame.centre, within: go.frame)
                return ("key", "key \(key): tapped the keyboard's \"\(go.text)\" key at [\(Int(go.frame.centre.x)), \(Int(go.frame.centre.y))]")
            }
            _ = try await runner.input("/wda/keys", ["value": [.string(text)]], timeout: 3)
            return ("key", "key \(key)\(!fastVoiceDirect && text == "\n" ? " (sent as a key event; no keyboard key was listed to tap)" : "")")
        case .swipe:
            let direction = spec.string ?? spec["direction"]?.string ?? ""
            let screen = try await screenSize(until: until)
            let distance = spec["distance"]?.string ?? "long"
            let target = spec["in"] ?? action["in"]
            if let ref = target?.int ?? target?["ref"]?.int, let wheel = refs[ref], wheel.type == "PickerWheel" {
                guard direction == "up" || direction == "down" else {
                    throw ActionFailure(message: "Swipe a picker wheel up or down.", delivery: .notSent)
                }
                return ("swipe", try await moveWheel(wheel, steps: direction == "up" ? 1 : -1, until: until))
            }
            let path = try swipePath(try area(target, screen), direction, distance)
            if distance == "scroll" {
                try await scrollDrag(path, seconds: 0.4, rest: 0.25, until: until, allowFlickFallback: false)
            } else {
                try await gesture(path, seconds: 0.25, until: until)
            }
            return ("swipe", "swipe \(direction) from [\(Int(path.0)), \(Int(path.1))] to [\(Int(path.2)), \(Int(path.3))]")
        case .scrollTo:
            return ("scroll_to", "scroll_to \(spec.serialized()): \(try await scrollTo(spec, until: until))")
        case .longPress:
            let rawPoint = try point(spec)
            let safe = try avoidDynamicIsland(rawPoint, within: frame(of: spec))
            let ms = min(5000, max(100, spec["ms"]?.double ?? action["ms"]?.double ?? 600))
            try await longPress(safe.point, seconds: ms / 1000, within: safe.frame)
            return ("long_press", "long_press \(spec.serialized()) \(Int(ms)) ms")
        case .drag:
            if spec["to_pane"] != nil {
                try await crossPaneDrag(spec, from: point(spec["from"]), until: until)
                return ("drag", "drag to the \(spec["to_pane"]?.string ?? "other") pane; look there to confirm what was dropped")
            }
            let from: (x: Double, y: Double), to: (x: Double, y: Double)
            if let a = spec.array, a.count == 4, let v = Optional(a.compactMap(\.double)), v.count == 4 {
                from = (v[0], v[1]); to = (v[2], v[3])
            } else {
                from = try point(spec["from"]); to = try point(spec["to"])
            }
            let ms = min(3000, max(100, spec["ms"]?.double ?? 400))
            let hold = min(3000, max(0, spec["hold_ms"]?.double ?? 0))
            let path = (from.x, from.y, to.x, to.y)
            if spec["_counted_scroll"]?.bool == true {
                try await scrollDrag(path, seconds: ms / 1000, rest: 0.4, until: until, allowFlickFallback: false)
            } else {
                try await gesture(path, seconds: ms / 1000, hold: hold / 1000, rest: 0.15, until: until)
            }
            return ("drag", "drag from [\(Int(from.x)), \(Int(from.y))] to [\(Int(to.x)), \(Int(to.y))] in \(Int(ms)) ms\(hold > 0 ? " after holding \(Int(hold)) ms" : "")")
        case .adjust:
            return ("adjust", try await adjust(spec, until: until))
        case .pinch:
            let p = try point(spec)
            let screen = try await screenSize(until: until)
            let scale = min(4, max(0.25, spec["scale"]?.double ?? action["scale"]?.double ?? 2))
            let start = min(screen.width, screen.height) * (scale > 1 ? 0.12 : 0.3)
            let a = start / 2, b = start * scale / 2
            // Two fingers either side of the point, each a drag of its own (shaped as a person's when
            // humanize is on), in 500 ms.
            _ = try await runner.input("/actions", Humanize.actions(humanize.pinch(at: (p.x.rounded(), p.y.rounded()), from: a, to: b, seconds: 0.5)), timeout: 4)
            return ("pinch", "pinch \(spec.serialized()) x\(scale)")
        case .button:
            guard let name = spec.text else { throw ActionFailure(message: "button takes home, lock, volume_up or volume_down", delivery: .notSent) }
            let n = name.lowercased()
            switch n {
            // WDA waits for SpringBoard after a button (about 3 s on the simulator): these get the time a
            // gesture gets, and a slow answer is not taken as a sign that the runner is gone.
            case "lock", "power": _ = try await runner.input("/wda/lock", [:], timeout: 8, countsAsMiss: false)
            // WDA serves the Home button only outside a session ("Unhandled endpoint" inside one).
            case "home":
                _ = try await runner.input("/wda/homescreen", [:], timeout: 8, countsAsMiss: false, inSession: false)
                skillStepApp = nil
            default:
                guard let wda = Self.buttons[n] else { throw ActionFailure(message: "button \(name) has no equivalent; use home, lock, volume_up or volume_down", delivery: .notSent) }
                _ = try await runner.input("/wda/pressButton", ["name": .string(wda)], timeout: 8, countsAsMiss: false)
            }
            return ("button", "button \(name)")
        case .launch:
            guard let bundle = spec.string ?? spec["bundle"]?.string, !bundle.isEmpty else { throw ActionFailure(message: "launch takes a bundle id or an app's name", delivery: .notSent) }
            // A name the host could not turn into a bundle id: nothing is sent for it.
            if config.appNames(), !bundle.contains(".") || bundle.contains(" ") {
                throw ActionFailure(message: "launch \(bundle): no app named \"\(bundle)\" is known on this phone. Give its bundle id, or go home ({button: \"home\"}), swipe down to search, type its name and tap it", delivery: .notSent)
            }
            let fresh = spec["fresh"]?.bool ?? false
            // A fresh launch ends the app first, so a page it was left on cannot answer for it, and
            // starts it through XCTest's launch. Otherwise the app is activated: brought to the front
            // as it is, or started if it is not running. XCTest's launch always ends a running app
            // and starts it again, with a handshake that takes several seconds on the phone.
            var note = ""
            if fresh {
                // Ending a running app through XCTest can take over 4 s on the simulator (seen in
                // CI: a fresh launch gave up at the terminate and Settings never came). A slow end
                // is not a miss, and the launch goes anyway: it queues behind the end and runs
                // after it, within the launch's own time.
                do { _ = try await runner.call("POST", "/wda/apps/terminate", ["bundleId": .string(bundle)], timeout: 6, countsAsMiss: false) }
                catch let e as RunnerError where e.delivery == .notSent {}
                catch let e as RunnerError { note = "; ending the app first did not answer in time (\(e.message)); the launch was sent anyway" }
                // In-process a launch answers once the app is in front, 9 s for a cold Photos (gym finding 39).
                do { _ = try await runner.input("/wda/apps/launch", ["bundleId": .string(bundle)], timeout: max(3, min(10, until - now() - 0.3))) }
                catch let e as RunnerError where e.delivery == .notSent { throw Self.launchRefused(bundle, e) }
            } else {
                do { _ = try await runner.input("/wda/apps/activate", ["bundleId": .string(bundle)], timeout: max(3, min(10, until - now() - 0.3))) }
                catch let e as RunnerError where e.delivery == .notSent { throw Self.launchRefused(bundle, e) }
            }
            skillStepApp = nil
            return ("launch", "launch \(bundle)\(fresh ? " (fresh)" : "")\(note)")
        case .waitUntil:
            return ("wait_until", try await waitUntil(spec, until: until))
        case .wait:
            guard let ms = spec.double, ms.isFinite, ms >= 0 else {
                throw ActionFailure(message: "wait takes nonnegative milliseconds", delivery: .notSent)
            }
            let seconds = min(ms / 1000, 3, max(0, until - now()))
            await sleep(seconds: seconds)
            return ("wait", "wait \(Int(seconds * 1000)) ms")
        }
    }

    /// A refused launch in one line: the system's error dump (FBSOpenApplication, several hundred
    /// characters) says little more than that the app is not there (gym: Notes on a CI simulator).
    static func launchRefused(_ bundle: String, _ e: RunnerError) -> ActionFailure {
        let m = e.message
        if m.contains("is unknown to FrontBoard") || m.contains("not installed") || m.contains("could not be found") || m.contains("NotFound") {
            return ActionFailure(message: "launch \(bundle): no app with that bundle id is installed on this device", delivery: .notSent)
        }
        guard m.count > 220 else { return ActionFailure(message: m, delivery: .notSent) }
        let quoted = m.range(of: #""[^"]{12,160}""#, options: .regularExpression).map { String(m[$0]) }
        return ActionFailure(message: "launch \(bundle) was refused by the runner: \(quoted ?? String(m.prefix(200)) + "…")", delivery: .notSent)
    }

    /// Labels of an input field's built-in clear button in the languages iOS ships most.
    static let clearButtonLabels: Set<String> = [
        "clear text", "clear", "清除文本", "清除文字", "清除", "清空",
        "テキストを消去", "消去", "クリア", "텍스트 지우기", "지우기",
        "effacer le texte", "effacer", "text löschen", "löschen",
        "borrar texto", "borrar", "cancella testo", "cancella",
        "limpar texto", "limpar", "очистить текст", "очистить",
    ]

    /// The clear button embedded inside `field`, when the tree lists one.
    func clearButton(for field: Element, in elements: [Element]) -> Element? {
        elements.first { e in
            guard !e.fromPicture, e.enabled, e.type == "Button",
                  e.frame.width >= 2, e.frame.height >= 2,
                  e.frame.width < field.frame.width else { return false }
            guard field.contains(e) || field.frame.contains(e.frame.centre) else { return false }
            let candidates = [e.label, e.identifier, e.text]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            return candidates.contains { Self.clearButtonLabels.contains($0) }
        }
    }

    /// A tap near the trailing edge of `field` so iOS puts the caret at the end of existing text
    /// rather than in the middle.
    func trailingTapPoint(for field: Element, fallback: (x: Double, y: Double)) -> (x: Double, y: Double) {
        let visible = size.map { field.frame.intersection(Rect(x: 0, y: 0, width: $0.width, height: $0.height)) } ?? field.frame
        guard visible.width >= 6, visible.height >= 2 else { return fallback }
        let inset = min(10, max(2, visible.width * 0.08))
        let y = (field.type == "TextView" && visible.height > 56)
            ? (visible.maxY - min(14, visible.height * 0.15))
            : visible.centre.y
        let candidate = (x: visible.maxX - inset, y: y)
        guard size != nil else { return candidate }
        let covering = layout.covers(field).map(\.frame)
        if !covering.contains(where: { $0.contains(candidate) }) { return candidate }
        return fallback
    }

    /// A fresh tree read identifies the target; a bounded focused-element read can disambiguate
    /// placeholder values omitted from the tree. A missing or different field cannot confirm a clear.
    func isConfirmedCleared(_ field: Element, previous: String?, until: Double) async -> Bool {
        guard let value = field.value, !value.isEmpty else { return true }
        if value == field.label, previous != value { return true }
        guard let previous else { return false }
        let deadline = min(until - 1.2, now() + 1.5)
        switch await readField(until: deadline, matching: field.frame) {
        case .empty: return true
        case .text(let held, let id):
            guard held == value, held != previous else { return false }
            return await placeholder(ofField: id, until: deadline) == .text(held)
        case .unreadable: return false
        }
    }

    /// Clears `field` before new text is written: prefers an embedded clear button, else sends
    /// backspaces first and verifies emptiness before typing or pasting. If characters remain
    /// (caret was not at the end), taps the field's trailing edge once and removes the remainder.
    /// Throws `ActionFailure` whenever emptiness or placeholder restoration cannot be confirmed,
    /// so new text is never concatenated onto uncleared text. Never uses WDA's element clear
    /// (which retries indefinitely on placeholder fields like Safari's address bar).
    func clearField(_ field: Element, elements: [Element], hidden: Bool, final: Bool, until: Double) async throws {
        var currentField = field
        var currentElements = elements
        var currentValue = field.value ?? ""
        guard !currentValue.isEmpty else { return }
        let previous = currentValue

        // 1. Prefer the field's own clear button when listed.
        if let btn = clearButton(for: currentField, in: currentElements) {
            try await Runner.$afterInput.withValue(final ? Runner.afterInput : nil) {
                try await tap(btn.frame.centre, within: btn.frame)
            }
            let after = await fieldSnapshot(target: currentField, timeout: min(1, max(0.3, until - now() - 1.2)))
            if after.came, let field = after.field, await isConfirmedCleared(field, previous: previous, until: until) {
                if !after.keyboard, !final, let nextField = after.field {
                    try await Runner.$afterInput.withValue(nil) {
                        try await tap(nextField.frame.centre, within: nextField.frame)
                    }
                }
                return
            }
            guard after.came, let nextField = after.field else {
                throw ActionFailure(message: "clear failed: the field could not be read back after tapping its clear button to confirm it is empty, so nothing new was written", delivery: .sent)
            }
            currentField = nextField
            currentElements = after.elements
            currentValue = nextField.value ?? ""
            guard !currentValue.isEmpty else { return }
        }

        // 2. Send backspaces first and confirm the field is empty before typing or pasting.
        let firstCount = min(400, currentValue.count)
        guard firstCount > 0 else { return }
        try await sendKeys(deletes: firstCount, text: "", until: until, final: final)
        let afterFirst = await fieldSnapshot(target: currentField, timeout: min(1, max(0.3, until - now() - 1.2)))
        if afterFirst.came, let field = afterFirst.field, await isConfirmedCleared(field, previous: previous, until: until) {
            return
        }
        guard afterFirst.came, let fieldAfterFirst = afterFirst.field else {
            throw ActionFailure(message: "clear failed: the field could not be read back after \(firstCount) deletes to confirm it is empty, so nothing new was written", delivery: .sent)
        }
        let remaining = fieldAfterFirst.value ?? ""

        // 3. Something remained (caret was in the middle or at the start): bound to one recovery
        //    pass within the action deadline, without sending the target text.
        guard until - now() >= 1.4 else {
            throw ActionFailure(message: "clear failed: the field still held \(hidden ? "\(remaining.count) characters" : "\"\(remaining.prefix(60))\"") after \(firstCount) deletes and no time remained to retry, so nothing new was written", delivery: .sent)
        }
        if let btn = clearButton(for: fieldAfterFirst, in: afterFirst.elements) {
            try await Runner.$afterInput.withValue(final ? Runner.afterInput : nil) {
                try await tap(btn.frame.centre, within: btn.frame)
            }
            let afterBtn = await fieldSnapshot(target: fieldAfterFirst, timeout: min(1, max(0.3, until - now() - 1.2)))
            if afterBtn.came, let field = afterBtn.field, await isConfirmedCleared(field, previous: previous, until: until) {
                if !afterBtn.keyboard, !final, let nextField = afterBtn.field {
                    try await Runner.$afterInput.withValue(nil) {
                        try await tap(nextField.frame.centre, within: nextField.frame)
                    }
                }
                return
            }
            guard afterBtn.came, afterBtn.field != nil else {
                throw ActionFailure(message: "clear failed: the field could not be read back after tapping its clear button to confirm it is empty, so nothing new was written", delivery: .sent)
            }
        }
        let trailing = trailingTapPoint(for: fieldAfterFirst, fallback: fieldAfterFirst.frame.centre)
        try await Runner.$afterInput.withValue(nil) {
            try await tap(trailing, within: nil)
        }
        let secondCount = min(400, remaining.count)
        try await sendKeys(deletes: secondCount, text: "", until: until, final: final)
        let afterSecond = await fieldSnapshot(target: fieldAfterFirst, timeout: min(1, max(0.3, until - now() - 1.2)))
        if afterSecond.came, let field = afterSecond.field, await isConfirmedCleared(field, previous: previous, until: until) {
            return
        }
        guard afterSecond.came, let fieldAfterSecond = afterSecond.field else {
            throw ActionFailure(message: "clear failed: the field could not be read back after retry deletes to confirm it is empty, so nothing new was written", delivery: .sent)
        }
        let still = fieldAfterSecond.value ?? ""
        throw ActionFailure(message: "clear failed: the field still held \(hidden ? "\(still.count) characters" : "\"\(still.prefix(60))\"") after clearing, so nothing new was written", delivery: .sent)
    }

    private func sendFastVoiceKeys(_ text: String) async throws {
        guard !text.isEmpty else { return }
        let keys = text.map { JSON.string(String($0)) }
        _ = try await runner.input("/wda/keys", ["value": .array(keys)], timeout: 3 + 0.06 * Double(keys.count))
    }

    /// Clears the field first when `clear` is true (preferring a clear button or verified deletes
    /// from the trailing end so right-side residue never survives), then sends `text` once.
    @discardableResult
    func type(_ text: String, clear: Bool, hidden: Bool = false, target: Element? = nil, clearedFrom: String? = nil, until: Double = .infinity, fastVoiceDirect: Bool = false) async throws -> String {
        guard text.count <= 2000 else { throw ActionFailure(message: "at most 2000 characters at a time", delivery: .notSent) }
        // The keys queue behind whatever the runner is still serving: the focus reads this side gave
        // up on while the keyboard came up (the CI simulator's runner stood still for seconds at the
        // keyboard's first use, and the keys sent behind those reads were "unknown"). A busy runner
        // is waited for within the action's time, less what the keys need (gym: a wait of 3 s gave
        // up with 7 s of the action left, on a read of this side's own from the look before, and
        // cost the model a round trip); when it is not through, nothing is typed, so the text can
        // be sent again safely.
        let keysNeed = 1.2 + 0.06 * Double(text.count)
        if runner.busyWith != nil, await !runner.waitUntilFree(timeout: max(0.3, until - now() - keysNeed)), let busy = runner.busyWith {
            throw ActionFailure(message: "nothing was typed: the runner is still finishing an earlier \(busy). Send the type again (with ref, so the field is tapped again) once it is through.", delivery: .notSent)
        }
        // The keys need their time; sent with less, they may land after the action's time is up
        // and be reported unknown (CI simulator: the text arrived, the answer said unknown).
        guard until - now() >= 1.2 else {
            throw ActionFailure(message: "nothing was typed: the action's time ran out while the runner was busy (\(Int(((until - now()) * 1000).rounded())) ms left, the keys need more). Send the type again.", delivery: .notSent)
        }
        if clear {
            let snap = await fieldSnapshot(target: target, timeout: 1.5)
            guard snap.came, let field = snap.field else {
                let why = snap.came ? "no target field was found in the accessibility tree" : "the screen could not be read back to confirm the field"
                throw ActionFailure(message: "clear failed: \(why), so nothing new was written", delivery: clearedFrom != nil ? .sent : .notSent)
            }
            if await !isConfirmedCleared(field, previous: clearedFrom, until: until) {
                try await clearField(field, elements: snap.elements, hidden: hidden, final: text.isEmpty, until: until)
            }
        }
        if !text.isEmpty {
            if fastVoiceDirect {
                try await sendFastVoiceKeys(text)
            } else {
                try await sendKeys(deletes: 0, text: text, until: until)
            }
        }
        return ""
    }

    /// The deletes, then the text: in one call at the keyboard's fixed pace when `humanize` is off or
    /// the action has no time for more; else in word-sized bursts at an uneven pace with pauses
    /// between them (`Humanize.typing`), each burst one `/wda/keys` call with its `frequency`
    /// (characters a second; WDA's default is 60, the in-process table's 120). The bursts are at most
    /// `maxBursts` calls, and each call's own cost on the runner counts: a loaded WebDriverAgent
    /// answers each key call only once the app is idle (CI simulator: "Wi-Fi 你好" in bursts ran past
    /// a 9 s action half-typed, where one call took 7.9 s). When the bursts so far show the rest
    /// would not fit, the rest goes in one call at the fixed pace.
    func sendKeys(deletes: Int, text: String, until: Double, final: Bool = true) async throws {
        let backspaces = Array(repeating: "\u{8}", count: deletes)
        let plan = (humanize.enabled && !text.isEmpty) ? Humanize.merged(humanize.typing(text), into: Self.maxBursts) : []
        func dispatchKeys(_ body: JSON, timeout: Double, final: Bool) async throws {
            try await Runner.$afterInput.withValue(final ? Runner.afterInput : nil) {
                do {
                    _ = try await runner.input("/wda/keys", body, timeout: timeout)
                } catch let error as RunnerError where hasLocalWorkspace && error.delivery == .notSent && error.message.contains("nothing lands late") {
                    // LocalRunner can still be draining a focus read after the keyboard appeared.
                    // Only its explicit not-sent response permits another dispatch.
                    try Task.checkCancellation()
                    let remaining = min(1.5, until - now() - timeout)
                    guard remaining > 0.2 else { throw error }
                    await sleep(seconds: remaining)
                    try Task.checkCancellation()
                    _ = try await runner.input("/wda/keys", body, timeout: timeout)
                }
            }
        }
        func oneCall(_ keys: [String], final: Bool = true) async throws {
            guard !keys.isEmpty else { return }
            try await dispatchKeys(["value": .array(keys.map(JSON.string))], timeout: 3 + 0.06 * Double(keys.count), final: final)
        }
        // Bursts only with room for the plan, a guessed cost per call and the read after.
        let budget = until - now() - 0.8
        if plan.isEmpty || Humanize.seconds(of: plan) + Self.burstCallCost * Double(plan.count) + 0.06 * Double(deletes) > budget {
            try await oneCall(backspaces + text.map(String.init), final: final)
            return
        }
        if deletes > 0 {
            try await oneCall(backspaces, final: false)
        }
        var overhead = Self.burstCallCost
        for (i, burst) in plan.enumerated() {
            let rest = Array(plan[i...])
            // The calls so far say what a call costs on this runner; the rest in one call when the
            // bursts left would not fit.
            if i > 0, Humanize.seconds(of: rest) + overhead * Double(rest.count) > until - now() - 0.8 {
                try await oneCall(rest.flatMap { $0.text.map(String.init) }, final: final)
                return
            }
            if burst.gapBefore > 0 { await sleep(seconds: burst.gapBefore) }
            let keys: [JSON] = burst.text.map { .string(String($0)) }
            let body: JSON = ["value": .array(keys), "frequency": .number(Double(burst.frequency))]
            let sent = now()
            try await dispatchKeys(body, timeout: 3 + Double(burst.text.count) / Double(burst.frequency), final: final && i == plan.count - 1)
            let took = now() - sent - Double(burst.text.count) / Double(max(1, burst.frequency))
            overhead = i == 0 ? max(0, took) : max(overhead, took)
        }
    }

    /// At most this many key calls for one text when it goes in bursts.
    static let maxBursts = 4
    /// The guessed cost of one key call beyond its keys, before any has been measured.
    static let burstCallCost = 0.35

    static let fieldTypes: Set<String> = ["TextField", "SecureTextField", "SearchField", "TextView"]

    /// Labels of the keyboard's return key in the languages iOS ships most.
    static let returnKeyLabels: Set<String> = ["return", "go", "search", "done", "send", "next", "join", "continue", "route", "enter", "换行", "前往", "搜索", "完成", "发送", "下一个", "加入", "繼續", "換行", "前往", "搜尋", "完成", "傳送", "改行", "開く", "検索", "完了", "送信", "次へ", "실행", "검색", "완료", "다음"]

    func keyboardReturnKey(timeout: Double) async -> Element? {
        guard let all = try? await runner.tree(timeout: timeout, format: config.treeFormat).elements else { return nil }
        let screen = size ?? ScreenSize(
            width: max(390, all.map(\.frame.maxX).max() ?? 390),
            height: max(844, all.map(\.frame.maxY).max() ?? 844)
        )
        let layout = Layout(all: all, screen: screen)
        guard layout.hasActiveKeyboard else { return nil }
        let screenRect = Rect(x: 0, y: 0, width: screen.width, height: screen.height)
        return all.last { e in
            e.type == "Button"
                && layout.isKeyboardElement(e)
                && Self.returnKeyLabels.contains(e.text.lowercased())
                && e.frame.width >= 2
                && e.frame.intersection(screenRect).height >= 2
        }
    }

    /// Whether a field took the focus (the keyboard is up), waiting up to `seconds` (a tree read
    /// every 150 ms). Focus is read from the tree, never asked of the runner: WDA's focus query
    /// (GET /element/active) is an XCTest query that hung the CI simulator's runner for 19 s on
    /// the keyboard's first-use intro, and everything queued behind it with it; a tree read is
    /// sessionless and bounded by the accessibility deadline.
    func waitForFocus(seconds: Double, target: Element?) async -> Bool {
        let deadline = now() + seconds
        var pollWait = config.quickRead() ? 0.025 : 0.15
        while true {
            let seen = await fieldSnapshot(target: target, timeout: max(0.5, min(1.5, deadline - now() + 0.5)))
            if seen.keyboard { return true }
            if now() >= deadline || (!seen.came && runner.busyWith != nil) { return false }
            await sleep(seconds: min(pollWait, max(0, deadline - now())))
            pollWait = min(0.15, pollWait * 1.6)
        }
    }

    /// The field the text goes to, from one tree read: the field under or around the tapped target,
    /// else the field holding `holding`, else the only field on screen. `keyboard`: the keyboard is
    /// up; `came`: the tree was read.
    func fieldOnScreen(target: Element?, holding: String? = nil, timeout: Double, recordTree: Bool = false) async -> (field: Element?, keyboard: Bool, came: Bool) {
        let snap = await fieldSnapshot(target: target, holding: holding, timeout: timeout, recordTree: recordTree)
        return (snap.field, snap.keyboard, snap.came)
    }

    func fieldSnapshot(target: Element?, holding: String? = nil, timeout: Double, recordTree: Bool = false) async -> (field: Element?, elements: [Element], keyboard: Bool, came: Bool) {
        let seen: (elements: [Element], foreground: Foreground, screenSize: ScreenSize?)
        do { seen = try await runner.tree(timeout: timeout, format: config.treeFormat) }
        catch { return (nil, [], false, false) }
        if recordTree { lastTypeTree = (seen.elements, seen.foreground, now()) }
        let all = seen.elements
        let screen = size ?? ScreenSize(
            width: max(390, all.map(\.frame.maxX).max() ?? 390),
            height: max(844, all.map(\.frame.maxY).max() ?? 844)
        )
        let keyboard = all.contains { $0.type == "Keyboard" } || Layout(all: all, screen: screen).hasActiveKeyboard
        let fields = all.filter { Self.fieldTypes.contains($0.type) }
        var field: Element?
        if let target {
            field = fields.first { $0.frame.contains(target.frame.centre) || target.frame.contains($0.frame.centre) }
        }
        if field == nil, let holding, !holding.isEmpty { field = fields.first { ($0.value ?? "").contains(holding) } }
        if field == nil, fields.count == 1 { field = fields[0] }
        return (field, all, keyboard, true)
    }

    /// The return target from one tree. Without a button, back uses the left-edge gesture.
    struct BackTarget {
        let button: Element?
        let sheet: Element?

        init(in all: [Element]) {
            button = all.lazy.filter { e in
                e.type == "Button" && e.frame.x < 70 && e.frame.y < 130 && e.frame.y + e.frame.height > 20 && e.frame.width < 180 && e.frame.height < 70 && !e.fromPicture
            }.min { ($0.frame.y, $0.frame.x) < ($1.frame.y, $1.frame.x) }
            sheet = all.first { $0.type == "Sheet" && !$0.fromPicture }
        }
    }

    /// `{back: true}`: the navigation bar's back button when the last read listed one (a button in
    /// the top left corner), else an edge swipe from the left, which most apps take as back. The
    /// answer says which, and the model sees the result in the read. No app-specific rule.
    func back(to target: BackTarget, until: Double) async throws -> String {
        let screen = try await screenSize(until: until)
        // A sheet (a first-run "What's New", a share sheet) takes neither a back button nor the edge
        // swipe: the answer says so and names its buttons (gym: Photos' sheet, back "sent" and
        // nothing changed).
        var sheetNote = ""
        if let sheet = target.sheet {
            let buttons = listed.filter { $0.element.type == "Button" && sheet.contains($0.element) }.prefix(4).map { "\($0.ref) \"\($0.element.text.prefix(30))\"" }.joined(separator: ", ")
            sheetNote = "; a sheet is up\(buttons.isEmpty ? "" : " (its buttons: \(buttons))"): back does not dismiss sheets, tap one of its buttons or drag it down"
        }
        if let button = target.button {
            let p = button.frame.centre
            try await tap(p, within: button.frame)
            return "back: tapped the top-left button \(button.text.isEmpty ? "" : "\"\(button.text)\" ")at [\(Int(p.x)), \(Int(p.y))]\(sheetNote)"
        }
        let y = screen.height / 2
        try await gesture((2, y, screen.width * 0.6, y), seconds: 0.3, until: until)
        return "back: no back button was listed in the top left, so an edge swipe from the left was sent (what most apps take as back)\(sheetNote)"
    }

    /// What the focused field holds, as far as a retry decision needs it.
    enum FieldReading: Equatable {
        /// Nothing in it: the runner answered null or an empty string.
        case empty
        /// What the runner read back, raw, and the field's id. The real runner answers an empty field
        /// with its placeholder, so this may be a placeholder; `placeholder(ofField:until:)` tells.
        case text(String, id: String)
        case unreadable
    }

    enum Placeholder: Equatable {
        case text(String)
        case absent
        case unreadable
    }

    /// Each read gets what is left of `until`, up to 3 s.
    func readField(until: Double, matching frame: Rect? = nil) async -> FieldReading {
        func timeout() -> Double { min(3, until - now() - 0.2) }
        guard timeout() > 0.2,
              let active = try? await runner.call("GET", "/element/active", timeout: timeout(), countsAsMiss: false),
              let id = active["ELEMENT"]?.string ?? active["element-6066-11e4-a52e-4f735466cecf"]?.string else { return .unreadable }
        if let frame {
            guard timeout() > 0.2, !frame.isEmpty,
                  let rect = try? await runner.call("GET", "/element/\(id)/rect", timeout: timeout(), countsAsMiss: false),
                  [("x", frame.x), ("y", frame.y), ("width", frame.width), ("height", frame.height)]
                      .allSatisfy({ key, expected in rect[key]?.double.map { abs($0 - expected) <= 2 } ?? false }) else { return .unreadable }
        }
        guard timeout() > 0.2,
              let value = try? await runner.call("GET", "/element/\(id)/attribute/value", timeout: timeout(), countsAsMiss: false) else { return .unreadable }
        if case .null = value { return .empty }
        guard let text = value.string else { return .unreadable }
        return text.isEmpty ? .empty : .text(text, id: id)
    }

    func placeholder(ofField id: String, until: Double) async -> Placeholder {
        let timeout = min(3, until - now() - 0.2)
        guard timeout > 0.2, let value = try? await runner.call("GET", "/element/\(id)/attribute/placeholderValue", timeout: timeout, countsAsMiss: false) else { return .unreadable }
        if case .null = value { return .absent }
        return value.string.map(Placeholder.text) ?? .unreadable
    }

    /// What the field holds now (its value from the tree), or nil when no field is found or read.
    func fieldValue(target: Element?, holding: String? = nil, timeout: Double, recordTree: Bool = false) async -> String? {
        let seen = await fieldOnScreen(target: target, holding: holding, timeout: timeout, recordTree: recordTree)
        guard let field = seen.field else { return nil }
        return field.value ?? ""
    }

    /// Words of the edit menu's Paste item in the languages iOS ships most.
    static let pasteWords = ["paste", "粘贴", "貼上", "貼り付け", "ペースト", "붙여넣기", "coller", "einfügen", "pegar", "incolla", "colar", "вставить"]

    /// The backup to typing (`via: "paste"`): the text goes through the clipboard and the field's edit
    /// menu. The owner's clipboard is read first and put back afterwards, whatever happens; if it
    /// cannot be read, nothing is pasted (it would be lost). The clipboard is checked to hold the
    /// text before Paste is tapped, and the owner's is put back only once the field shows the text:
    /// iOS asks the owner "Allow Paste?" for an app's first paste from the runner, and putting the
    /// owner's clipboard back before they answer pastes that instead (seen on the phone: the owner's
    /// own text went into a shop's search box). Returns a note for the answer.
    @discardableResult
    func paste(_ text: String, clear: Bool, until: Double, target: Element? = nil, clearedFrom: String? = nil) async throws -> String {
        let saved: JSON
        do { saved = try await runner.call("POST", "/wda/getPasteboard", ["contentType": "plaintext"], timeout: 2, countsAsMiss: false) }
        catch { throw ActionFailure(message: "the clipboard could not be read, so it was not used (the owner's clipboard would be lost); type the text instead", delivery: .notSent) }
        let snap = await fieldSnapshot(target: target, timeout: 1.5)
        guard snap.came, let field = snap.field else {
            if clear {
                let why = snap.came ? "no target field was found in the accessibility tree" : "the screen could not be read back to confirm the field"
                throw ActionFailure(message: "clear failed: \(why), so nothing new was written", delivery: clearedFrom != nil ? .sent : .notSent)
            }
            throw ActionFailure(message: "no field to paste into is listed (tap the field first, or name it with ref)", delivery: .notSent)
        }
        let screen = try await screenSize(until: until)
        func pastePoint(_ element: Element, delivery: Delivery = .notSent) throws -> (x: Double, y: Double) {
            guard let hit = Layout(all: [element], screen: screen).touchPoint(element) else {
                throw ActionFailure(message: "not_hittable: the paste target is off the screen", delivery: delivery)
            }
            return hit.point
        }
        // Resolve the field before clearing it: an off-screen target must not lose its old text.
        let holdPoint = try pastePoint(field)
        func pasteValue(in elements: [Element]) -> String? {
            let fields = elements.filter { !$0.fromPicture && $0.type == field.type }
            if let id = field.identifier, !id.isEmpty {
                let identified = fields.filter { $0.identifier == id }
                if identified.count == 1, let match = identified.first { return match.value }
            }
            let nearby = fields.filter {
                $0.label == field.label && ($0.frame.contains(field.frame.centre) || field.frame.contains($0.frame.centre))
            }
            guard nearby.count == 1, let match = nearby.first else { return nil }
            return match.value
        }
        var restored = false
        func restore() async {
            guard !restored else { return }
            restored = true
            _ = try? await runner.call("POST", "/wda/setPasteboard", ["content": .string(saved.string ?? ""), "contentType": "plaintext"], timeout: 2, countsAsMiss: false)
        }
        do {
            if clear, await !isConfirmedCleared(field, previous: clearedFrom, until: until) {
                try await clearField(field, elements: snap.elements, hidden: false, final: false, until: until)
            }
            _ = try await runner.call("POST", "/wda/setPasteboard", ["content": .string(Data(text.utf8).base64EncodedString()), "contentType": "plaintext"], timeout: 2, countsAsMiss: false)
            let holds = (try? await runner.call("POST", "/wda/getPasteboard", ["contentType": "plaintext"], timeout: 2, countsAsMiss: false))?.string
                .flatMap { Data(base64Encoded: $0, options: .ignoreUnknownCharacters) }.map { String(decoding: $0, as: UTF8.self) }
            guard holds == text else {
                await restore()
                throw ActionFailure(message: "the clipboard could not be set to the text (the runner's write did not take), so nothing was pasted; type the text instead", delivery: .notSent)
            }
            try await Runner.$afterInput.withValue(nil) {
                try await longPress(holdPoint, seconds: 0.7, within: field.frame)
            }
            var item: Element?
            var beforeTap: String?
            var appBeforeTap: String?
            let menuBy = min(until - 0.3, now() + 2)
            while item == nil, now() < menuBy {
                await sleep(seconds: 0.2)
                if let seen = try? await runner.tree(timeout: max(0.3, min(1.2, menuBy - now())), format: config.treeFormat) {
                    item = seen.elements.first { e in Self.pasteWords.contains { e.text.lowercased() == $0 } }
                    if item != nil {
                        beforeTap = pasteValue(in: seen.elements)
                        appBeforeTap = seen.foreground.bundleID
                    }
                }
            }
            guard let item else {
                await restore()
                throw ActionFailure(message: "the field's menu showed no Paste item; the text was not pasted (a long press was sent)", delivery: .sent)
            }
            try await Runner.$afterInput.withValue(nil) {
                try await tap(try pastePoint(item, delivery: .sent), within: item.frame)
            }
            // Attribution needs a readable value before and after the tap. When a driver reports
            // the placeholder as the field value and the pasted text matches it, leave the
            // source unrecorded because the reads cannot establish a change.
            let landedBy = min(until - 0.3, now() + 2.5)
            if let beforeTap, !text.isEmpty {
                while !Task.isCancelled, now() < landedBy {
                    await sleep(seconds: 0.25)
                    guard !Task.isCancelled,
                          let seen = try? await runner.tree(timeout: 0.8, format: config.treeFormat),
                          appBeforeTap == nil || seen.foreground.bundleID == appBeforeTap,
                          let value = pasteValue(in: seen.elements) else { break }
                    if value != beforeTap, value.contains(text) {
                        if now() <= landedBy { await runner.confirmInput() }
                        await restore()
                        return ""
                    }
                }
            }
            // iOS may be asking the owner to allow the paste: the owner's clipboard goes back once
            // the text is in the field, or after 45 s, from a task of its own.
            Task { [self] in
                let giveUp = now() + 45
                while now() < giveUp {
                    await sleep(seconds: 1)
                    if await fieldValue(target: target, holding: text, timeout: 1)?.contains(text) == true { break }
                }
                await restore()
            }
            return "; the field did not show the text within \(Int(((now() - (landedBy - 2.5)) * 1000).rounded())) ms: iOS may be asking the owner to allow the paste (the owner's clipboard is put back once the text lands, or after 45 s)"
        } catch {
            await restore()
            throw error
        }
    }

    /// Swipes until the target is fully on screen and not under a bar, with a tree read after each
    /// swipe. The finger stops before lifting, so the list does not coast past the target. Stops at
    /// the end of the list, at max_swipes, or when the action time runs out.
    func scrollTo(_ spec: JSON, until: Double) async throws -> String {
        scrollFound = nil
        scrollObservation = nil
        let screen = try await screenSize(until: until)
        let wantedElement: Element? = try spec["ref"]?.int.map(element)
        let wantedKey = wantedElement?.key
        let wantedText = spec.string ?? spec["text"]?.string ?? wantedElement.flatMap { $0.text.isEmpty ? nil : $0.text }
        guard wantedKey != nil || wantedText != nil else { throw ActionFailure(message: "scroll_to takes text or ref", delivery: .notSent) }
        let qualifiers: [String] = (spec["with"]?.array?.compactMap(\.string) ?? spec["with"]?.string.map { [$0] } ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let region = try area(spec["in"], screen)
        let fingerGoes = ["down": "up", "up": "down", "right": "left", "left": "right"][spec["direction"]?.string ?? "down"] ?? "up"
        let max = min(15, spec["max_swipes"]?.int ?? 12)
        func hit(_ all: [Element]) -> Element? {
            let layout = Layout(all: all, screen: screen)
            return all.first { e in
                guard wantedKey.map({ e.key == $0 }) ?? (!e.text.isEmpty && e.text.lowercased().contains(wantedText!.lowercased())) else { return false }
                if !qualifiers.isEmpty {
                    let context = SkillTarget.rowContext(of: e, in: all)
                    guard qualifiers.allSatisfy({ context.localizedCaseInsensitiveContains($0) }) else { return false }
                }
                let f = e.frame
                guard f.x >= 0, f.y >= 0, f.maxX <= screen.width, f.maxY <= screen.height else { return false }
                let c = f.centre
                return !layout.covers(e).contains { $0.frame.contains(c) }
            }
        }
        let wanted = wantedText.map { "\"\($0.prefix(40))\"" } ?? "element \(spec["ref"]!.int!)"
        // One read after each swipe: a swipe without a read can carry the target past the screen,
        // and an element search on the runner is a full snapshot too (seen in the gym: no faster
        // than the read). The gesture itself is most of a swipe's time, so the action has 12 s;
        // when under 1.6 s is left the scroll stops where it is and says so, so the model calls it
        // again rather than being told that something unknown may have happened.
        // A swipe is never sent on top of one no read has shown: when the last swipe (of this call
        // or an earlier one) went out and the read after it never came, the next step is that read,
        // not another swipe. Each swipe moves 70 % of the area, so the reads overlap and a target
        // cannot pass between them however slow the runner is (seen in the gym: row 250 of 300
        // scrolled past unread over seven calls whose reads all came late, then "not found").
        var all = lastAll, swipes = 0, last: String?, still = 0, waited = false
        var lastSwipeAt: Double?, lastSeen: (elements: [Element], foreground: Foreground)?, lastSeenAt: Double?
        // After a swipe whose read shares nothing with the read before (the list moved more than a
        // screen), the next swipe is a short one back, so nothing is passed unread.
        var corrective = false, corrected = false, overshoots = 0
        // How far the list moved on each swipe, from the elements the two reads share (the in-process
        // path moved a screen on a 72 % drag where WebDriverAgent moved 72 %: the figure tells which).
        var moved: [String] = []
        func overshot() -> String {
            let per = moved.isEmpty ? "" : " (the list moved \(moved.joined(separator: ", ")) pt on the swipes)"
            return overshoots == 0 ? per : " (the list moved more than a screen after \(overshoots) swipe\(overshoots == 1 ? "" : "s"), so a short drag back followed each)" + per
        }
        // An alert over the list takes the drags (gym: "the list stopped moving" under a permission
        // prompt): the answer names it.
        func alertNote() -> String { alertOnScreen().map { "; an alert is over the list (\($0)): answer it first" } ?? "" }
        func found(_ e: Element) -> String {
            scrollFound = e
            if let seen = lastSeen {
                lastAll = seen.elements
                lastForeground = seen.foreground
                if let seenAt = lastSeenAt { lastTreeAt = seenAt }
            }
            if swipes > 0, let inputAt = lastSwipeAt, let seen = lastSeen, let seenAt = lastSeenAt {
                scrollObservation = ScrollTargetObservation(inputAt: inputAt, elements: seen.elements, foreground: seen.foreground, targetTreeAt: seenAt, target: e, swipes: swipes)
            }
            return "\(swipes) swipes, found at \(e.frame.described) (its number is in the list below)\(overshot())"
        }
        func notYet(_ why: String) -> String { "\(swipes) swipes, \(wanted) not seen yet; \(why): call scroll_to again to go on from here\(overshot())\(alertNote())" }
        // A swipe sent while the runner is still serving the read after the last one would only
        // queue behind it and time out, and the whole scroll would come back unknown (seen in
        // the gym on 300 rows): the runner is waited for, and a swipe the runner did not confirm
        // ends the scroll with its progress, never with an unknown.
        // The wait and the read after a swipe get the scroll's time (reads take 1-4 s on a loaded
        // simulator; one swipe per call with 7 s unused was seen in the gym), ending early only
        // when the time is near.
        func runnerFree(margin: Double) async -> Bool {
            guard runner.busyWith != nil else { return true }
            waited = true
            return await runner.waitUntilFree(timeout: Swift.max(0.3, until - now() - margin))
        }
        while true {
            if swipeUnread {
                guard until - now() > 0.9 else { return notYet("the action's time ran out before the last swipe was read (\(Int(Self.scrollCap)) s); it is read first next time") }
                guard await runnerFree(margin: 0.9) else { return notYet("the runner is still finishing the read after the last swipe") }
                let treeBudget = Swift.max(0.3, Swift.min(config.readTimeout, until - now() - 0.5))
                if config.quickRead(), let inputAt = lastSwipeAt {
                    prepareCapture(generation: actionGeneration, expectedApp: lastForeground?.bundleID, earliestAllowedAt: inputAt, timeout: treeBudget)
                }
                guard let seen = try? await runner.tree(timeout: treeBudget, format: config.treeFormat, appAfterSource: true) else {
                    cancelPreparedCapture()
                    return notYet("the read after the last swipe did not come; nothing is swiped again until it has")
                }
                lastSeen = (seen.elements, seen.foreground)
                lastSeenAt = now()
                lastAll = seen.elements
                lastForeground = seen.foreground
                lastTreeAt = lastSeenAt
                swipeUnread = false
                if let what = swipeChangedTheScreen(from: all, to: seen.elements, in: region, now: seen.foreground) {
                    all = seen.elements
                    return "\(swipes) swipes, \(wanted) not found: the last swipe changed the screen (\(what)): the list is gone, so the scroll stopped; what is on screen now is listed below"
                }
                corrective = !corrected && scrolledPastAScreen(from: all, to: seen.elements, in: region)
                if corrective { overshoots += 1 }
                moved.append(listMovement(from: all, to: seen.elements, in: region, fingerGoes: fingerGoes).map { String(Int($0.rounded())) } ?? (corrective ? "a screen or more" : "?"))
                let signature = seen.elements.map { "\($0.key)@\(Int($0.frame.y))" }.joined(separator: ";")
                if signature == last, !waited {
                    // The end is declared only when two swipes in a row, each sent to a free runner and
                    // read after, left the list as it was. A swipe that went right after a wait for a
                    // busy runner may not have moved the list (the app's main loop was serving the
                    // snapshot; seen in the gym: a false end at row 180 of 300), so it does not count.
                    still += 1
                    if still >= 2 { return "\(swipes) swipes, \(wanted) not found: the list stopped moving (its end, or the text is not in it)\(alertNote())" }
                } else {
                    still = 0
                }
                last = signature
                waited = false
                all = seen.elements
                continue
            }
            if let e = hit(all) { return found(e) }
            guard swipes < max else { return notYet("that is \(max) swipes (max_swipes takes up to 15)") }
            // A drag (0.7 s) needs its confirmation (1.5 s more) and a read after it.
            guard until - now() > 2.8 else { return notYet("the action's time ran out before the list was through (\(Int(Self.scrollCap)) s)") }
            guard await runnerFree(margin: 2.8) else { return notYet("the runner is still finishing the read after the last swipe") }
            // A resting drag of 72 % of the area, not a flick: a flick's momentum carried the gym's
            // list 26 rows past a 15-row screen (the 70 % held for the finger, not the list), and
            // the tree read while a list decelerates waits for it to stop. The drag ends with the
            // finger held still, so the list stops where it is, and two reads overlap by two rows
            // or more (60 % took 6 calls and 64 s for 250 rows in the gym; 84 % left one row of
            // overlap, under the navigation bar, and the drag back fired on every call: 8 calls).
            let path = corrective ? try swipePath(region, ["up": "down", "down": "up", "left": "right", "right": "left"][fingerGoes] ?? "down", "short") : try swipePath(region, fingerGoes, "scroll")
            cancelPreparedCapture()
            do {
                try await scrollDrag(path, seconds: 0.4, rest: 0.25, until: until - 0.8)
            } catch let e as RunnerError where e.delivery == .unknown {
                return notYet("the runner did not confirm the last swipe in time (\(e.message)), so it may still land")
            }
            lastSwipeAt = now()
            swipes += 1
            corrected = corrective
            await sleep(seconds: 0.1)
        }
    }

    /// Whether a read after a swipe shares nothing with the read before within the scroll area: the
    /// list moved more than a screen, and what was between may have been passed.
    func scrolledPastAScreen(from before: [Element], to after: [Element], in region: Rect) -> Bool {
        // Every element whose frame meets the region counts, a row half under the navigation bar
        // too (the gym's 84 % drag left only that row shared, and a check on centres missed it).
        func inside(_ es: [Element]) -> Set<String> {
            Set(es.filter { e in
                let f = e.frame
                return f.x < region.maxX && f.maxX > region.x && f.y < region.maxY && f.maxY > region.y && !e.text.isEmpty && !Self.containers.contains(e.type)
            }.map(\.key))
        }
        // What stood still between the reads (a title, a status line, a scroll bar inside the area) is
        // chrome, not the list: without this the gym's "Gym: list" and "state: ready" lines made every
        // read share something, and a swipe that passed a whole screen counted as an overlap.
        let fixed = Self.fixedBetween(before, after)
        let a = inside(before).subtracting(fixed), b = inside(after).subtracting(fixed)
        return a.count >= 4 && b.count >= 4 && a.isDisjoint(with: b)
    }

    /// The keys of the elements both reads list at the same place.
    static func fixedBetween(_ before: [Element], _ after: [Element]) -> Set<String> {
        let was = Dictionary(before.map { ($0.key, $0.frame) }, uniquingKeysWith: { a, _ in a })
        return Set(after.filter { e in was[e.key].map { abs($0.y - e.frame.y) < 2 && abs($0.x - e.frame.x) < 2 } ?? false }.map(\.key))
    }

    /// How far the list moved between two reads, in points along the swipe's axis, positive in the
    /// direction the finger went (the content follows the finger): the median shift of the elements
    /// both reads list inside the region. nil when they share none.
    func listMovement(from before: [Element], to after: [Element], in region: Rect, fingerGoes: String) -> Double? {
        func meets(_ f: Rect) -> Bool { f.x < region.maxX && f.maxX > region.x && f.y < region.maxY && f.maxY > region.y }
        let horizontal = fingerGoes == "left" || fingerGoes == "right"
        func positions(_ es: [Element]) -> [String: Double] {
            var out: [String: Double] = [:], twice = Set<String>()
            for e in es where meets(e.frame) && !e.text.isEmpty && !Self.containers.contains(e.type) {
                if out[e.key] != nil { twice.insert(e.key) }
                out[e.key] = horizontal ? e.frame.x : e.frame.y
            }
            for k in twice { out[k] = nil }
            return out
        }
        let a = positions(before), b = positions(after)
        let shifts = a.compactMap { k, y in b[k].map { y - $0 } }
        guard !shifts.isEmpty else { return nil }
        let sign: Double = fingerGoes == "up" || fingerGoes == "left" ? 1 : -1
        // What moved tells the distance; what stood still is chrome (a title, a status line). All
        // still and the same elements: the list did not move. All still and others came or went: it
        // moved more than the reads share.
        let moving = shifts.filter { abs($0) >= 2 }.sorted()
        if !moving.isEmpty { return sign * moving[moving.count / 2] }
        return Set(a.keys) == Set(b.keys) ? 0 : nil
    }

    /// A swipe that did something other than scroll (gym: a drag that started on Safari's address
    /// capsule opened the tab overview, and four more swipes "stopped moving" on it): the app in
    /// front changed, or everything around the list (the bars, the chrome) is gone and replaced.
    func swipeChangedTheScreen(from before: [Element], to after: [Element], in region: Rect, now: Foreground?) -> String? {
        if let was = lastForeground?.bundleID, let is_ = now?.bundleID, was != is_ { return "\(now?.describe ?? is_) is in front now" }
        func named(_ es: [Element]) -> [Element] { es.filter { !$0.text.isEmpty && !Self.containers.contains($0.type) } }
        func meets(_ f: Rect) -> Bool { f.x < region.maxX && f.maxX > region.x && f.y < region.maxY && f.maxY > region.y }
        // What stood around the list (the bars, the chrome) is all gone, and nothing in the list's
        // area stayed either: a scroll keeps the chrome and overlaps its reads.
        let chrome = Set(named(before).filter { !meets($0.frame) }.map(\.key))
        let inside = Set(named(before).filter { meets($0.frame) }.map(\.key))
        let afterKeys = Set(named(after).map(\.key))
        guard chrome.count >= 2, inside.count >= 2, afterKeys.count >= 3, chrome.isDisjoint(with: afterKeys), inside.isDisjoint(with: afterKeys) else { return nil }
        return "it shows " + named(after).prefix(3).map { "\($0.type) \"\($0.text.prefix(30))\"" }.joined(separator: ", ")
    }

    /// The time one scroll_to may take: more than an action, since it reports where it got to.
    static let scrollCap: Double = 12

    /// Reads the tree every quarter second until the text is there (or gone), or the screen holds still
    /// for two reads in a row. Not finding it is a fact, not a failure: the model decides.
    func waitUntil(_ spec: JSON, until: Double) async throws -> String {
        if spec["handoff_done"]?.bool == true {
            let started = now()
            let limit = Swift.min(started + Swift.min(10, Swift.max(0.2, (spec["ms"]?.double ?? 5000) / 1000)), until)
            while now() < limit {
                if !handoffWaiting { return "wait_until: the owner is done after \(Int(((now() - started) * 1000).rounded())) ms" }
                await sleep(seconds: Swift.min(0.25, Swift.max(0, limit - now())))
            }
            return "wait_until: the owner is not done yet after \(Int(((limit - started) * 1000).rounded())) ms; call it again, or look"
        }
        let settled = spec["settled"]?.bool ?? (spec.string == "settled")
        let text = settled && spec.string == "settled" ? nil : (spec.string ?? spec["text"]?.string)
        let gone = spec["gone"]?.bool ?? false
        guard settled || (text != nil && !text!.isEmpty) else { throw ActionFailure(message: "wait_until takes text, {text, gone?: true, ms?} or {settled: true, ms?}", delivery: .notSent) }
        let started = now()
        let limit = Swift.min(started + Swift.min(10, Swift.max(0.2, (spec["ms"]?.double ?? 3000) / 1000)), until)
        let screen = size ?? ScreenSize(width: 10_000, height: 10_000)
        let what = settled && text == nil ? "the screen held still" : "\"\(text!.prefix(40))\" \(gone ? "was gone" : "appeared")"
        func signature(_ elements: [Element]) -> String { elements.map { "\($0.key)\($0.stateMark)@\($0.frame.described)" }.joined(separator: ";") }
        // "Settled" compares two reads. The latest read, when it is fresh (the call before ended
        // within 5 s), is the first: on a slow runner (the CI simulator read in 4.5 s) two reads
        // do not fit an action's time, and the screen that matches the read before held still.
        var last: String? = settled && text == nil && lastTreeAt.map({ now() - $0 < 5 }) == true ? signature(lastElements) : nil
        var reads = 0
        // A read takes as long as the runner needs (up to readTimeout, within the action's time),
        // not the window: a phone that reads in 2.5 s still gets its answer. "Settled" gets a second
        // read past the window when the time leaves room for one. The request's own margin (0.5 s
        // past its timeout) stays inside the action's time, so the action answers for itself and
        // never runs out as "unknown".
        while now() < limit || (settled && text == nil && reads == 1 && until - now() > 1.5) {
            let room = until - now() - 0.9
            guard room >= 0.3 else { break }
            if let seen = try? await runner.tree(timeout: Swift.min(config.readTimeout, room), format: config.treeFormat) {
                reads += 1
                let elements = listable(seen.elements, screen)
                let ms = Int(((now() - started) * 1000).rounded())
                if settled && text == nil {
                    let sig = signature(elements)
                    if sig == last { return "wait_until: \(what) after \(ms) ms" }
                    last = sig
                } else if let text {
                    let present = elements.contains { $0.text.lowercased().contains(text.lowercased()) }
                    if present != gone { return "wait_until: \(what) after \(ms) ms" }
                }
            }
            if now() < limit { await sleep(seconds: Swift.min(0.25, Swift.max(0, limit - now()))) }
        }
        return "wait_until: not seen within \(Int(((limit - started) * 1000).rounded())) ms that \(what) (\(reads) reads)"
    }
}

// MARK: adjust

extension Computer {
    /// Where a value sits on a control, from 0 to 1: "40%" is 0.4, a plain number from 0 to 1 is
    /// itself, and any number with `min` and `max` is placed between them ("+0.7" from -2 to 2 is
    /// 0.675). nil when the text holds no number, or the number cannot be placed.
    static func sliderFraction(_ text: String?, min lo: Double? = nil, max hi: Double? = nil) -> Double? {
        guard let text else { return nil }
        let cleaned = text.replacingOccurrences(of: "\u{2212}", with: "-").replacingOccurrences(of: ",", with: ".")
        guard let range = cleaned.range(of: #"[-+]?\d+(?:\.\d+)?"#, options: .regularExpression), let n = Double(cleaned[range].replacingOccurrences(of: "+", with: "")) else { return nil }
        let percent = cleaned[range.upperBound...].trimmingCharacters(in: .whitespaces).hasPrefix("%")
        if let lo, let hi, hi > lo, !percent { return Swift.min(1, Swift.max(0, (n - lo) / (hi - lo))) }
        if percent { return Swift.min(1, Swift.max(0, n / 100)) }
        // A signed reading ("+0.0" on an exposure dial) is on a scale of its own, never a fraction.
        let signed = cleaned[range].hasPrefix("+") || cleaned[range].hasPrefix("-")
        return !signed && (0...1).contains(n) ? n : nil
    }

    /// The finger's line along a slider: the track runs inside the frame, a thumb's half-width in from
    /// each end, horizontal unless the frame is much taller than wide (then 0 is at the bottom).
    static func sliderPoint(_ frame: Rect, _ fraction: Double) -> (x: Double, y: Double) {
        let f = Swift.min(1, Swift.max(0, fraction))
        if frame.height > frame.width * 2 {
            let inset = Swift.min(16, frame.height / 6)
            return (frame.centre.x, frame.maxY - inset - f * (frame.height - 2 * inset))
        }
        let inset = Swift.min(16, frame.width / 6)
        return (frame.x + inset + f * (frame.width - 2 * inset), frame.centre.y)
    }

    /// {adjust: {ref, value, min?, max?, from?: [x, y]}}: drags the slider's thumb from where its value
    /// puts it (or `from`, a point on the picture, when the value says nothing) to where `value` goes,
    /// reads the control again and says the value it landed on, with one corrective drag when that
    /// value can be read and is off by more than 3 %. Issue #609: a drag started off the knob moved
    /// nothing, and nothing said so.
    func adjust(_ spec: JSON, until: Double) async throws -> String {
        guard let ref = spec["ref"]?.int ?? spec.int else {
            throw ActionFailure(message: "adjust takes {ref, value}: value from 0 to 1, a percentage such as \"40%\", or a number with min and max", delivery: .notSent)
        }
        let e = try element(ref)
        let lo = spec["min"]?.double, hi = spec["max"]?.double
        if e.type == "PickerWheel" {
            guard let current = Self.wheelNumber(e),
                  let target = spec["value"]?.double ?? spec["value"]?.string.flatMap(Double.init),
                  target.isFinite, target.rounded() == target, target >= (lo ?? target), target <= (hi ?? target) else {
                throw ActionFailure(message: "Read the wheel and give an integer in its range.", delivery: .notSent)
            }
            if target == current { return "Wheel already shows \(e.text). Verify the field after closing the picker." }
            return try await moveWheel(e, steps: target - current, until: until)
        }
        let wantedText = spec["value"]?.string ?? spec["value"]?.double.map { String($0) }
        guard let target = Self.sliderFraction(wantedText, min: lo, max: hi) else {
            throw ActionFailure(message: "adjust: value must be from 0 to 1, a percentage such as \"40%\", or a number with min and max (the control's range)", delivery: .notSent)
        }
        let current = Self.sliderFraction(e.value, min: lo, max: hi)
        let given = spec["from"].flatMap { try? point($0) }
        guard let start = given ?? current.map({ Self.sliderPoint(e.frame, $0) }) else {
            throw ActionFailure(message: "adjust: element \(ref) says no value Poki can place (\(e.value.map { "\"\($0)\"" } ?? "none")); give min and max for its range, or from: [x, y], the thumb's point on the screenshot", delivery: .notSent)
        }
        _ = try onScreen(start)
        var end = try onScreen(Self.sliderPoint(e.frame, target))
        // Hold first, so the thumb is picked up rather than the track scrolled; rest at the end, so it
        // stays where the finger stopped.
        try await gesture((start.x, start.y, end.x, end.y), seconds: 0.5, hold: 0.25, rest: 0.15, until: until)
        var landed = await readValue(of: e, until: until)
        var note = ""
        if let value = landed, let got = Self.sliderFraction(value, min: lo, max: hi), abs(got - target) > 0.03, until - now() > 2.5 {
            let from = Self.sliderPoint(e.frame, got)
            end = Self.sliderPoint(e.frame, Swift.min(1, Swift.max(0, target + (target - got))))
            try await gesture((from.x, from.y, end.x, end.y), seconds: 0.4, hold: 0.25, rest: 0.15, until: until)
            landed = await readValue(of: e, until: until)
            note = " after one correction"
        }
        let was = e.value.map { "\"\($0)\"" } ?? "unknown"
        let now = landed.map { "\"\($0)\"" } ?? "unknown (the control was not found in the read after)"
        return "adjust \(ref) from \(was) toward \(wantedText ?? "?"): value now \(now)\(note)"
    }

    private static func wheelNumber(_ wheel: Element) -> Double? {
        let numbers = (wheel.value ?? wheel.text).split { !$0.isNumber }
        guard numbers.count == 1 else { return nil }
        return Double(numbers[0])
    }

    private func moveWheel(_ wheel: Element, steps: Double, until: Double) async throws -> String {
        let screen = try await screenSize(until: until)
        let area = Layout(all: lastAll, screen: screen).swipeArea(wheel)
        let (x, y) = wheel.frame.centre
        guard wheel.enabled, area.width >= 24, area.contains((x, y - 48)), area.contains((x, y + 48)) else {
            throw ActionFailure(message: "The picker column is not fully in view. Read it again.", delivery: .notSent)
        }
        let columns = lastAll.filter { $0.type == "PickerWheel" && $0.frame.y <= y && y <= $0.frame.maxY }
        let rows = min(3, abs(steps))
        let travel = min(36 * rows, area.height * 0.38) * (steps > 0 ? -1 : 1)
        guard area.contains((x, y + travel)) else {
            throw ActionFailure(message: "Bring the picker into view before adjusting it.", delivery: .notSent)
        }
        try await gesture((x, y, x, y + travel), seconds: 0.18 * rows, rest: 0.25, until: until)
        await sleep(seconds: 0.2)
        let room = until - now() - 0.6
        let failure = ActionFailure(message: "Picker change unconfirmed. Call look and check every column before continuing.", delivery: .sent)
        guard room > 0.3, let tree = try? await runner.tree(timeout: min(config.readTimeout, room), format: config.treeFormat) else {
            throw failure
        }
        let wheels = tree.elements.filter { $0.type == "PickerWheel" }
        var values: [String] = []
        var landed: Element?
        for column in columns {
            let matches = wheels.filter { $0.frame.contains(column.frame.centre) }
            guard matches.count == 1, let match = matches.first, !match.text.isEmpty else { throw failure }
            if column.frame == wheel.frame {
                landed = match
            } else if match.text != column.text {
                throw failure
            }
            values.append(match.text)
        }
        guard let landed, landed.text != wheel.text else { throw failure }
        let readback = "Picker now shows " + values.joined(separator: ", ")
        if let start = Self.wheelNumber(wheel), Self.wheelNumber(landed) != start + steps {
            throw ActionFailure(message: "\(readback). Check the target and adjust again from this read.", delivery: .sent)
        }
        return readback
    }

    /// The control's value in a fresh tree, found by type and place (its number may change).
    func readValue(of e: Element, until: Double) async -> String? {
        let room = until - now() - 0.6
        guard room > 0.3, let seen = try? await runner.tree(timeout: Swift.min(config.readTimeout, room), format: config.treeFormat) else { return nil }
        let same = seen.elements.filter { $0.type == e.type && $0.frame.intersects(e.frame) }
        let best = same.max { $0.frame.intersection(e.frame).area < $1.frame.intersection(e.frame).area }
        return best?.value
    }
}
