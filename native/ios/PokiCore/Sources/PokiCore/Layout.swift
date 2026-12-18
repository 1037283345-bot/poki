import Foundation

/// Where things are on one read of the screen: what lies on top of an element, the point a tap on it
/// can reach, and the part of a scrolling list a swipe should start in. Facts from the frames only.
struct Layout {
    let all: [Element]
    let screen: Rect
    let bottomSafeInset: Double
    let keyboardContainers: [Element]
    private let keyboardContainerNodes: Set<Int>
    private let pageScrollers: [Element]

    private let isDocumentOrdered: Bool
    private let hasTextDescendant: [Bool]
    private let hasAnyDescendant: [Bool]
    private let scrollerElements: [Element]
    private let barCoverCandidates: [(index: Int, element: Element)]
    private let nonBarCoverCandidates: [(index: Int, element: Element)]

    init(all: [Element], screen: ScreenSize, bottomSafeInset: Double = 0) {
        self.all = all
        let rect = Rect(x: 0, y: 0, width: screen.width, height: screen.height)
        self.screen = rect
        self.bottomSafeInset = (bottomSafeInset.isFinite && bottomSafeInset > 0) ? bottomSafeInset : 0

        let n = all.count
        var ordered = n > 0
        if n > 1 {
            for i in 1..<n {
                if all[i - 1].node >= all[i].node {
                    ordered = false
                    break
                }
            }
        }

        var textDesc = [Bool](repeating: false, count: n)
        var anyDesc = [Bool](repeating: false, count: n)
        var properlyNested = ordered

        if ordered {
            var stack: [Int] = []
            stack.reserveCapacity(32)
            for i in 0..<n {
                let e = all[i]
                while let last = stack.last, all[last].end < e.node {
                    stack.removeLast()
                }
                if let parent = stack.last {
                    if all[parent].end < e.end {
                        properlyNested = false
                        break
                    }
                    anyDesc[parent] = true
                    if e.hasText {
                        var k = stack.count - 1
                        while k >= 0 {
                            let anc = stack[k]
                            if textDesc[anc] { break }
                            textDesc[anc] = true
                            k -= 1
                        }
                    }
                }
                if e.end > e.node {
                    stack.append(i)
                }
            }
        }

        if !properlyNested {
            textDesc = [Bool](repeating: false, count: n)
            anyDesc = [Bool](repeating: false, count: n)
            for i in 0..<n {
                let c = all[i]
                if c.end <= c.node { continue }
                for j in 0..<n where c.contains(all[j]) {
                    anyDesc[i] = true
                    if all[j].hasText {
                        textDesc[i] = true
                        break
                    }
                }
            }
        }

        self.isDocumentOrdered = properlyNested
        self.hasTextDescendant = textDesc
        self.hasAnyDescendant = anyDesc

        var keyboards: [Element] = []
        var scrollers: [Element] = []
        var barCands: [(index: Int, element: Element)] = []
        var nonBarCands: [(index: Int, element: Element)] = []
        let halfScreenArea = 0.5 * rect.area
        for i in 0..<n {
            let c = all[i]
            let isBar = Self.bars.contains(c.type)
            let isScroller = Self.scrollers.contains(c.type)
            if isScroller { scrollers.append(c) }
            if Self.isActiveKeyboardContainer(c, screen: rect) {
                keyboards.append(c)
                barCands.append((i, c))
                continue
            }
            guard c.hasText || textDesc[i] else { continue }
            if isBar {
                barCands.append((i, c))
            } else if !isScroller && c.frame.area < halfScreenArea {
                nonBarCands.append((i, c))
            }
        }
        self.keyboardContainers = keyboards
        self.keyboardContainerNodes = Set(keyboards.map(\.node))
        self.pageScrollers = keyboards.isEmpty ? scrollers : scrollers.filter { e in
            !keyboards.contains { $0.contains(e) }
        }
        self.scrollerElements = scrollers
        self.barCoverCandidates = barCands
        self.nonBarCoverCandidates = nonBarCands
    }

    /// Bars sit on top of the content wherever they are in the tree.
    static let bars: Set<String> = ["NavigationBar", "TabBar", "Toolbar", "Keyboard", "StatusBar"]
    static let scrollers: Set<String> = ["ScrollView", "Table", "CollectionView", "WebView"]
    /// What a bar at the bottom of the screen is made of; a Cell or a text there is a row.
    static let chromeTypes: Set<String> = ["Other", "Group", "Image", "Button", "Toolbar", "TabBar", "NavigationBar", "SegmentedControl"]

