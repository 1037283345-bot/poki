import PokiCore
import UIKit

/// Shortcuts owns one daily trigger per local minute. Poki alone resolves which tasks are due.
@MainActor
final class DailyTaskAutomation {
    private let tasks: DailyTask
    private let revision: UUID
    private let hour: Int
    private let minute: Int
    private var time: String { String(format: "%02d:%02d", hour, minute) }
    var configured: Bool { tasks.hasAutomation(hour: hour, minute: minute) }

    static func start(_ plan: DailyTask.Plan) async throws {
        let setup = try DailyTaskAutomation(plan, tasks: .shared)
        guard !setup.configured else { return }
        guard let app = AskPoki.app, let chat = AskPoki.chat, app.sessionOn,
              !FirstRun.isDue(), !InProcessWDA.automationDeclined else { throw DailyTask.WakeError.session }
        guard await chat.prepareForDailyTask(), app.readyForDailyTask,
              AskPoki.liveSessionID == nil, SessionStore.shared.activeSessionID == nil,
              UIApplication.shared.applicationState == .active else { throw DailyTask.WakeError.busy }
        try Task.checkCancellation()
        try chat.startShortcutSetup(setup)
        PokiEntry.shared.ask(.show)
    }

    init(_ plan: DailyTask.Plan, tasks: DailyTask) throws {
        self.tasks = tasks
        revision = plan.noticeID
        hour = plan.hour
        minute = plan.minute
        try validate()
    }

    func validate() throws {
        try Task.checkCancellation()
        guard tasks.isAvailable else { throw DailyTask.WakeError.unavailable }
        guard tasks.plans.contains(where: { $0.noticeID == revision && $0.isEnabled && $0.hour == hour && $0.minute == minute })
        else { throw DailyTask.WakeError.changed }
    }

    var request: String {
        AppLocalization.text(LocalizedStringResource("Set up a daily Shortcuts automation for \(time).", table: "Entry"))
    }

    var name: String {
        AppLocalization.text(LocalizedStringResource("Set Up Daily Automation", table: "Entry"))
    }

    func message(success: Bool) -> String {
        success ? AppLocalization.text(LocalizedStringResource("Daily automation set up for \(time).", table: "Entry"))
                : AppLocalization.text(LocalizedStringResource("Could not verify the daily automation for \(time).", table: "Entry"))
    }

    private static let actions = ["Run Due Poki Tasks", "执行到点的 Poki 任务", "執行到點的 Poki 任務"]
    private static let automation = ["Automation", "Automations", "自动化", "自動化"]
    private static let trigger = ["Time of Day", "特定时间", "特定時間"]
    private static let daily = ["Daily", "Every Day", "每天", "每日"]
    private static let library = ["Library", "资料库", "資料庫"]
    private static let all = ["All Shortcuts", "所有快捷指令", "所有捷徑"]
    private static let empty = ["No Automations", "无自动化", "沒有自動化", "沒有自動化操作"]

    enum Failure: Error { case unverified, authorization, locked, owner }

    struct Recovery {
        let progress: String
        let controls: [Int: String]
        let image: Data?
    }

    private enum Phase: String {
        case opening, welcome, library, list, created, triggers, editor, expanded, wheels, closed
        case search, results, filtered, added, saving, reopened, verifying
    }

    private enum Step {
        case send([String: Any], Phase)
        case wait
        case verified

        static func tap(_ ref: Int, _ next: Phase) -> Step { .send(["tap": ref], next) }
    }

    @MainActor private struct Page {
        let elements: [Int: Element]
        var controls: [Element] { Array(elements.values) }

        func unique(_ matches: (Element) -> Bool) -> Int? {
            let refs = elements.filter { matches($0.value) }
            guard refs.count == 1, let item = refs.first, item.value.enabled else { return nil }
            return item.key
        }

        func contains(_ parent: Element, _ item: Element) -> Bool {
            parent.node < item.node && item.node <= parent.end
        }

