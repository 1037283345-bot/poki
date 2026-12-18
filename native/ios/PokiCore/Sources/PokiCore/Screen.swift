import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

public struct Rect: Equatable, Sendable {
    public var x, y, width, height: Double
    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
    public var centre: (x: Double, y: Double) { (x + width / 2, y + height / 2) }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var area: Double { max(0, width) * max(0, height) }
    public var isEmpty: Bool { width <= 0 || height <= 0 }
    public func contains(_ p: (x: Double, y: Double)) -> Bool { x <= p.x && p.x <= maxX && y <= p.y && p.y <= maxY }
    public func intersection(_ o: Rect) -> Rect {
        let left = max(x, o.x), top = max(y, o.y), right = min(maxX, o.maxX), bottom = min(maxY, o.maxY)
        return Rect(x: left, y: top, width: max(0, right - left), height: max(0, bottom - top))
    }
    public func intersects(_ o: Rect) -> Bool { !intersection(o).isEmpty }
    /// x, y, width and height rounded to whole points.
    var described: String { "[\(Int(x.rounded())),\(Int(y.rounded())),\(Int(width.rounded())),\(Int(height.rounded()))]" }
}

/// One element of the accessibility tree, flattened.
public struct Element: Equatable, Sendable {
    public var type: String
    public var label: String?
    public var value: String?
    public var identifier: String?
    public var frame: Rect
    public var depth: Int
    /// The element's place in the tree, in document order, and the last place inside it: an element
    /// whose `node` is in `node+1...end` is inside this one.
    public var node = 0
    public var end = 0
    /// Not in the tree: text read from the screenshot.
    public var fromPicture = false
    /// Greyed out: a tap does nothing. Only a tree that says so sets it (the in-process XML writes
    /// enabled="false"); a tree that does not report it leaves every element enabled.
    public var enabled = true
    /// The picked tab, segment or row.
    public var selected = false

    public init(type: String, label: String?, value: String?, identifier: String?, frame: Rect, depth: Int, node: Int = 0, end: Int = 0, fromPicture: Bool = false, enabled: Bool = true, selected: Bool = false, isDisabled: Bool = false) {
        self.type = type
        self.label = label
        self.value = value
        self.identifier = identifier
        self.frame = frame
        self.depth = depth
        self.node = node
        self.end = end
        self.fromPicture = fromPicture
        self.enabled = enabled && !isDisabled
        self.selected = selected
    }

    /// Greyed out (main's name for `!enabled`).
    public var isDisabled: Bool { !enabled }

    /// Controls `adjust` sets by value.
    static let adjustableTypes: Set<String> = ["Slider", "PickerWheel", "Adjustable"]
    /// What a label does not say: disabled, selected, adjustable (issue #609: an agent could not tell a
    /// greyed-out Undo from a live one, or that a control was a slider).
    public var states: [String] {
        var s: [String] = []
        if !enabled { s.append("disabled") }
        if selected { s.append("selected") }
        if Self.adjustableTypes.contains(type) { s.append("adjustable") }
        return s
    }
    /// The states as a listing shows them, " (disabled, selected)", or "".
    public var stateMark: String {
        let adjustable = Self.adjustableTypes.contains(type)
        if enabled && !selected && !adjustable { return "" }
        return " (\(states.joined(separator: ", ")))"
    }

    func contains(_ other: Element) -> Bool { node < other.node && other.node <= end }

    /// Allocation-free check for whether `text` is non-empty.
    var hasText: Bool {
        if let label, !label.isEmpty { return true }
        if let value, !value.isEmpty { return true }
        return false
    }

    /// What the element says: its label, and its value when it has one.
    public var text: String {
        switch (label, value) {
        case let (l?, v?) where !l.isEmpty && !v.isEmpty: return "\(l) = \(v)"
        case let (l?, _) where !l.isEmpty: return l
        case let (_, v?) where !v.isEmpty: return v
        default: return ""
        }
    }
    /// The same element across two reads.
    public var key: String { "\(type)|\(text)" }
    public var isSecure: Bool { type == "SecureTextField" }
}

public struct Foreground: Equatable, Sendable {
    public var bundleID: String?
    public var name: String?
    public var pokiPane: String? = nil
    public init(bundleID: String? = nil, name: String? = nil, pokiPane: String? = nil) {
        self.bundleID = bundleID
        self.name = name
        self.pokiPane = pokiPane
    }
    public var describe: String {
        if bundleID == "com.apple.springboard" { return "Home screen (SpringBoard: the home screen, the App Switcher, a banner or a system alert)" }
        if let name, !name.isEmpty { return name }
        return bundleID ?? "unknown"
    }
}

public struct ScreenSize: Equatable, Sendable {
    public var width, height: Double
    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }
}

/// Device top safe-area geometry for Dynamic Island Live Activity avoidance.
/// Only upright portrait iPhones with a Dynamic Island (`topInset >= 51` pt, e.g. 62 pt on
/// iPhone 16 Pro and 59 pt on iPhone 15 Pro / 16) expose a top-center cutout; notch phones,
/// landscape orientations, iPads, and Split View panes return `nil` so top controls stay unobstructed.
public struct TopSafeAreaGeometry: Equatable, Sendable {
    public var topInset: Double
    public var hasDynamicIsland: Bool
    public var bottomInset: Double

    public static let dynamicIslandMinInset: Double = 51

    public init(topInset: Double, hasDynamicIsland: Bool, bottomInset: Double = 0) {
        self.topInset = (topInset.isFinite && topInset > 0) ? topInset : 0
        self.hasDynamicIsland = hasDynamicIsland
        self.bottomInset = (bottomInset.isFinite && bottomInset > 0) ? bottomInset : 0
    }