    var hasActiveKeyboard: Bool { !keyboardContainers.isEmpty }

    /// Named iOS accessibility containers that host the active soft keyboard or its input assistant bar.
    static let keyboardContainerNames: Set<String> = ["inputview", "systeminputassistantview"]

    private static func encloses(_ outer: Rect, _ inner: Rect) -> Bool {
        outer.x <= inner.x + 0.5 && outer.y <= inner.y + 0.5 && outer.maxX >= inner.maxX - 0.5 && outer.maxY >= inner.maxY - 0.5
    }

    static func isActiveKeyboardContainer(_ e: Element, screen: Rect) -> Bool {
        guard !e.fromPicture else { return false }
        let visible = e.frame.intersection(screen)
        guard visible.width >= screen.width * 0.5, visible.height >= 20,
              e.frame.height >= 30, e.frame.y >= screen.height * 0.25 else { return false }
        if e.type == "Keyboard" { return true }
        guard ["Other", "Group", "Window"].contains(e.type) else { return false }
        let names = [e.label, e.identifier, e.text]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        return names.contains { Self.keyboardContainerNames.contains($0) || $0.hasPrefix("uikeyboard") }
    }

    /// A native key needs stronger evidence than keyboard occlusion. Input assistants
    /// and sibling buttons can share the keyboard's frame without owning any keys.
    func isNativeKeyboardKey(_ e: Element) -> Bool {
        guard !e.fromPicture else { return false }
        if e.type == "Key" { return true }
        guard e.type == "Button" else { return false }
        return keyboardContainers.contains { container in
            guard container.contains(e) else { return false }
            if container.type == "Keyboard" { return true }
            return (container.type == "Group" || container.type == "Other")
                && container.identifier == "UIKeyboardLayoutStar Preview"
        }
    }

    /// True when `e` belongs to the active soft keyboard (a keyboard container, a Key, a descendant
    /// of a keyboard container, or a keyboard-hosted sibling button/candidate cell listed after it).
    func isKeyboardElement(_ e: Element) -> Bool {
        guard !keyboardContainers.isEmpty else { return false }
        if keyboardContainerNodes.contains(e.node) { return true }
        if e.type == "Key" { return true }
        if keyboardContainers.contains(where: { $0.contains(e) }) { return true }
        guard ["Button", "Cell", "Other"].contains(e.type) else { return false }
        if pageScrollers.contains(where: { $0.contains(e) }) { return false }
        return keyboardContainers.contains { c in
            c.node < e.node && Self.encloses(c.frame, e.frame)
        }
    }

    /// True when `target` is a non-keyboard page element whose visible part is completely covered
    /// by the active soft keyboard or its input assistant bar.
    func isOccludedByKeyboard(_ target: Element) -> Bool {
        guard !target.fromPicture, !keyboardContainers.isEmpty, !isKeyboardElement(target) else { return false }
        let visible = target.frame.intersection(screen)
        guard visible.width >= 2, visible.height >= 2 else { return false }
        let over = keyboardContainers.map(\.frame).filter { $0.intersects(visible) }
        guard !over.isEmpty else { return false }
        if over.contains(where: { Self.encloses($0, visible) }) { return true }
        let steps = 9
        for i in 0..<steps {
            for j in 0..<steps {
                let p = (x: visible.x + visible.width * (Double(i) + 0.5) / Double(steps), y: visible.y + visible.height * (Double(j) + 0.5) / Double(steps))
                if !over.contains(where: { $0.contains(p) }) { return false }
            }
        }
        return true
    }

    private func indexOf(node: Int) -> Int? {
        if isDocumentOrdered {
            var lo = 0, hi = all.count
            while lo < hi {
                let mid = (lo + hi) >> 1
                let v = all[mid].node
                if v == node { return mid }
                if v < node { lo = mid + 1 } else { hi = mid }
            }
            return nil
        }
        return all.firstIndex { $0.node == node }
    }