        var title: String {
            guard let ref = unique({ $0.type == "NavigationBar" }), let bar = elements[ref] else { return "" }
            return (bar.identifier ?? bar.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        }

        func button(_ labels: [String]) -> Int? {
            unique { $0.type == "Button" && labels.contains($0.label ?? "") }
        }

        // Collapse a numbered cell/button and its text into one target. A disabled row stays disabled.
        func choice(_ labels: [String], types: [String] = ["Button", "Cell", "StaticText"]) -> Int? {
            unique { item in
                types.contains(item.type) && labels.contains(item.text) && item.identifier != "BackButton"
                    && !controls.contains { ["NavigationBar", "Button", "Cell", "Switch"].contains($0.type) && contains($0, item) }
            }
        }

        var back: Int? { unique { $0.type == "Button" && $0.identifier == "BackButton" } }
        var date: Int? { unique { $0.type == "Button" && $0.identifier == "dateComponentsPicker" } }
        var expand: Int? { button(["Expand", "展开", "展開"]) }
        var search: Int? { unique { $0.type == "SearchField" } }
        var searching: Bool { search != nil && button(["Cancel", "取消"]) != nil }
        var create: Int? {
            unique { $0.type == "Button" && $0.identifier == "main.button.newshortcut"
                && ["New Shortcut", "新建快捷指令", "新增捷徑"].contains($0.label ?? "") }
        }
        var isList: Bool { automation.contains(title) && date == nil && !searching }
        var isEditor: Bool { date != nil && !searching && controls.contains { $0.identifier == "editor" } }

        var hasAction: Bool {
            guard isEditor, let root = unique({ $0.identifier == "editor" }), let editor = elements[root],
                  !controls.contains(where: { $0.identifier?.contains("RunDailyTaskIntent.") == true }),
                  let ref = unique({ $0.type == "Other" && actions.contains($0.text) && contains(editor, $0) }),
                  let row = elements[ref] else { return false }
            return unique { $0.type == "StaticText" && $0.text == row.text && contains(row, $0) } != nil
        }

        var dailyEnabled: Bool {
            guard isEditor, let root = unique({ $0.identifier == "editor" }), let editor = elements[root],
                  unique({ $0.type == "Button" && trigger.contains($0.text) && contains(editor, $0) }) != nil,
                  unique({ $0.type == "Button" && daily.contains($0.text) && contains(editor, $0) }) != nil,
                  let toggle = unique({ $0.type == "Switch" && automation.contains($0.label ?? "") && contains(editor, $0) }),
                  elements[toggle]?.value == "1" else { return false }
            let locks = ["Allow Running When Locked", "Run While Locked", "锁定时允许运行", "锁屏时运行", "鎖定時允許執行"]
            return !controls.contains {
                ($0.type == "Switch" && locks.contains($0.label ?? "") && $0.value != "1")
                    || (["Run After Confirmation", "确认后运行", "確認後執行"].contains($0.text) && $0.selected)
            }
        }
    }

    private var phase = Phase.opening
    private var scrollingUp = false
    private var previousRows: [String]?
    private var previousWheels: [String]?
    private var wheelMoves = 0
    private var attemptedCreation = false
    private var addedAction = false