    /// Bottom Home Indicator safe-area upper boundary (`screen.height - bottomInset`) in upright
    /// portrait phone logical points, or `nil` when no bottom safe inset applies to `screen`.
    public func bottomSafeLimit(on screen: ScreenSize) -> Double? {
        guard bottomInset.isFinite, bottomInset > 0,
              screen.width.isFinite, screen.height.isFinite,
              screen.width > 0, screen.height >= 400,
              screen.height > screen.width, screen.width < 1000,
              bottomInset < screen.height * 0.25 else {
            return nil
        }
        return screen.height - bottomInset
    }

    /// Returns the portion above the Home Indicator, or nil when no clipping applies.
    public func clampedBottomSafeFrame(for visible: Rect, on screen: ScreenSize) -> Rect? {
        guard let safeBottomY = bottomSafeLimit(on: screen),
              visible.height <= screen.height * 0.35,
              visible.maxY > safeBottomY else {
            return nil
        }
        let aboveHeight = max(0, safeBottomY - visible.y)
        return Rect(x: visible.x, y: visible.y, width: visible.width, height: aboveHeight)
    }

    /// Top-center Dynamic Island pill cutout in upright logical points, or `nil` when no top
    /// cutout applies to `screen`. Always leaves at least 60 pt clear on both left and right edges
    /// (for Back / Edit / + / Save buttons) and everything at `y >= topInset` unobstructed.
    public func dynamicIslandRect(on screen: ScreenSize) -> Rect? {
        guard hasDynamicIsland,
              topInset >= Self.dynamicIslandMinInset,
              screen.width > 0, screen.height > screen.width, screen.width < 1000 else {
            return nil
        }
        let sideMargin = max(60.0, (screen.width - 224.0) / 2.0)
        let width = max(0.0, screen.width - sideMargin * 2.0)
        guard width > 0 else { return nil }
        return Rect(x: sideMargin, y: 0, width: width, height: min(topInset, 68.0))
    }
}

struct ScreenshotCompanion: Sendable {
    let identity: String
    let bundleID: String
    let pokiPane: String
}

struct ScreenCapture: Sendable {
    let data: Data
    let companion: ScreenshotCompanion?
    let startedAt: Double
    let finishedAt: Double
}

public struct PreEncodedScreenshot: Sendable {
    public var width: Int
    public var quality: Double
    public var jpeg: Data
    public var thumbnail: Data?
    public init(width: Int, quality: Double, jpeg: Data, thumbnail: Data? = nil) {
        self.width = width
        self.quality = quality
        self.jpeg = jpeg
        self.thumbnail = thumbnail
    }
}

/// One read of the screen. Either part may be missing; `notes` says why.
public struct Reading: Sendable {
    public var elements: [Element] = []
    public var foreground: Foreground?
    public var png: Data?
    var screenshotCompanion: ScreenshotCompanion?
    var firstPictureStartedAt: Double?
    var firstPictureAt: Double?
    var treeAt: Double?
    public var notes: [String] = []
    public var ms = 0
    public var screenSize: ScreenSize?
    var preEncoded: PreEncodedScreenshot?
    var recoveringSnapshot = false

    fileprivate mutating func use(_ capture: ScreenCapture, preEncoded: PreEncodedScreenshot? = nil) {
        png = capture.data
        self.preEncoded = preEncoded
        screenshotCompanion = capture.companion
    }
}

private func reportsDisabled(_ enabled: String?) -> Bool {
    enabled == "false" || enabled == "0"
}

/// WDA's JSON source as a flat list of the elements worth listing: not the application root, with a
/// frame and something to say.
func flatten(_ root: JSON) -> [Element] {
    var out: [Element] = []
    var counter = 0
    func walk(_ node: JSON, _ depth: Int) {
        guard case .object = node else { return }
        counter += 1
        let place = counter
        let r = node["rect"]
        let frame = Rect(x: r?["x"]?.double ?? 0, y: r?["y"]?.double ?? 0, width: r?["width"]?.double ?? 0, height: r?["height"]?.double ?? 0)
        let visible = node["isVisible"]?.bool ?? true
        var index: Int?
        if depth > 0, visible, frame.width > 0, frame.height > 0 {
            let type = (node["type"]?.string ?? "Other").replacingOccurrences(of: "XCUIElementType", with: "")
            let name = node["name"]?.text
            index = out.count
            let enabledRaw = node["isEnabled"] ?? node["enabled"]
            out.append(Element(type: type, label: node["label"]?.text ?? name, value: node["value"]?.text, identifier: name, frame: frame, depth: depth, node: place, end: place,
                               enabled: (enabledRaw?.bool ?? true) && !reportsDisabled(enabledRaw?.text), selected: (node["isSelected"] ?? node["selected"])?.bool ?? false))
        }
        for child in node["children"]?.array ?? [] { walk(child, depth + 1) }
        if let index { out[index].end = counter }
    }
    walk(root, 0)
    return out
}

/// WDA's XML source (`<AppiumAUT><XCUIElementTypeApplication …><XCUIElementTypeButton name label
/// value x y width height …/>…`) as the same flat list. The wrapper element is not counted.
func flattenXML(_ data: Data) -> (elements: [Element], root: (label: String?, name: String?))? {
    if let fast = flattenXMLFast(data) { return fast }
    return flattenXMLFoundation(data)
}