    private func firstNonBarAfter(_ endNode: Int) -> Int {
        guard isDocumentOrdered else { return 0 }
        var lo = 0, hi = nonBarCoverCandidates.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if nonBarCoverCandidates[mid].element.node <= endNode {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }

    /// The elements drawn over `target`: bars, active keyboard overlays, and elements later in the
    /// tree that are neither inside it nor around it and that are not big containers (half the
    /// screen or more holds things, it does not cover them).
    ///
    /// Not covers: a bar or a textless frame that wholly encloses the target (the control sits in it:
    /// a Send button in an input bar, listed apart from it), and a textless frame with nothing listed
    /// inside it (a transparent host view). Active keyboard containers always cover non-keyboard
    /// elements even when they enclose them or carry no text.
    func covers(_ target: Element) -> [Element] {
        var matched: [(index: Int, element: Element)] = []
        let tf = target.frame
        let targetIsKeyboard = isKeyboardElement(target)

        for entry in barCoverCandidates {
            let c = entry.element
            guard c.node != target.node, !c.contains(target), !target.contains(c), c.frame.intersects(tf) else { continue }
            if keyboardContainerNodes.contains(c.node) {
                if !targetIsKeyboard { matched.append(entry) }
                continue
            }
            if Self.encloses(c.frame, tf) { continue }
            matched.append(entry)
        }

        let start = firstNonBarAfter(target.end)
        if start < nonBarCoverCandidates.count {
            for idx in start..<nonBarCoverCandidates.count {
                let entry = nonBarCoverCandidates[idx]
                let c = entry.element
                guard c.node > target.end, c.node != target.node, !c.contains(target), !target.contains(c), c.frame.intersects(tf) else { continue }
                if !c.hasText && Self.encloses(c.frame, tf) { continue }
                // What scrolls inside a list is drawn under everything outside that list (a floating
                // button, a search field, a Select button over a photo grid), wherever it comes in the tree.
                var insideForeignScroller = false
                for s in scrollerElements {
                    if s.contains(c) && !s.contains(target) {
                        insideForeignScroller = true
                        break
                    }
                }
                if insideForeignScroller { continue }
                matched.append(entry)
            }
        }

        if matched.count > 1 {
            matched.sort { $0.index < $1.index }
        }
        return matched.map(\.element)
    }

    private static let nonCollapsedTypes: Set<String> = ["StaticText", "TextView", "TextField", "SecureTextField", "Keyboard"]
    private static let soloCoverTypes: Set<String> = ["Button", "Cell", "Image", "Link", "Other"]

    /// Fast O(log N) equivalent of `isCollapsed(_:in:)` using precomputed subtree flags.
    func isCollapsed(_ e: Element) -> Bool {
        guard !e.fromPicture, e.frame.height >= 40, !Self.nonCollapsedTypes.contains(e.type) else { return false }
        guard e.type == "WebView" || e.text.count >= 60 else { return false }
        if let idx = indexOf(node: e.node), all[idx].end == e.end {
            return !hasTextDescendant[idx]
        }
        return !all.contains { e.contains($0) && $0.hasText }
    }

    /// Fast O(log N) equivalent of `coversScreenAlone(_:in:screen:)` using precomputed subtree flags.
    func coversScreenAlone(_ e: Element) -> Bool {
        guard !e.fromPicture, Self.soloCoverTypes.contains(e.type), screen.width < 10_000 else { return false }
        guard e.frame.width * e.frame.height >= screen.width * screen.height / 3 else { return false }
        if let idx = indexOf(node: e.node), all[idx].end == e.end {
            return !hasAnyDescendant[idx]
        }
        return !all.contains { e.contains($0) }
    }

    private static let switches: Set<String> = ["Switch", "Toggle"]

    /// The part of `target` that takes a tap: its frame, but for a switch whose frame is more than
    /// the switch drawn. A SwiftUI Toggle is listed as a Switch the size of its row, holding the
    /// Switch that is drawn (simulator: [16,149,370,52] holding [305,161,63,28]), and a tap on the
    /// row's centre lands on neither the label nor the switch. A UISwitch stretched by its layout
    /// keeps its own size at the leading end of its frame ([16,275,372,28], drawn 63 wide), and the
    /// rest of the frame takes no tap.
    func tapFrame(_ target: Element) -> Rect {
        guard Self.switches.contains(target.type), !target.fromPicture else { return target.frame }
        if let inner = all.first(where: { Self.switches.contains($0.type) && target.contains($0) && $0.frame.width >= 2 && $0.frame.height >= 2 }) {
            return inner.frame
        }
        let f = target.frame
        guard f.height >= 2, f.width > f.height * 3 else { return f }
        return Rect(x: f.x, y: f.y, width: f.height * 1.6, height: f.height)
    }

    /// Where to touch `target`: its centre when that is on screen and under nothing in the tree,
    /// else the free point of it nearest to its centre, else the centre of its visible part with
    /// `over` naming what the tree puts on top of it. Nil only when no part of it is on the screen.
    func touchPoint(_ target: Element) -> (point: (x: Double, y: Double), over: String?, free: Bool)? {
        let frame = tapFrame(target)
        let visible = frame.intersection(screen)
        guard visible.width >= 2, visible.height >= 2 else { return nil }
        let covering = covers(target)
        let over = covering.map(\.frame)
        func free(_ p: (x: Double, y: Double)) -> Bool { !over.contains { $0.contains(p) } }
        // Bottom controls (such as custom tab bars) often extend their frame into the bottom
        // Home Indicator safe area, pulling geometric `frame.centre.y` into the dead zone while
        // the visible icon and label sit above `screen.height - bottomSafeInset`. When Fast Voice
        // passes a non-zero `bottomSafeInset` and a bottom control has a usable tappable region
        // above that safe boundary, keep both primary and fallback search strictly above it.
        let safeVisible: Rect = {
            guard bottomSafeInset > 0, !Self.scrollers.contains(target.type) else { return visible }
            let screenSize = ScreenSize(width: screen.width, height: screen.height)
            let geo = TopSafeAreaGeometry(topInset: 0, hasDynamicIsland: false, bottomInset: bottomSafeInset)
            return geo.clampedBottomSafeFrame(for: visible, on: screenSize) ?? visible
        }()
        guard safeVisible.height >= 2 else { return nil }
        // An element cut by the screen's edge is touched at the centre of its visible part, not at
        // the point of it nearest its own centre (gym: a tap at the screen's bottom edge, y 874).
        let centre = (safeVisible == visible && visible.contains(frame.centre)) ? frame.centre : safeVisible.centre
        if free(centre) { return (centre, nil, true) }
        var best: (point: (x: Double, y: Double), distance: Double)?
        let steps = 9
        for i in 0..<steps {
            for j in 0..<steps {
                let p = (x: safeVisible.x + safeVisible.width * (Double(i) + 0.5) / Double(steps), y: safeVisible.y + safeVisible.height * (Double(j) + 0.5) / Double(steps))
                guard free(p) else { continue }
                let d = hypot(p.x - centre.x, p.y - centre.y)
                if best == nil || d < best!.distance { best = (p, d) }
            }
        }
        let names = covering.prefix(2).map { "\($0.type)\($0.text.isEmpty ? "" : " \"\($0.text.prefix(30))\"")" }.joined(separator: " and ")
        if let best { return (best.point, covering.isEmpty ? nil : names, true) }
        return (safeVisible.centre, names.isEmpty ? nil : names, false)
    }

    /// Why `touchPoint` found nothing, in words.
    func unreachable(_ target: Element) -> String {
        "its frame \(target.frame.described) is off the screen (\(Int(screen.width))x\(Int(screen.height)) points)"
    }

    /// The biggest scrolling container on screen, or the one named.
    func scroller(_ named: Element?) -> Element? {
        if let named { return named }
        return all.filter { Self.scrollers.contains($0.type) }.max { $0.frame.intersection(screen).area < $1.frame.intersection(screen).area }
    }

    /// The part of the list a swipe should start and end in: the list's frame on screen, less the bars
    /// and anything spanning most of its width that is drawn over it (a reply bar, a tab bar), less the
    /// screen edges where swipes are the system's (Home, Notification Centre).
    func swipeArea(_ named: Element?) -> Rect {
        let list = scroller(named)
        var area = (list?.frame ?? screen).intersection(screen)
        if named?.type == "PickerWheel" { return area }
        if area.height < 80 || area.width < 80 { area = screen }
        // Only what sits on the list's top or bottom edge is a bar over it. Rows an app lists beside
        // the list instead of inside it lie across the middle and are what the finger should move.
        let list0 = area
        // Anything wide in the screen's bottom 160 points counts as a bar too, whatever its type
        // (gym: Safari's address capsule is an Other over an Image, and a drag from it opened the
        // tab overview), unless it is part of the list or a row (apps list rows beside the list).
        let low = all.filter { e in Self.chromeTypes.contains(e.type) && e.frame.y >= screen.height - 160 && !(list.map { $0.contains(e) } ?? false) && e.node != list?.node }
        let overElements = ((list.map(covers) ?? all.filter { Self.bars.contains($0.type) }) + low)
            .filter { $0.frame.width >= 0.5 * list0.width && $0.frame.height <= 0.35 * list0.height }
        let over = overElements.map(\.frame)
        // A bar sits on the list's bottom edge; a bar-like element (not a row) in the list's bottom
        // third counts too (the capsule ends 50 points above the web view's bottom).
        for e in overElements {
            let c = e.frame
            let atEdge = c.maxY >= list0.maxY - 2
            let lowChrome = Self.chromeTypes.contains(e.type) && c.y >= list0.maxY - 0.3 * list0.height
            if (atEdge || lowChrome) && c.y > list0.y { area.height = max(0, min(area.maxY, c.y) - area.y) }
        }
        for c in over where c.y <= list0.y + 2 && c.maxY < list0.maxY {
            let top = min(area.maxY, max(area.y, c.maxY))
            area.height = area.maxY - top
            area.y = top
        }
        let top = max(area.y, screen.height * 0.06), bottom = min(area.maxY, screen.height - 40)
        if bottom - top < 80 {
            let middle = screen.height / 2
            return Rect(x: area.x, y: middle - screen.height * 0.3, width: area.width, height: screen.height * 0.6)
        }
        return Rect(x: area.x, y: top, width: area.width, height: bottom - top)
    }
}

// MARK: The list a read answers with

extension Element {
    /// A scroll indicator: thin, and named a scroll bar (as UIKit names them in English), or typed so.
    var isScrollBar: Bool {
        if type == "ScrollBar" { return true }
        return type == "Other" && min(frame.width, frame.height) <= 12 && text.lowercased().contains("scroll bar")
    }
}

/// Types that only show text: dropped when an element around them already says it.
let textOnlyTypes: Set<String> = ["StaticText", "Other", "Group", "TextView"]
/// Types that only hold other elements: dropped when something to tap inside says the same.
let holderTypes: Set<String> = ["Other", "Group", "Window", "ScrollView", "Table", "CollectionView"]

/// The listable elements with the repeats taken out: scroll bars, text already said by an element
/// around it (a post's text and then each of its lines), and holders that say what the button inside
/// them says. `full` keeps everything.
func lean(_ elements: [Element], full: Bool, keepFields: Bool = false) -> [Element] {
    if full { return elements }
    let items = elements.filter { !$0.isScrollBar }
    var drop = Set<Int>()
    var around: [Int] = []
    for (i, e) in items.enumerated() {
        while let last = around.last, !items[last].contains(e) { around.removeLast() }
        let isPreservedField = keepFields && Computer.fieldTypes.contains(e.type)
        for a in around.reversed() {
            let outer = items[a]
            if textOnlyTypes.contains(e.type), !isPreservedField, outer.text.contains(e.text) { drop.insert(i); break }
            if holderTypes.contains(outer.type), (!textOnlyTypes.contains(e.type) || isPreservedField), outer.text == e.text { drop.insert(a) }
        }
        around.append(i)
    }
    return items.enumerated().filter { !drop.contains($0.offset) }.map(\.element)
}

/// One element that says a lot and has nothing listed inside it: an app collapsed a cell (a post with
/// its buttons) into one element, so its parts cannot be named.
func isCollapsed(_ e: Element, in all: [Element]) -> Bool {
    guard !e.fromPicture, e.text.count >= 60 || e.type == "WebView", e.frame.height >= 40, !["StaticText", "TextView", "TextField", "SecureTextField", "Keyboard"].contains(e.type) else { return false }
    return !all.contains { e.contains($0) && !$0.text.isEmpty }
}

/// One element with no part in the tree that covers a third of the screen or more: Photos' Library
/// grid is one Button of 402x586 with the photos nowhere in the tree, so its centre is one photo
/// among many. The listing says so, and that a point on the picture is the way in.
func coversScreenAlone(_ e: Element, in all: [Element], screen: ScreenSize) -> Bool {
    guard !e.fromPicture, ["Button", "Cell", "Image", "Link", "Other"].contains(e.type), screen.width < 10_000 else { return false }
    guard e.frame.width * e.frame.height >= screen.width * screen.height / 3 else { return false }
    return !all.contains { e.contains($0) }
}

/// FNV-1a: the same bytes give the same number, so an unchanged screenshot is seen as unchanged.
func fingerprint(_ data: Data) -> UInt64 {
    var hash: UInt64 = 0xcbf29ce484222325
    data.withUnsafeBytes { raw in
        for byte in raw.bindMemory(to: UInt8.self) { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
    }
    return hash
}