    func run(tool: @MainActor (String, String) async -> PokiCore.ToolAnswer,
             recover: @MainActor (Recovery) async -> Int?) async throws {
        try validate()
        guard !configured else { return }
        var action: [String: Any]? = ["launch": "com.apple.shortcuts"]
        var misses = 0
        var asked = false
        var proposal: (ref: Int, element: Element)?
        while true {
            try validate()
            var args: [String: Any] = ["full": true, "picture": true]
            if let action {
                args["actions"] = [action]
                args["intent"] = request
            }
            let json = try JSONSerialization.data(withJSONObject: args)
            let reply = await tool(action == nil ? "look" : "do", String(decoding: json, as: UTF8.self))
            let listSwipe = phase != .wheels && action?["swipe"] != nil
            action = nil
            try validate()
            if reply.automationAuthorizationDeclined { throw Failure.authorization }
            if reply.manualUnlockRequired { throw Failure.locked }
            if reply.waitingForOwner || reply.readApp == "com.apple.springboard"
                || reply.numberedScreen?.bundleID == "com.apple.springboard"
                || reply.numberedScreen?.elements.values.contains(where: { $0.type == "Alert" }) == true
                || reply.text.localizedCaseInsensitiveContains("a system alert is in front") { throw Failure.owner }

            if reply.isError {
                let header = reply.text.split(separator: "\n").prefix { !$0.hasPrefix("elements (") }
                if header.contains(where: {
                    $0.contains("the owner declined on the phone") || $0.contains("approval_required")
                        || $0.contains("the approval request ended unanswered")
                }) { throw Failure.owner }
                if listSwipe { throw Failure.unverified }
            }

            // A delivered gesture may have lost its screenshot. Only a new read can authorize the next input.
            if !reply.isError, !reply.runnerStarting, let read = reply.numberedScreen, read.bundleID == "com.apple.shortcuts" {
                let page = Page(elements: read.elements.filter { !$0.value.fromPicture })
                let step = try next(page)
                switch step {
                case .verified:
                    try tasks.markAutomationConfigured(hour: hour, minute: minute)
                    return
                case let .send(input, destination):
                    action = input
                    phase = destination
                    proposal = nil
                    misses = 0
                    continue
                case .wait:
                    if let selected = proposal {
                        guard page.elements[selected.ref] == selected.element,
                              let destination = alternatives(page)[selected.ref] else { throw Failure.unverified }
                        action = ["tap": selected.ref]
                        phase = destination
                        proposal = nil
                        misses = 0
                        continue
                    }
                    if misses >= retryLimit, !asked {
                        asked = true
                        let options = alternatives(page)
                        var controls: [Int: String] = [:]
                        for (ref, next) in options {
                            guard let item = page.elements[ref] else { continue }
                            controls[ref] = "\(item.type) \(item.text) → \(next.rawValue)"
                        }
                        let issue = Recovery(progress: "\(phase.rawValue) at \(time)", controls: controls, image: reply.jpeg)
                        guard let ref = await recover(issue) else { throw Failure.unverified }
                        if ref != 0 {
                            guard options[ref] != nil, let element = page.elements[ref] else { throw Failure.unverified }
                            proposal = (ref, element)
                        }
                        misses = 0
                        continue
                    }
                }
            }
            guard misses < retryLimit else { throw Failure.unverified }
            misses += 1
            try await Task.sleep(for: .milliseconds(phase == .results || phase == .filtered ? 500 : 250))
        }
    }

    private var retryLimit: Int { phase == .results || phase == .filtered ? 16 : 4 }

    private func alternatives(_ page: Page) -> [Int: Phase] {
        guard !page.isList, !page.controls.contains(where: { ["Menu", "MenuItem"].contains($0.type) })
        else { return [:] }
        var options: [Int: Phase] = [:]
        func offer(_ labels: [String], _ types: [String], _ next: Phase) {
            if let ref = page.choice(labels, types: types) { options[ref] = next }
        }
        switch phase {
        case .opening, .welcome, .library:
            if Self.library.contains(page.title) {
                offer(Self.automation, ["Cell", "StaticText", "Other"], .list)
            } else if Self.all.contains(page.title) {
                offer(Self.library, ["Button", "Cell"], .library)
            } else if page.date == nil {
                offer(Self.automation, ["Tab", "Button"], .list)
            }
        case .created, .triggers:
            guard page.date == nil, !Self.library.contains(page.title), !Self.all.contains(page.title),
                  !page.controls.contains(where: { $0.type == "Switch" }) else { break }
            offer(Self.trigger, ["Other"], .editor)
            if phase == .created { offer(Self.automation, ["Other"], .triggers) }
        case .results, .filtered:
            guard let search = page.search, let value = page.elements[search]?.value,
                  ["Poki", "Poki, \u{FFFC}"].contains(value) else { break }
            offer(Self.actions, ["StaticText", "Other"], .added)
            if phase == .results, value == "Poki" { offer(["Poki"], ["Button", "Cell"], .filtered) }
        case .editor, .expanded, .closed:
            if page.isEditor && page.dailyEnabled && !page.hasAction, let date = page.date,
               matchesTime(page.elements[date]?.value ?? "") {
                offer(["Search", "搜索", "搜尋"], ["Button", "TextField"], .search)
            }
        default: break
        }
        return options
    }

    // Back also saves a draft. Only leave the unchanged trigger and single action verified on a previous run.
    private func savedEditorBack(_ page: Page) -> Int? {
        guard Self.actions.contains(page.title), page.hasAction, page.dailyEnabled,
              let date = page.date, let value = page.elements[date]?.value, let slot = clockTime(value),
              tasks.hasAutomation(hour: slot.hour, minute: slot.minute),
              let root = page.unique({ $0.identifier == "editor" }), let editor = page.elements[root],
              page.controls.filter({ $0.type == "Button" && page.contains(editor, $0)
                  && ["Remove Action", "移除操作", "移除動作"].contains($0.text) }).count == 2 else { return nil }
        for labels in [["Undo", "撤销", "還原"], ["Redo", "重做", "重作"]] {
            let buttons = page.controls.filter { $0.type == "Button" && labels.contains($0.text) }
            guard buttons.count == 1, buttons.first?.enabled == false else { return nil }
        }
        return page.back
    }