private func flattenXMLFoundation(_ data: Data) -> (elements: [Element], root: (label: String?, name: String?))? {
    final class Walker: NSObject, XMLParserDelegate {
        var out: [Element] = []
        var counter = 0
        var open: [Int?] = []
        var depth = -1
        var root: (label: String?, name: String?) = (nil, nil)
        var failed = false
        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
            guard name != "AppiumAUT" else { return }
            depth += 1
            counter += 1
            let place = counter
            let frame = Rect(x: Double(attributes["x"] ?? "") ?? 0, y: Double(attributes["y"] ?? "") ?? 0, width: Double(attributes["width"] ?? "") ?? 0, height: Double(attributes["height"] ?? "") ?? 0)
            let visible = attributes["visible"].map { $0 == "true" } ?? true
            if depth == 0 { root = (attributes["label"], attributes["name"]) }
            var index: Int?
            if depth > 0, visible, frame.width > 0, frame.height > 0 {
                let type = name.replacingOccurrences(of: "XCUIElementType", with: "")
                let id = attributes["name"]
                index = out.count
                out.append(Element(type: type, label: attributes["label"] ?? id, value: attributes["value"], identifier: id, frame: frame, depth: depth, node: place, end: place,
                                   enabled: !reportsDisabled(attributes["enabled"]), selected: attributes["selected"] == "true"))
            }
            open.append(index)
        }
        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            guard name != "AppiumAUT" else { return }
            if let index = open.removeLast() { out[index].end = counter }
            depth -= 1
        }
        func parser(_ parser: XMLParser, parseErrorOccurred error: Error) { failed = true }
    }
    let walker = Walker()
    let parser = XMLParser(data: data)
    parser.delegate = walker
    parser.parse()
    guard !walker.failed || !walker.out.isEmpty else { return nil }
    return (walker.out, walker.root)
}

