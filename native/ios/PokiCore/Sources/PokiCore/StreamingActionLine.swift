import Foundation

/// Stream deduplication guard and single-line incremental action parser,
/// adapted from Freefall's `brain/stream_guard.py` and `commands.py` (MIT License).
public struct StreamDelta: Equatable, Sendable {
    public let text: String
    public let offset: Int?
    public let attempt: Int

    public init(text: String, offset: Int? = nil, attempt: Int = 0) {
        self.text = text
        self.offset = offset
        self.attempt = attempt
    }
}

public struct StreamTextGuard: Sendable {
    public static let maxPending = 256

    public private(set) var emittedText: String = ""
    public private(set) var attempt: Int = 0
    public private(set) var repeats: Int = 0
    public private(set) var reordered: Int = 0
    public private(set) var restarts: Int = 0
    public private(set) var diverged: String?

    private var got: [Character] = []
    private var emitted: [Character] = []
    private var pending: [Int: [Character]] = [:]

    public var missingCount: Int { pending.count }

    public init() {}

    public mutating func feed(_ delta: StreamDelta) -> String {
        guard diverged == nil else { return "" }
        let chars = Array(delta.text)
        guard let offset = delta.offset else {
            got.append(contentsOf: chars)
            return emitNew()
        }
        if delta.attempt < attempt {
            repeats += 1
            return ""
        }
        if delta.attempt > attempt {
            attempt = delta.attempt
            restarts += 1
            got.removeAll(keepingCapacity: true)
            pending.removeAll(keepingCapacity: true)
        }
        guard offset >= 0 else {
            return stop("a chunk with a negative offset")
        }
        let end = offset + chars.count
        let have = got.count
        if end <= have {
            if Array(got[offset..<end]) != chars {
                return stop("the same part of the reply arrived with different text")
            }
            repeats += 1
            return ""
        }
        if offset > have {
            if let existing = pending[offset] {
                if existing != chars {
                    return stop("the same part of the reply arrived with different text")
                }
                repeats += 1
                return ""
            }
            if pending.count >= Self.maxPending {
                return stop("too many chunks out of order")
            }
            pending[offset] = chars
            reordered += 1
            return ""
        }
        let overlap = have - offset
        if overlap > 0 && Array(got[offset..<have]) != Array(chars[0..<overlap]) {
            return stop("the same part of the reply arrived with different text")
        }
        got.append(contentsOf: chars[overlap...])
        drainPending()
        return emitNew()
    }

    public mutating func feed(_ text: String) -> String {
        feed(StreamDelta(text: text, offset: nil, attempt: attempt))
    }

    private mutating func drainPending() {
        while !pending.isEmpty {
            let have = got.count
            let ready = pending.keys.filter { $0 <= have }.sorted()
            guard !ready.isEmpty else { return }
            for offset in ready {
                guard let chars = pending.removeValue(forKey: offset) else { continue }
                let curHave = got.count
                let end = offset + chars.count
                if end <= curHave {
                    if Array(got[offset..<end]) != chars {
                        _ = stop("the same part of the reply arrived with different text")
                        return
                    }
                    continue
                }
                let overlap = curHave - offset
                if overlap > 0 && Array(got[offset..<curHave]) != Array(chars[0..<overlap]) {
                    _ = stop("the same part of the reply arrived with different text")
                    return
                }
                got.append(contentsOf: chars[overlap...])
            }
        }
    }

    private mutating func emitNew() -> String {
        guard diverged == nil else { return "" }
        let emittedCount = emitted.count
        if got.count <= emittedCount {
            if Array(emitted[0..<got.count]) != got {
                return stop("the model started its reply over with different lines")
            }
            return ""
        }
        if emittedCount > 0 && Array(got[0..<emittedCount]) != emitted {
            return stop("the model started its reply over with different lines")
        }
        let tail = got[emittedCount...]
        emitted = got
        emittedText = String(emitted)
        return String(tail)
    }

    private mutating func stop(_ reason: String) -> String {
        diverged = reason
        pending.removeAll()
        return ""
    }
}