    private func next(_ page: Page) throws -> Step {
        guard !page.controls.contains(where: { ["Menu", "MenuItem"].contains($0.type) }) else { return .wait }
        switch phase {
        case .opening, .welcome, .library, .list, .saving:
            if phase == .opening, page.isEditor {
                guard let back = savedEditorBack(page) else { return .wait }
                return .tap(back, .list)
            }
            if phase == .opening, page.controls.contains(where: {
                $0.type == "StaticText" && ["“快捷指令”新功能", "What's New in Shortcuts", "What’s New in Shortcuts", "「捷徑」新功能"].contains($0.text)
            }), let ref = page.button(["Continue", "继续", "繼續"]) { return .tap(ref, .welcome) }
            if page.isList { return try scan(page) }
            if phase == .opening || phase == .welcome, Self.all.contains(page.title), let back = page.back { return .tap(back, .library) }
            if phase == .opening || phase == .welcome || phase == .library, Self.library.contains(page.title),
               let ref = page.button(Self.automation) { return .tap(ref, .list) }
            return .wait
        case .created, .triggers:
            guard !page.isList, page.date == nil, !Self.all.contains(page.title), !Self.library.contains(page.title),
                  !page.controls.contains(where: { $0.type == "Switch" }) else { return .wait }
            if let ref = page.choice(Self.trigger) { return .tap(ref, .editor) }
            if phase == .created, let ref = page.choice(Self.automation) { return .tap(ref, .triggers) }
            return .wait
        case .wheels:
            return try adjust(page)
        case .editor, .expanded, .closed, .added, .reopened, .verifying:
            guard page.isEditor, let date = page.date else { return .wait }
            let readOnly = phase == .reopened || phase == .verifying
            if phase == .added { addedAction = true }
            if readOnly || addedAction {
                guard page.hasAction else { return .wait }
            }
            if let expand = page.expand {
                guard phase != .expanded && phase != .verifying else { return .wait }
                return .tap(expand, readOnly ? .verifying : .expanded)
            }
            guard page.dailyEnabled else { return .wait }
            let correctTime = matchesTime(page.elements[date]?.value ?? "")
            if readOnly { return correctTime ? .verified : .wait }
            if page.hasAction {
                guard addedAction, correctTime, let back = page.back else { return .wait }
                previousRows = nil
                scrollingUp = false
                return .tap(back, .saving)
            }
            guard !addedAction, !page.controls.contains(where: { Self.actions.contains($0.text) }) else { return .wait }
            if !correctTime { return phase == .closed ? .wait : .tap(date, .wheels) }
            guard let search = page.search else { return .wait }
            return .tap(search, .search)
        case .search:
            guard page.searching, let ref = page.search else { return .wait }
            return .send(["type": "Poki", "ref": ref], .results)
        case .results, .filtered:
            guard let search = page.search, let value = page.elements[search]?.value,
                  value == "Poki" || value == "Poki, \u{FFFC}" else { return .wait }
            if let ref = page.choice(Self.actions, types: ["Cell", "Button"]) { return .tap(ref, .added) }
            if phase == .results, value == "Poki", let ref = page.choice(["Poki"], types: ["StaticText"]) {
                return .tap(ref, .filtered)
            }
            return .wait
        }
    }

    private func scan(_ page: Page) throws -> Step {
        let rows = page.controls.filter { $0.type == "Switch" && $0.identifier != "Automation Toggle" && $0.label?.isEmpty == false }
        let matches = rows.filter { row in
            let parts = (row.label ?? "").components(separatedBy: CharacterSet(charactersIn: ",，、"))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            return parts.count == 3 && matchesTime(parts[0]) && Self.daily.contains(parts[1]) && Self.actions.contains(parts[2])
        }
        guard matches.count <= 1 else { throw Failure.unverified }
        if let row = matches.first {
            guard row.enabled, row.value == "1",
                  let ref = page.unique({ $0.type == "StaticText" && Self.actions.contains($0.text) && page.contains(row, $0) }),
                  let caption = page.elements[ref],
                  !page.controls.contains(where: { $0.type == "Switch" && page.contains(row, $0)
                      && ($0.frame.intersects(caption.frame) || $0.value == "0") }) else { throw Failure.unverified }
            return .tap(ref, .reopened)
        }
        let empty = rows.isEmpty && page.controls.contains { $0.type == "StaticText" && Self.empty.contains($0.text) }
        if !empty {
            guard !rows.isEmpty else { return .wait }
            let positions = rows.map { "\($0.key) \($0.frame)" }.sorted()
            if previousRows == positions {
                if scrollingUp { return try create(on: page) }
                scrollingUp = true
            }
            previousRows = positions
            return .send(["swipe": ["direction": scrollingUp ? "up" : "down", "distance": "scroll"]], phase)
        }
        return try create(on: page)
    }