/// Fast single-pass UTF-8 scanner for WDA/in-process accessibility XML. Falls back to `XMLParser`
/// on comments, DTDs, CDATA, unknown entities, or malformed input.
private func flattenXMLFast(_ data: Data) -> (elements: [Element], root: (label: String?, name: String?))? {
    data.withUnsafeBytes { raw -> (elements: [Element], root: (label: String?, name: String?))? in
        let buf = raw.bindMemory(to: UInt8.self)
        let n = buf.count
        guard n > 0 else { return nil }

        @inline(__always) func isSpace(_ b: UInt8) -> Bool {
            b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D
        }
        @inline(__always) func equalsASCII(_ s: Int, _ e: Int, _ lit: StaticString) -> Bool {
            let len = lit.utf8CodeUnitCount
            guard e - s == len else { return false }
            return lit.withUTF8Buffer { lbuf in
                for k in 0..<len where buf[s + k] != lbuf[k] { return false }
                return true
            }
        }
        @inline(__always) func hasPrefixASCII(_ s: Int, _ e: Int, _ lit: StaticString) -> Bool {
            let len = lit.utf8CodeUnitCount
            guard e - s >= len else { return false }
            return lit.withUTF8Buffer { lbuf in
                for k in 0..<len where buf[s + k] != lbuf[k] { return false }
                return true
            }
        }
        func sliceString(_ s: Int, _ e: Int) -> String {
            guard e > s else { return "" }
            return String(decoding: UnsafeBufferPointer(rebasing: buf[s..<e]), as: UTF8.self)
        }
        func parseDouble(_ s: Int, _ e: Int) -> Double {
            guard e > s else { return 0 }
            var idx = s
            var neg = false
            if buf[idx] == 0x2D { neg = true; idx += 1 }
            else if buf[idx] == 0x2B { idx += 1 }
            guard idx < e else { return 0 }
            var intPart: Int64 = 0
            var digits = 0
            while idx < e {
                let c = buf[idx]
                if c >= 0x30 && c <= 0x39 {
                    if digits < 15 { intPart = intPart * 10 + Int64(c - 0x30) }
                    digits += 1
                    idx += 1
                } else {
                    break
                }
            }
            if idx == e && digits > 0 && digits <= 15 {
                return neg ? -Double(intPart) : Double(intPart)
            }
            return Double(sliceString(s, e)) ?? 0
        }
        func unescapeAttr(_ s: Int, _ e: Int) -> String? {
            var hasAmp = false
            var k = s
            while k < e {
                if buf[k] == 0x26 { hasAmp = true; break }
                k += 1
            }
            if !hasAmp { return sliceString(s, e) }
            var out: [UInt8] = []
            out.reserveCapacity(e - s)
            var cur = s
            while cur < e {
                let b = buf[cur]
                if b != 0x26 {
                    out.append(b)
                    cur += 1
                    continue
                }
                var semi = cur + 1
                while semi < e && buf[semi] != 0x3B && semi - cur <= 12 { semi += 1 }
                guard semi < e && buf[semi] == 0x3B else { return nil }
                let es = cur + 1
                let ee = semi
                if equalsASCII(es, ee, "amp") { out.append(0x26) }
                else if equalsASCII(es, ee, "lt") { out.append(0x3C) }
                else if equalsASCII(es, ee, "gt") { out.append(0x3E) }
                else if equalsASCII(es, ee, "quot") { out.append(0x22) }
                else if equalsASCII(es, ee, "apos") { out.append(0x27) }
                else if ee > es + 1 && buf[es] == 0x23 { // &#...;
                    var cp: UInt32 = 0
                    var ok = true
                    if buf[es + 1] == 0x78 || buf[es + 1] == 0x58 { // hex
                        guard ee > es + 2 else { return nil }
                        for j in (es + 2)..<ee {
                            let c = buf[j]
                            let d: UInt32
                            if c >= 0x30 && c <= 0x39 { d = UInt32(c - 0x30) }
                            else if c >= 0x61 && c <= 0x66 { d = UInt32(c - 0x61 + 10) }
                            else if c >= 0x41 && c <= 0x46 { d = UInt32(c - 0x41 + 10) }
                            else { ok = false; break }
                            cp = (cp << 4) | d
                            if cp > 0x10FFFF { ok = false; break }
                        }
                    } else { // dec
                        for j in (es + 1)..<ee {
                            let c = buf[j]
                            guard c >= 0x30 && c <= 0x39 else { ok = false; break }
                            cp = cp * 10 + UInt32(c - 0x30)
                            if cp > 0x10FFFF { ok = false; break }
                        }
                    }
                    guard ok, let scalar = UnicodeScalar(cp) else { return nil }
                    for u in scalar.utf8 { out.append(u) }
                } else {
                    return nil
                }
                cur = semi + 1
            }
            return String(decoding: out, as: UTF8.self)
        }

        var out: [Element] = []
        out.reserveCapacity(max(32, n / 140))
        var open: [Int?] = []
        open.reserveCapacity(32)
        var counter = 0
        var depth = -1
        var root: (label: String?, name: String?) = (nil, nil)
        var sawElement = false
        var i = 0

        while i < n {
            // Find next '<'
            while i < n && buf[i] != 0x3C { i += 1 }
            if i >= n { break }
            i += 1 // past '<'
            guard i < n else { return nil }
            let next = buf[i]
            if next == 0x3F { // <? ... ?>
                i += 1
                var closed = false
                while i + 1 < n {
                    if buf[i] == 0x3F && buf[i + 1] == 0x3E { i += 2; closed = true; break }
                    i += 1
                }
                guard closed else { return nil }
                continue
            }
            if next == 0x21 { // <! (comment, CDATA, DOCTYPE) -> fallback to XMLParser
                return nil
            }
            if next == 0x2F { // </name>
                i += 1
                let nameStart = i
                while i < n && buf[i] != 0x3E && !isSpace(buf[i]) { i += 1 }
                let nameEnd = i
                while i < n && buf[i] != 0x3E { i += 1 }
                guard i < n else { return nil }
                i += 1 // past '>'
                if !equalsASCII(nameStart, nameEnd, "AppiumAUT") {
                    guard !open.isEmpty else { return nil }
                    if let index = open.removeLast() { out[index].end = counter }
                    depth -= 1
                }
                continue
            }

            // Start tag <name ...>
            let tagStart = i
            while i < n && !isSpace(buf[i]) && buf[i] != 0x2F && buf[i] != 0x3E { i += 1 }
            let tagEnd = i
            guard tagEnd > tagStart else { return nil }
            sawElement = true
            let isWrapper = equalsASCII(tagStart, tagEnd, "AppiumAUT")

            var x = 0.0, y = 0.0, w = 0.0, h = 0.0
            var visible = true
            var enabled = true
            var selected = false
            var attrLabel: String?
            var attrName: String?
            var attrValue: String?
            var selfClosing = false

            while i < n {
                while i < n && isSpace(buf[i]) { i += 1 }
                guard i < n else { return nil }
                let b = buf[i]
                if b == 0x3E { // '>'
                    i += 1
                    break
                }
                if b == 0x2F { // '/>'
                    guard i + 1 < n && buf[i + 1] == 0x3E else { return nil }
                    selfClosing = true
                    i += 2
                    break
                }
                let aStart = i
                while i < n && buf[i] != 0x3D && !isSpace(buf[i]) && buf[i] != 0x3E { i += 1 }
                let aEnd = i
                while i < n && isSpace(buf[i]) { i += 1 }
                guard i < n && buf[i] == 0x3D else { return nil }
                i += 1 // past '='
                while i < n && isSpace(buf[i]) { i += 1 }
                guard i < n && (buf[i] == 0x22 || buf[i] == 0x27) else { return nil }
                let quote = buf[i]
                i += 1
                let vStart = i
                while i < n && buf[i] != quote { i += 1 }
                guard i < n else { return nil }
                let vEnd = i
                i += 1 // past closing quote

                if !isWrapper {
                    let aLen = aEnd - aStart
                    if aLen == 1 {
                        if buf[aStart] == 0x78 { x = parseDouble(vStart, vEnd) } // x
                        else if buf[aStart] == 0x79 { y = parseDouble(vStart, vEnd) } // y
                    } else if aLen == 4 && equalsASCII(aStart, aEnd, "name") {
                        guard let s = unescapeAttr(vStart, vEnd) else { return nil }
                        attrName = s
                    } else if aLen == 5 {
                        if equalsASCII(aStart, aEnd, "width") { w = parseDouble(vStart, vEnd) }
                        else if equalsASCII(aStart, aEnd, "label") {
                            guard let s = unescapeAttr(vStart, vEnd) else { return nil }
                            attrLabel = s
                        } else if equalsASCII(aStart, aEnd, "value") {
                            guard let s = unescapeAttr(vStart, vEnd) else { return nil }
                            attrValue = s
                        }
                    } else if aLen == 6 && equalsASCII(aStart, aEnd, "height") {
                        h = parseDouble(vStart, vEnd)
                    } else if aLen == 7 {
                        if equalsASCII(aStart, aEnd, "visible") {
                            visible = equalsASCII(vStart, vEnd, "true")
                        } else if equalsASCII(aStart, aEnd, "enabled") {
                            enabled = !(equalsASCII(vStart, vEnd, "false") || equalsASCII(vStart, vEnd, "0"))
                        }
                    } else if aLen == 8 && equalsASCII(aStart, aEnd, "selected") {
                        selected = equalsASCII(vStart, vEnd, "true")
                    }
                }
            }

            if !isWrapper {
                depth += 1
                counter += 1
                let place = counter
                if depth == 0 { root = (attrLabel, attrName) }
                var index: Int?
                if depth > 0, visible, w > 0, h > 0 {
                    let typeStart = hasPrefixASCII(tagStart, tagEnd, "XCUIElementType") ? tagStart + 15 : tagStart
                    let type: String
                    if typeStart == tagStart {
                        let rawType = sliceString(tagStart, tagEnd)
                        type = rawType.contains("XCUIElementType") ? rawType.replacingOccurrences(of: "XCUIElementType", with: "") : rawType
                    } else {
                        type = sliceString(typeStart, tagEnd)
                    }
                    index = out.count
                    out.append(Element(type: type, label: attrLabel ?? attrName, value: attrValue, identifier: attrName,
                                       frame: Rect(x: x, y: y, width: w, height: h), depth: depth, node: place, end: place,
                                       enabled: enabled, selected: selected))
                }
                if selfClosing {
                    if let index { out[index].end = counter }
                    depth -= 1
                } else {
                    open.append(index)
                }
            }
        }
        guard sawElement, open.isEmpty else { return nil }
        return (out, root)
    }
}