public enum ParsedActionLine: Equatable, Sendable {
    case action(raw: String, doAction: JSON, targetDescription: String?)
    case done(raw: String, summary: String)
    case rejected(raw: String, reason: String)
}

public struct SingleLineActionParser: Sendable {
    public private(set) var doneSeen: Bool = false
    private var buffer: String = ""

    public init() {}

    public mutating func feed(_ chunk: String) -> [ParsedActionLine] {
        guard !doneSeen, !chunk.isEmpty else { return [] }
        buffer.append(chunk)
        var results: [ParsedActionLine] = []
        while let newline = buffer.firstIndex(of: "\n") {
            let rawLine = String(buffer[..<newline]).trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            buffer = String(buffer[buffer.index(after: newline)...])
            if let parsed = parseOne(rawLine) {
                results.append(parsed)
                if case .done = parsed {
                    doneSeen = true
                    buffer.removeAll()
                    break
                }
            }
        }
        return results
    }

    public mutating func flush() -> [ParsedActionLine] {
        guard !doneSeen else {
            buffer.removeAll()
            return []
        }
        let remaining = buffer.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
        buffer.removeAll()
        guard !remaining.isEmpty, let parsed = parseOne(remaining) else { return [] }
        if case .done = parsed { doneSeen = true }
        return [parsed]
    }

    private func parseOne(_ rawLine: String) -> ParsedActionLine? {
        var line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return nil }
        if line.hasPrefix("```") { return nil }