    private func create(on page: Page) throws -> Step {
        guard phase != .saving, !attemptedCreation, let ref = page.create else { return .wait }
        attemptedCreation = true
        return .tap(ref, .created)
    }

    private func adjust(_ page: Page) throws -> Step {
        let wheels = page.elements.filter { $0.value.type == "PickerWheel" }.sorted { $0.value.frame.x < $1.value.frame.x }
        guard (2...3).contains(wheels.count), wheels.allSatisfy({ $0.value.enabled }) else { return .wait }
        let values = wheels.map { ($0.value.value ?? "").uppercased() }
        guard values != previousWheels else { return .wait }
        var numeric: [(ref: Int, value: Int)] = []
        var period: (ref: Int, pm: Bool)?
        for (wheel, text) in zip(wheels, values) {
            if ["AM", "PM", "上午", "下午"].contains(text) {
                period = (wheel.key, ["PM", "下午"].contains(text))
            } else {
                let parts = text.split { !$0.isNumber }
                guard parts.count == 1, let n = Int(parts[0]) else { return .wait }
                numeric.append((wheel.key, n))
            }
        }
        guard numeric.count == 2, (0..<60).contains(numeric[1].value),
              (period == nil ? 0...23 : 1...12).contains(numeric[0].value) else { return .wait }
        // Even one notch per verified read can traverse both full columns. Bound oscillation separately.
        guard wheelMoves < 2 * (60 + 24) else { throw Failure.unverified }
        let targets = [period == nil ? hour : (hour + 11) % 12 + 1, minute]
        for index in [0, 1] {
            let column = numeric[index]
            var delta = targets[index] - column.value
            if delta == 0 { continue }
            let range = index == 1 ? 60 : (period == nil ? 24 : 12)
            if abs(delta) > range / 2 { delta += delta > 0 ? -range : range }
            return move(column.ref, from: column.value, delta: delta, values: values)
        }
        if let period, period.pm != (hour >= 12) {
            previousWheels = values
            wheelMoves += 1
            return .send(["swipe": ["direction": period.pm ? "down" : "up", "in": period.ref]], .wheels)
        }
        if wheelMoves == 0 {
            return move(numeric[1].ref, from: minute, delta: minute == 59 ? -1 : 1, values: values)
        }
        guard let ref = page.unique({ $0.identifier == "PopoverDismissRegion" }) else { return .wait }
        return .tap(ref, .closed)
    }

    private func move(_ ref: Int, from value: Int, delta: Int, values: [String]) -> Step {
        previousWheels = values
        wheelMoves += 1
        let target = value + max(-2, min(2, delta))
        return .send(["adjust": ["ref": ref, "value": target]], .wheels)
    }

    private func matchesTime(_ string: String) -> Bool {
        guard let clock = clockTime(string) else { return false }
        return clock.hour == hour && clock.minute == minute
    }

    private func clockTime(_ string: String) -> (hour: Int, minute: Int)? {
        var value = string.uppercased().filter { !$0.isWhitespace }
        let period = ["AM", "PM", "上午", "下午"].first { value.hasPrefix($0) || value.hasSuffix($0) }
        if let period {
            if value.hasPrefix(period) { value.removeFirst(period.count) }
            else { value.removeLast(period.count) }
        }
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, (1...2).contains(parts[0].count), parts[1].count == 2,
              parts.allSatisfy({ $0.allSatisfy(\.isNumber) }),
              var hour = Int(parts[0]), let minute = Int(parts[1]) else { return nil }
        if let period {
            guard (1...12).contains(hour) else { return nil }
            hour = hour % 12 + (["PM", "下午"].contains(period) ? 12 : 0)
        }
        guard (0..<24).contains(hour), (0..<60).contains(minute) else { return nil }
        return (hour, minute)
    }
}