private struct ListableKey: Hashable {
    let type: String
    let text: String
    let x: Int
    let y: Int
    let w: Int
    let h: Int
}

func listable(_ elements: [Element], _ size: ScreenSize, includeUnlabeledImages: Bool = false, includeEmptyFields: Bool = false, topSafeArea: TopSafeAreaGeometry? = nil) -> [Element] {
    // The same element twice (an app that mirrors a control into a second accessibility element at
    // the same place with the same text, seen in WeChat) is listed once.
    let layout = Layout(all: elements, screen: size)
    var seen = Set<ListableKey>()
    seen.reserveCapacity(min(elements.count, 128))
    var out: [Element] = []
    out.reserveCapacity(min(elements.count, 128))
    let maxW = size.width, maxH = size.height
    let islandCutout: Rect? = if let topSafeArea {
        topSafeArea.dynamicIslandRect(on: size)
    } else if maxW > 0, maxH > maxW, maxW < 1000 {
        Rect(x: maxW / 4, y: 0, width: maxW / 2, height: 64)
    } else {
        nil
    }
    for e in elements {
        let f = e.frame
        let hasText = e.hasText
        let image = !hasText && includeUnlabeledImages && e.type == "Image" && f.width >= 44 && f.height >= 44
        let emptyField = !hasText && includeEmptyFields && Computer.fieldTypes.contains(e.type) && e.enabled && f.width >= 20 && f.height >= 16
        guard hasText || image || emptyField || (e.type == "WebView" && f.height >= 40) else { continue }
        guard f.x + f.width > 0 && f.y + f.height > 0 && f.x < maxW && f.y < maxH else { continue }
        // The Dynamic Island (and Poki's Live Activity in it) is never listed: a tap there opens Poki.
        // Uses the host device's real top safe-area inset when available so top-left/top-right
        // navigation buttons stay listed while the center Dynamic Island pill is excluded.
        if layout.isOccludedByKeyboard(e) { continue }
        if let island = islandCutout {
            let centre = f.x + f.width / 2
            if f.y + f.height <= island.maxY, centre >= island.x, centre <= island.maxX { continue }
        }
        let key = ListableKey(type: e.type, text: hasText ? e.text : "", x: Int(f.x), y: Int(f.y), w: Int(f.width), h: Int(f.height))
        guard seen.insert(key).inserted else { continue }
        out.append(e)
    }
    return out
}

extension Runner {
    /// The source without visible, accessible, enabled and index: `visible` alone costs 2 s against 0.6 s
    /// for Settings; what is on screen is decided from the frames instead. `format` is "json" or "xml"
    /// (WDA's JSON adds each element's custom actions, one accessibility round trip per element).
    /// Read without a session: WDA serves `/source` and `/wda/activeAppInfo` outside one (queued on
    /// its main thread all the same), so a look never waits on a session open and a session ended
    /// after a slow action does not cost the next read anything. The settings (deadline, detection
    /// point, depth) live in WDA's process, set by the first session of the runner's life.
    /// `countsAsMiss: false` for a read given less time than a read may take.
    func tree(timeout: Double, format: String = "json", workspace: Bool = false, countsAsMiss: Bool = true,
              appAfterSource: Bool = false) async throws -> (elements: [Element], foreground: Foreground, screenSize: ScreenSize?) {
        let xml = format.lowercased() == "xml"
        await ensureSettings(timeout: min(timeout, 3))
        if let direct = try await runDirect(method: "GET", path: "/source", timeout: timeout, countsAsMiss: countsAsMiss, work: { try await $0.fetchDirectTree(timeout: timeout) }) {
            return (direct.elements, direct.foreground, direct.screenSize)
        }
        let started = now()
        async let source = raw("GET", "/source?format=\(xml ? "xml" : "json")&excluded_attributes=visible,accessible,enabled,index",
                               timeout: timeout, countsAsMiss: countsAsMiss)
        // The in-process source remembers the foreground it actually sampled. Asking first can
        // make it enumerate the foreground twice and leave the identity read queued before the tree.
        if appAfterSource { _ = try? await source }
        let appBudget = appAfterSource ? max(0.25, timeout - (now() - started)) : timeout
        async let app = appBudget > 0 ? try? raw("GET", "/wda/activeAppInfo", timeout: workspace ? appBudget : min(appBudget, 2),
                                                 countsAsMiss: countsAsMiss) : nil
        let appValue = await app
        let bundleID = appValue?["bundleId"]?.string.flatMap { $0.isEmpty ? nil : $0 }
        let appName = appValue?["name"]?.string.flatMap { $0.isEmpty ? nil : $0 }
        let pokiPane = appValue?["pokiPane"]?.string
        let sourceValue: JSON
        do { sourceValue = try await source } catch var error as RunnerError {
            // An app whose tree cannot be read is still the app in front (on the phone, WeChat's in-process
            // read: "Error getting main window kAXError"); without it the app read before stays in front.
            if bundleID != nil || appName != nil { error.foreground = Foreground(bundleID: bundleID, name: appName, pokiPane: pokiPane) }
            throw error
        }
        if xml {
            guard let text = sourceValue.string, let parsed = flattenXML(Data(text.utf8)) else {
                throw RunnerError(message: "the runner's XML tree could not be read", delivery: .notSent)
            }
            return (parsed.elements, Foreground(bundleID: bundleID, name: appName ?? parsed.root.label ?? parsed.root.name, pokiPane: pokiPane), nil)
        }
        let root = (try? sourceValue.string.map(JSON.parse)) ?? sourceValue
        let name = appName ?? root["label"]?.text ?? root["name"]?.text
        return (flatten(root), Foreground(bundleID: bundleID, name: name, pokiPane: pokiPane), nil)
    }

    static let pictureLagLimit = 0.6

    func screenshot(timeout: Double) async throws -> Data {
        try await captureScreen(timeout: timeout).data
    }