        // Strip optional list bullet or numbering prefix.
        if let bullet = line.range(of: #"^(?:[-*•>]+\s+|\d+[.)]\s+)"#, options: .regularExpression) {
            line = String(line[bullet.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
        if line.hasPrefix("`") && line.hasSuffix("`") && line.count >= 2 {
            line = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        }
        guard !line.isEmpty else { return nil }

        let parts = splitVerbAndRest(line)
        let verb = parts.verb.lowercased()
        let rest = parts.rest

        switch verb {
        case "done":
            if rest.isEmpty {
                return .done(raw: line, summary: "")
            }
            guard let summary = unquote(rest) else {
                return .rejected(raw: line, reason: "done summary must be quoted")
            }
            return .done(raw: line, summary: summary)

        case "back":
            guard rest.isEmpty else { return .rejected(raw: line, reason: "back takes no arguments") }
            return .action(raw: line, doAction: ["back": .bool(true)], targetDescription: nil)

        case "tap", "click":
            return parseTap(raw: line, rest: rest)

        case "swipe":
            return parseSwipe(raw: line, rest: rest)

        case "scroll":
            return parseScroll(raw: line, rest: rest)

        case "type":
            return parseType(raw: line, rest: rest)

        case "scroll_to":
            guard let text = unquote(rest), !text.isEmpty else {
                return .rejected(raw: line, reason: "scroll_to requires quoted text")
            }
            return .action(raw: line, doAction: ["scroll_to": .string(text)], targetDescription: nil)

        case "key":
            let normalized = rest.lowercased()
            let validKeys: Set<String> = ["return", "enter", "delete", "backspace", "tab", "space", "escape"]
            guard validKeys.contains(normalized) else {
                return .rejected(raw: line, reason: "unsupported key \(rest)")
            }
            return .action(raw: line, doAction: ["key": .string(normalized)], targetDescription: nil)

        case "button":
            let normalized = rest.lowercased()
            let validButtons: Set<String> = ["home", "volume_up", "volume_down"]
            guard validButtons.contains(normalized) else {
                return .rejected(raw: line, reason: "unsupported hardware button \(rest)")
            }
            return .action(raw: line, doAction: ["button": .string(normalized)], targetDescription: nil)

        case "launch":
            if let quoted = unquote(rest), !quoted.isEmpty {
                return .action(raw: line, doAction: ["launch": .string(quoted)], targetDescription: nil)
            }
            guard !rest.isEmpty, !rest.contains(where: \.isWhitespace) else {
                return .rejected(raw: line, reason: "launch requires a single bundle id or quoted app name")
            }
            return .action(raw: line, doAction: ["launch": .string(rest)], targetDescription: nil)

        case "wait":
            guard let ms = Int(rest), ms >= 0, ms <= 3000 else {
                return .rejected(raw: line, reason: "wait requires 0..3000 ms")
            }
            return .action(raw: line, doAction: ["wait": .number(Double(ms))], targetDescription: nil)

        default:
            return .rejected(raw: line, reason: "unknown action verb '\(verb)'")
        }
    }

    private func parseTap(raw: String, rest: String) -> ParsedActionLine {
        guard !rest.isEmpty else { return .rejected(raw: raw, reason: "tap requires a ref, x y, or @\"target\"") }
        if rest.hasPrefix("@") {
            let body = String(rest.dropFirst()).trimmingCharacters(in: .whitespaces)
            guard let target = unquote(body), !target.isEmpty else {
                return .rejected(raw: raw, reason: "tap @ target must be quoted")
            }
            return .action(raw: raw, doAction: ["tap": "@"], targetDescription: target)
        }
        if let quotedTarget = unquote(rest), !quotedTarget.isEmpty {
            return .action(raw: raw, doAction: ["tap": "@"], targetDescription: quotedTarget)
        }
        if let ref = parseSingleTapRef(rest) {
            return .action(raw: raw, doAction: ["tap": .number(Double(ref))], targetDescription: nil)
        }
        if let (x, y) = parseTapCoordinates(rest) {
            return .action(raw: raw, doAction: ["tap": .array([.number(x), .number(y)])], targetDescription: nil)
        }
        return .rejected(raw: raw, reason: "invalid tap target '\(rest)'")
    }

    private func parseSingleTapRef(_ rest: String) -> Int? {
        var cleaned = rest.trimmingCharacters(in: .whitespaces)
        let lower = cleaned.lowercased()
        if lower.hasPrefix("ref ") || lower.hasPrefix("ref:") || lower.hasPrefix("ref=") {
            cleaned = String(cleaned.dropFirst(4)).trimmingCharacters(in: .whitespaces)
        } else if cleaned.hasPrefix("#") {
            cleaned = String(cleaned.dropFirst()).trimmingCharacters(in: .whitespaces)
        } else if cleaned.hasPrefix("["), cleaned.hasSuffix("]"), cleaned.count >= 3 {
            let inside = String(cleaned.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
            if !inside.contains(",") && !inside.contains(where: \.isWhitespace) {
                cleaned = inside
            }
        }
        guard !cleaned.isEmpty,
              !cleaned.contains(where: \.isWhitespace),
              let ref = Int(cleaned),
              ref > 0 else {
            return nil
        }
        return ref
    }

    private func parseTapCoordinates(_ rest: String) -> (Double, Double)? {
        var body = rest.trimmingCharacters(in: .whitespaces)
        if (body.hasPrefix("(") && body.hasSuffix(")")) || (body.hasPrefix("[") && body.hasSuffix("]")) {
            body = String(body.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        }
        let rawTokens = body
            .replacingOccurrences(of: ",", with: " ")
            .replacingOccurrences(of: "，", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        guard rawTokens.count == 2 else { return nil }
        func stripAxisPrefix(_ token: String, axis: Character) -> String {
            let lower = token.lowercased()
            if lower.hasPrefix("\(axis)=") || lower.hasPrefix("\(axis):") {
                return String(token.dropFirst(2))
            }
            return token
        }
        let xToken = stripAxisPrefix(rawTokens[0], axis: "x")
        let yToken = stripAxisPrefix(rawTokens[1], axis: "y")
        guard let x = Double(xToken), let y = Double(yToken),
              x.isFinite, y.isFinite, x >= 0, y >= 0 else {
            return nil
        }
        return (x, y)
    }

    private func parseSwipe(raw: String, rest: String) -> ParsedActionLine {
        let tokens = rest.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard let direction = tokens.first, ["up", "down", "left", "right"].contains(direction) else {
            return .rejected(raw: raw, reason: "swipe requires up, down, left, or right")
        }
        if tokens.count == 1 {
            return .action(raw: raw, doAction: ["swipe": .string(direction)], targetDescription: nil)
        }
        if tokens.count == 2, ["short", "long", "scroll"].contains(tokens[1]) {
            return .action(raw: raw, doAction: ["swipe": ["direction": .string(direction), "distance": .string(tokens[1])]], targetDescription: nil)
        }
        return .rejected(raw: raw, reason: "invalid swipe arguments '\(rest)'")
    }

    private func parseScroll(raw: String, rest: String) -> ParsedActionLine {
        let tokens = rest.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard let dir = tokens.first, dir == "down" || dir == "up" else {
            return .rejected(raw: raw, reason: "scroll requires down or up")
        }
        let swipeDir = dir == "down" ? "up" : "down"
        if tokens.count == 1 {
            return .action(raw: raw, doAction: ["swipe": ["direction": .string(swipeDir), "distance": .string("scroll")]], targetDescription: nil)
        }
        if tokens.count == 2, ["short", "long", "scroll"].contains(tokens[1]) {
            return .action(raw: raw, doAction: ["swipe": ["direction": .string(swipeDir), "distance": .string(tokens[1])]], targetDescription: nil)
        }
        return .rejected(raw: raw, reason: "invalid scroll arguments '\(rest)'")
    }

    private func parseType(raw: String, rest: String) -> ParsedActionLine {
        guard let (text, remainder) = extractLeadingQuoted(rest), !text.isEmpty, text.count <= 2000 else {
            return .rejected(raw: raw, reason: "type requires quoted text (1..2000 chars)")
        }
        let tail = remainder.trimmingCharacters(in: .whitespaces)
        if tail.isEmpty {
            return .action(raw: raw, doAction: ["type": .string(text)], targetDescription: nil)
        }
        let lowerTail = tail.lowercased()
        if lowerTail.hasPrefix("ref ") {
            let numStr = String(tail.dropFirst(4)).trimmingCharacters(in: .whitespaces)
            guard let ref = Int(numStr), ref > 0 else {
                return .rejected(raw: raw, reason: "invalid type ref '\(numStr)'")
            }
            return .action(raw: raw, doAction: ["type": .string(text), "ref": .number(Double(ref))], targetDescription: nil)
        }
        if lowerTail.hasPrefix("into @") {
            let targetPart = String(tail.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            guard let target = unquote(targetPart), !target.isEmpty else {
                return .rejected(raw: raw, reason: "type into @ target must be quoted")
            }
            return .action(raw: raw, doAction: ["type": .string(text), "ref": "@"], targetDescription: target)
        }
        return .rejected(raw: raw, reason: "unexpected trailing arguments '\(tail)'")
    }

    private func splitVerbAndRest(_ line: String) -> (verb: String, rest: String) {
        if let space = line.firstIndex(where: \.isWhitespace) {
            let verb = String(line[..<space])
            let rest = String(line[space...]).trimmingCharacters(in: .whitespaces)
            return (verb, rest)
        }
        return (line, "")
    }

    private func unquote(_ s: String) -> String? {
        let trimmed = s.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 2 else { return nil }
        let first = trimmed.first!
        let last = trimmed.last!
        guard (first == "\"" && last == "\"") || (first == "'" && last == "'") || (first == "“" && last == "”") else {
            return nil
        }
        return unescape(String(trimmed.dropFirst().dropLast()))
    }

    private func extractLeadingQuoted(_ s: String) -> (String, String)? {
        let trimmed = s.trimmingCharacters(in: .whitespaces)
        guard let quote = trimmed.first, quote == "\"" || quote == "'" || quote == "“" else { return nil }
        let closing: Character = quote == "“" ? "”" : quote
        var idx = trimmed.index(after: trimmed.startIndex)
        var escaped = false
        var out = ""
        while idx < trimmed.endIndex {
            let ch = trimmed[idx]
            if escaped {
                switch ch {
                case "n": out.append("\n")
                case "t": out.append("\t")
                default: out.append(ch)
                }
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == closing {
                let remainder = String(trimmed[trimmed.index(after: idx)...])
                return (out, remainder)
            } else {
                out.append(ch)
            }
            idx = trimmed.index(after: idx)
        }
        return nil
    }

    private func unescape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }
}