    func captureScreen(timeout: Double) async throws -> ScreenCapture {
        let startedAt = now()
        if let direct = try await runDirect(method: "GET", path: "/screenshot", timeout: timeout, work: { try await $0.fetchDirectScreenshot(timeout: timeout) }) {
            let finishedAt = now()
            let companion: ScreenshotCompanion?
            if let id = direct.companionIdentity, !id.isEmpty,
               let bundle = direct.companionBundleID, !bundle.isEmpty,
               let side = direct.companionPokiPane, side == "left" || side == "right" {
                companion = ScreenshotCompanion(identity: id, bundleID: bundle, pokiPane: side)
            } else {
                companion = nil
            }
            return ScreenCapture(data: direct.data, companion: companion, startedAt: startedAt, finishedAt: finishedAt)
        }
        let value = try await raw("GET", "/screenshot", timeout: timeout)
        let finishedAt = now()
        guard let base64 = value.string ?? value["image"]?.string,
              let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) else {
            throw RunnerError(message: "the runner sent no screenshot", delivery: .notSent)
        }
        if value.string != nil { return ScreenCapture(data: data, companion: nil, startedAt: startedAt, finishedAt: finishedAt) }
        guard let companion = value["companion"], let identity = companion["identity"]?.string, !identity.isEmpty,
              let bundle = companion["bundleId"]?.string, !bundle.isEmpty,
              let side = companion["pokiPane"]?.string, side == "left" || side == "right" else {
            throw RunnerError(message: "the screenshot did not identify the companion pane", delivery: .notSent)
        }
        return ScreenCapture(data: data, companion: ScreenshotCompanion(identity: identity, bundleID: bundle, pokiPane: side), startedAt: startedAt, finishedAt: finishedAt)
    }

    /// /wda/screen needs no session; a session's window size fails once the app it was opened on is gone.
    func screenSize(timeout: Double = 3) async throws -> ScreenSize {
        if let direct = try await runDirect(method: "GET", path: "/wda/screen", timeout: timeout, work: { try await $0.fetchDirectScreenSize(timeout: timeout) }) {
            return direct
        }
        let value = try await raw("GET", "/wda/screen", timeout: timeout)
        guard let w = value["screenSize"]?["width"]?.double, let h = value["screenSize"]?["height"]?.double else {
            throw RunnerError(message: "the runner did not say the screen size", delivery: .notSent)
        }
        return ScreenSize(width: w, height: h)
    }

    /// A held phone request is refused before the next snapshot can even start. Ordinary
    /// transient refusals, transport failures and permission errors keep their own handling.
    func stalledSnapshot(_ error: Error) -> Bool {
        guard let failure = error as? RunnerError else { return false }
        if failure.delivery == .unknown, transport is DirectAutomationTransport {
            return failure.message.contains("GET /source did not finish within") || failure.message.contains("did not answer GET /source within")
        }
        guard failure.delivery == .notSent else { return false }
        return failure.message.contains("not sent: the app in front has not answered an accessibility request")
            || failure.message.contains("not sent: the app in front has not answered GET /source")
            || failure.message.contains("no element tree: app_unresponsive:")
            || failure.message.contains("no element tree: accessibility_unresponsive:")
            || failure.message.contains("no element tree: front_app_unresponsive:")
    }

    /// /status runs outside the automation queue. Only after it drains, try one shallow
    /// snapshot. A screenshot taken alongside the failed request may predate the launch.
    func recoverSnapshot(started: Double, until: Double, format: String, expectedApp: String?, wantPicture: Bool) async -> Reading {
        let limited = SnapshotLimits(depth: 12, children: min(150, limits.value.children))
        nextLimits.value = limited
        let failed = Reading(notes: ["accessibility is busy or the current screen could not be confirmed. Call look again before acting. Do not repeat an unconfirmed action."], recoveringSnapshot: true)
        let idleBy = min(now() + 2.5, until - 0.7)
        while true {
            guard !PhoneOperationCancellation.stopped, until - now() > 0.6,
                  let status = try? await raw("GET", "/status", timeout: 0.25, countsAsMiss: false),
                  status["ready"]?.bool == true else { return failed }
            if status["busy"] == nil { break }
            guard now() < idleBy else { return failed }
            await sleep(seconds: min(0.15, idleBy - now()))
        }
        // A timed-out direct request leaves a stall until a queued operation answers.
        if busyWith != nil {
            guard (try? await screenSize(timeout: 0.4)) != nil, busyWith == nil else { return failed }
        }
        guard !PhoneOperationCancellation.stopped, until - now() > 0.6, hasSession else { return failed }
        await useLimits(limited)
        let budget = min(2, until - now() - 0.5)
        guard settingsApplied.value, limits.value == limited, budget > 0.1, !PhoneOperationCancellation.stopped,
              let snapshot = try? await tree(timeout: budget, format: format, countsAsMiss: false, appAfterSource: true),
              let bundle = snapshot.foreground.bundleID, !bundle.isEmpty, snapshot.foreground.pokiPane == nil,
              expectedApp == nil || bundle == expectedApp, !snapshot.elements.isEmpty else { return failed }
        let treeAt = now()
        lastForegroundBundleID.value = bundle
        var reading = Reading(elements: snapshot.elements, foreground: snapshot.foreground, treeAt: treeAt,
                              notes: ["accessibility recovered with \(limited.described); \(limited.caveat). Verify the target and field contents before sending. Never repeat an unconfirmed send."],
                              screenSize: snapshot.screenSize,
                              recoveringSnapshot: true)
        let left = min(1.5, until - now() - 0.5)
        if wantPicture, left > 0.1, !PhoneOperationCancellation.stopped,
           let fresh = try? await captureScreen(timeout: left), fresh.companion == nil, !fresh.data.isEmpty,
           fresh.startedAt >= treeAt, fresh.finishedAt - treeAt <= Self.pictureLagLimit {
            reading.use(fresh)
            reading.firstPictureStartedAt = fresh.startedAt
            reading.firstPictureAt = fresh.finishedAt
        } else if wantPicture {
            reading.notes.append("no fresh screenshot. Use the new element numbers only.")
        }
        reading.ms = Int(((now() - started) * 1000).rounded())
        return reading
    }

    /// The screenshot and the tree at the same time; each has its own deadline, and a part that fails
    /// is reported in `notes` instead of failing the read.
    /// `extra`: time past `timeout` that a shallow re-read may take when the full-depth read timed
    /// out (seen in the gym: a 1,500-cell screen timed out twice at 4 s and answered nothing, while
    /// the depth-12 read after came in 0.2 s; a shallow tree now beats 4 s of nothing).
    func read(timeout: Double, extra: Double = 0, wantPicture: Bool = true, format: String = "json", callEnds: Double? = nil,
              allowHostPicture: Bool = true, workspace: Bool = false, appAfterSource: Bool = false,
              preferLightTree: Bool = false, lightLimits: SnapshotLimits = .light, targetBundleID: String? = nil,
              preEncode: (@Sendable (Data) -> PreEncodedScreenshot?)? = nil) async -> Reading {
        let started = now()
        let pictureAt = LockedBox<Double?>(nil)
        // After a read that timed out, the next asks for fewer children / depth (a huge tree is what
        // takes long); heavy-list apps and the first read after an app launch start with a lightweight
        // tree (at most 300 children) so they never lock the foreground app's main thread for 7+ s.
        let effectiveBundle = targetBundleID ?? lastForegroundBundleID.value
        let isExplicitFastVoiceLight = preferLightTree && lightLimits == .fastVoice
        let shouldPreferLight = preferLightTree || SnapshotLimits.isHeavyListApp(effectiveBundle)
        let targetLight = preferLightTree ? lightLimits : SnapshotLimits.light
        var wanted = nextLimits.value
        if shouldPreferLight {
            let cappedDepth = min(wanted.depth, targetLight.depth)
            let cappedChildren = min(wanted.children, targetLight.children)
            if cappedDepth != wanted.depth || cappedChildren != wanted.children {
                wanted = SnapshotLimits(depth: cappedDepth, children: cappedChildren)
            }
        }
        if wanted != limits.value { await useLimits(wanted) }
        let readLimits = limits.value
        let initialTreeTimeout = (!workspace && readLimits.isFull) ? min(timeout, fullTreeTimeout) : timeout
        async let treePart: Result<(elements: [Element], foreground: Foreground, screenSize: ScreenSize?), Error> = {
            do {
                return .success(try await self.tree(timeout: initialTreeTimeout, format: format, workspace: workspace, appAfterSource: appAfterSource))
            } catch { return .failure(error) }
        }()
        async let picturePart: Result<(capture: ScreenCapture, preEncoded: PreEncodedScreenshot?), Error>? = wantPicture ? {
            do {
                let capture = try await self.captureScreen(timeout: timeout)
                pictureAt.value = now()
                // Pipeline JPEG downscale/encoding right here on the concurrent screenshot lane
                // while the accessibility tree read is still in flight.
                let encoded = preEncode?(capture.data)
                return .success((capture, encoded))
            } catch {
                pictureAt.value = now()
                return .failure(error)
            }
        }() : nil
        // A runner already busy when the read starts is likely to give no picture in time: the
        // host's own path starts now, beside the runner's, so the two are not in series (gym: a
        // wedged runner's call spent 4 s on the runner's screenshot and then 10 s on simctl).
        // Up to 6 s: a look under a wedged runner waited 18 s for it in the gym, and an answer at
        // 6 s with the picture and the runner's state keeps the model moving.
        let hostTimeNow = callEnds.map { Swift.max(1.5, Swift.min(6, $0 - now() - 0.5)) } ?? 6
        let hostEarly: Task<Data?, Never>? = wantPicture && allowHostPicture && busyWith != nil && screenshotFallback != nil
            ? Task { [fallback = screenshotFallback!] in (try? await withDeadline(hostTimeNow, "the host's screenshot") { await fallback() }) ?? nil }
            : nil
        var reading = Reading()
        var treeCame = false
        switch await treePart {
        case .success(let t): reading.elements = t.elements; reading.foreground = t.foreground; reading.screenSize = t.screenSize; treeCame = true
        case .failure(let e):
            reading.foreground = (e as? RunnerError)?.foreground
            var stalled = !workspace && stalledSnapshot(e)
            // A snapshot the runner refused at once (the app's main loop was busy for the moment:
            // "did not confirm its main run loop is responsive", a transition still running) is
            // asked for once more within the read's time. A timed-out one is not: the runner is
            // still serving it, and a second request would only queue behind it.
            let left = started + timeout - now()
            if !stalled, (e as? RunnerError)?.delivery == .notSent, left > 1.2 {
                await sleep(seconds: 0.3)
                do {
                    let again = try await self.tree(timeout: left - 0.4, format: format, workspace: workspace)
                    reading.elements = again.elements; reading.foreground = again.foreground; reading.screenSize = again.screenSize; treeCame = true
                    reading.notes.append("the element tree came on the second try (the first was refused: \(e))")
                } catch {
                    stalled = !workspace && stalledSnapshot(error)
                    reading.notes.append("no element tree: \(e); a second try within the read's time was refused too")
                }
            } else if !stalled, (extra > 2 || (started + timeout + extra - now()) > 1.5), readLimits.smaller != readLimits, "\(e)".contains("did not finish within") || "\(e)".contains("did not answer") {
                // Timed out: a smaller re-read within this call, once the runner is through with the
                // slow one (nothing is sent to a busy runner). Fewer children per element first: a
                // dense screen (1,500 cells side by side in the gym) is wide, not deep.
                let smaller = readLimits.smaller
                let retryUntil = max(started + timeout, now()) + extra
                reading.notes.append("no element tree (\(readLimits.isFull ? "full" : readLimits.described)): \(e)")
                if await waitUntilFree(timeout: min(3, retryUntil - now() - 1.5)) {
                    await useLimits(smaller)
                    if limits.value == smaller, let again = try? await self.tree(timeout: max(0.5, min(2, retryUntil - now() - 0.2)), format: format, workspace: workspace) {
                        reading.elements = again.elements; reading.foreground = again.foreground; reading.screenSize = again.screenSize; treeCame = true
                        reading.notes.removeLast()
                        reading.notes.append("the full tree timed out (\(e)), so it was read again with \(smaller.described) within this call; \(smaller.caveat)")
                    }
                }
                if !treeCame, !isExplicitFastVoiceLight { nextLimits.value = smaller }
            } else if !stalled {
                reading.notes.append("no element tree: \(e)")
            }
            if stalled {
                hostEarly?.cancel()
                _ = await picturePart
                let deadline = min(callEnds.map { $0 - 0.3 } ?? .infinity, max(started + timeout, now()) + extra)
                return await recoverSnapshot(started: started, until: deadline, format: format,
                                             expectedApp: targetBundleID ?? reading.foreground?.bundleID, wantPicture: wantPicture)
            }
        }
        let treeAt = now()
        if let observedBundle = reading.foreground?.bundleID, !observedBundle.isEmpty {
            lastForegroundBundleID.value = observedBundle
        }
        if treeCame {
            let noteSaysLimits = reading.notes.last?.contains("within this call") ?? false
            let read = limits.value
            if !read.isFull, !noteSaysLimits, !(shouldPreferLight && read == targetLight) {
                reading.notes.append("the tree was read with \(read.described) (the read before timed out with more); \(read.caveat)")
            }
            if treeAt - started < 1.5, !read.isFull, !isExplicitFastVoiceLight {
                nextLimits.value = read.larger.capped(for: reading.foreground?.bundleID ?? effectiveBundle)
            }
        } else if !isExplicitFastVoiceLight, let last = reading.notes.last, last.contains("did not finish within") || last.contains("did not answer") {
            nextLimits.value = readLimits.smaller
        }
        switch await picturePart {
        case .success(let pair)?:
            reading.use(pair.capture, preEncoded: pair.preEncoded)
            reading.firstPictureStartedAt = pair.capture.startedAt
            reading.firstPictureAt = pictureAt.value ?? pair.capture.finishedAt
        case .failure(let e)?:
            // The tree came (on a second try, from a runner that was busy or new) but the picture
            // taken beside the first try did not: the runner gives it now (seen in the gym). Else
            // the host's own path, apart from the runner, with up to 6 s of its own (simctl on a CI
            // simulator took over 2 s).
            let readLeft = started + timeout + extra - now()
            if treeCame, readLeft > 0.4, let again = try? await captureScreen(timeout: min(1.5, readLeft)) {
                reading.use(again)
                reading.firstPictureStartedAt = again.startedAt
                reading.firstPictureAt = again.finishedAt
                reading.notes.append("the screenshot came on the second try (the first: \(e))")
            } else if let early = hostEarly, let png = await early.value {
                reading.png = png
                reading.firstPictureAt = now()
                reading.notes.append("screenshot: taken apart from the runner, started beside its own (the runner gave none: \(e))")
            } else if allowHostPicture, let fallback = screenshotFallback {
                // The answer says what became of the host's path, so a missing picture can be traced.
                // The host's path gets the call's remaining time (up to 15 s; simctl took 6.4 s on a
                // loaded CI runner and 14 s under a restart), 6 s when the call's end is not known.
                let began = now()
                let hostTime = callEnds.map { Swift.max(1.5, Swift.min(15, $0 - now() - 0.5)) } ?? 6
                let hostResult: Result<Data?, Error>
                do { hostResult = .success(try await withDeadline(hostTime, "the host's screenshot") { await fallback() }) } catch { hostResult = .failure(error) }
                switch hostResult {
                case .success(let png?):
                    reading.png = png
                    reading.firstPictureStartedAt = began
                    reading.firstPictureAt = now()
                    reading.notes.append("screenshot: taken apart from the runner (the runner gave none: \(e))")
                case .success(nil):
                    reading.notes.append("no screenshot: \(e); the host's own path gave none either (\(Int(((now() - began) * 1000).rounded())) ms)")
                case .failure(let hostError):
                    reading.notes.append("no screenshot: \(e); \(hostError)")
                }
            } else {
                reading.notes.append("no screenshot: \(e); the host has no path of its own to the screen")
            }
        case nil: break
        }
        // The tree and the picture are one moment: when the tree came well after the picture (a slow
        // snapshot while the screen moved on), the picture is taken again so the frames and the
        // pixels agree (seen on the phone: a tree of the inside of a chat with a picture of the list).
        if treeCame, reading.png != nil, let at = pictureAt.value, treeAt - at > Self.pictureLagLimit, started + timeout - now() > 0.4 {
            if let first = reading.png, let again = try? await captureScreen(timeout: min(1.5, started + timeout - now())) {
                reading.use(again)
                reading.firstPictureStartedAt = again.startedAt
                reading.firstPictureAt = again.finishedAt
                reading.notes.append("the picture was taken again after the tree, which came \(Int(((treeAt - at) * 1000).rounded())) ms later than the first picture")
                // The two pictures differ: the screen moved while the tree was read, so its frames
                // may be off; the model should go by text (scroll_to, numbers) rather than points.
                let before = PictureSketch(png: first), after = PictureSketch(png: again.data)
                if after.differs(from: before) {
                    let share = after.change(from: before).map { " (\(Int(($0.share * 100).rounded())) % of it)" } ?? ""
                    reading.notes.append("screen: moving\(share): the picture changed while the tree was read, so frames and points may be off; prefer scroll_to, wait_until and element numbers over [x, y] taps")
                }
            }
        }
        reading.ms = Int(((now() - started) * 1000).rounded())
        if treeCame { reading.treeAt = treeAt }
        return reading
    }
}
