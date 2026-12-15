#if DEBUG
import ActivityKit
import PokiCore
import SwiftUI

actor TeachingReader {
    private var generation: UInt64?
    private var trace: TeachingTrace
    private var entered = false

    init(bundle: String) { trace = TeachingTrace(bundle: bundle) }

    init(trace: TeachingTrace) { self.trace = trace }

    func pollWhileUnlocked(
        unlocked: @MainActor () -> Bool,
        read: (isolated TeachingReader) async -> TeachingTrace.Poll
    ) async -> TeachingTrace.Poll {
        let before = trace
        let result = await read(self)
        guard result != .interrupted else { return .interrupted }
        guard await unlocked() else {
            trace = before
            pause()
            return .paused
        }
        return result
    }

    func receive(_ nodes: [PKElementNode]?, second: Int) -> TeachingTrace.Poll {
        trace.receive(nodes, second: second)
    }

    func attach() -> Bool {
        let native = PKInProcess.shared()
        guard InProcessWDA.openThroughGate({ native.prepare() })["ok"] as? Bool == true else { return false }
        generation = native.generation()
        return true
    }

    func pause() { trace.finish() }

    #if POKI_LEARNING_LAB
    func history(apps: Set<String>, deadline: ContinuousClock.Instant) -> HistoryBridge.Read? {
        let native = PKInProcess.shared()
        guard !Task.isCancelled, ContinuousClock.now < deadline, native.generation() == generation,
              let app = native.frontApp()["bundleId"] as? String, apps.contains(app) else { return nil }
        var info: NSDictionary?
        guard !Task.isCancelled, ContinuousClock.now < deadline,
              let nodes = native.sourceSnapshot(&info, focused: nil, maxDepth: 32, maxChildren: 128, code: nil),
              info?["bundleId"] as? String == app, native.generation() == generation,
              !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
        return LocalHistorySample.reduce(nodes, app: app)
    }
    #endif

    func poll(start: ContinuousClock.Instant, until deadline: ContinuousClock.Instant) -> TeachingTrace.Poll {
        let native = PKInProcess.shared()
        guard !Task.isCancelled, ContinuousClock.now < deadline else { return .stopped }
        guard generation == native.generation(), let front = native.frontApp()["bundleId"] as? String,
              !front.isEmpty else { return trace.receive(nil, second: 0) }
        guard front == trace.bundle else {
            pause()
            return entered ? .leftTarget : .waiting
        }
        entered = true
        var info: NSDictionary?
        guard !Task.isCancelled, ContinuousClock.now < deadline else { return .stopped }
        let nodes = native.sourceSnapshot(&info, focused: nil, maxDepth: 32, maxChildren: 128, code: nil)
        guard info?["bundleId"] as? String == trace.bundle, generation == native.generation() else {
            return trace.receive(nil, second: 0)
        }
        guard !Task.isCancelled, ContinuousClock.now < deadline else { return .stopped }
        return receive(nodes, second: Int(start.duration(to: .now).components.seconds))
    }

    func finish() -> TeachingTrace {
        if generation == PKInProcess.shared().generation() { _ = PKInProcess.shared().close() }
        generation = nil
        trace.finish()
        return trace
    }
}

@MainActor
@Observable
final class TeachingSession {
    var job: Task<Void, Never>?
    var draft: TeachingTrace?
    var unavailable = false
    var deadline: Date?
    var denied = false
    var paused = false
    var samples = 0
    private var abandoned = false

    func start(bundle: String, model: AppModel, window: LearningWindow = .demonstration) {
        guard job == nil, !bundle.isEmpty, UIApplication.shared.applicationState == .active else { return }
        unavailable = false
        denied = false
        abandoned = false
        samples = 0
        paused = false
        draft = nil
        guard HistoryCapture.shared.keeps(bundle), !HistoryCapture.isNoise(bundle),
              bundle.lowercased() != "com.apple.springboard", !HistoryAppNames.isProcess(bundle),
              !HistoryCapture.isWeb(bundle), model.claimTeachingSession() else { unavailable = true; return }
        job = Task { [self] in
            defer { job = nil; deadline = nil; model.releaseTeachingSession() }
            let grant = LearningGrant()
            defer { grant.finish(success: !abandoned && draft != nil && draft?.interruption == nil) }
            guard await grant.request(window, stop: { [weak self] in
                self?.abandoned = true
                self?.job?.cancel()
            }), !Task.isCancelled else {
                denied = window.isLong
                return
            }
            let start = ContinuousClock.now
            let end = start.advanced(by: .seconds(window.rawValue))
            let date = Date.now.addingTimeInterval(Double(window.rawValue))
            let content = ActivityContent(state: TeachingActivity.ContentState(), staleDate: date)
            guard !Task.isCancelled, let activity = try? Activity.request(
                attributes: TeachingActivity(deadline: date), content: content, pushType: nil
            ) else { unavailable = true; return }
            deadline = date
            var lease = UIBackgroundTaskIdentifier.invalid
            @MainActor func endLease() {
                guard lease != .invalid else { return }
                UIApplication.shared.endBackgroundTask(lease)
                lease = .invalid
            }
            if !window.isLong {
                lease = UIApplication.shared.beginBackgroundTask(withName: "Teach Poki") { [weak self] in
                    self?.abandoned = true
                    self?.job?.cancel()
                    endLease()
                }
            }
            let reader = TeachingReader(bundle: bundle)
            if window.isLong || lease != .invalid, !Task.isCancelled, await reader.attach() {
                while !Task.isCancelled, ContinuousClock.now < end {
                    guard activity.activityState == .active, HistoryCapture.shared.keeps(bundle) else {
                        abandoned = true
                        break
                    }
                    if !UIApplication.shared.isProtectedDataAvailable || HistoryCapture.shared.screenOff {
                        guard window.isLong else { abandoned = true; break }
                        await reader.pause()
                        paused = true
                        try? await Task.sleep(until: min(end, .now.advanced(by: .seconds(15))), clock: .continuous)
                        continue
                    }
                    let result = await reader.pollWhileUnlocked(unlocked: {
                        UIApplication.shared.isProtectedDataAvailable && !HistoryCapture.shared.screenOff
                    }) { source in
                        source.poll(start: start, until: end)
                    }
                    guard HistoryCapture.shared.keeps(bundle), activity.activityState == .active else {
                        abandoned = true
                        break
                    }
                    if result == .paused {
                        guard window.isLong else { abandoned = true; break }
                        paused = true
                        continue
                    }
                    if result == .sampled {
                        samples += 1
                        grant.sampled()
                    }
                    paused = result == .waiting || result == .leftTarget
                    guard result == .waiting || result == .sampled || (window.isLong && result == .leftTarget) else { break }
                    try? await Task.sleep(until: min(end, .now.advanced(by: .milliseconds(window.interval))), clock: .continuous)
                }
            } else { unavailable = true }
            var result = await reader.finish()
            await activity.end(nil, dismissalPolicy: .immediate)
            endLease()
            if abandoned { result.interrupt(.system) }
            if !unavailable { draft = result }
        }
    }
}

struct TeachingSection: View {
    @Environment(AppModel.self) private var model
    @State private var session = TeachingSession()
    @State private var enabled = false
    @State private var bundle = ""
    @State private var name = ""
    @State private var failed = false
    @State private var saved: LocalizedStringKey?
    @State private var window = LearningWindow.demonstration
    @State private var memory = ""
    @State private var saveMemory = false

    var body: some View {
        @Bindable var session = session
        Section {
            Toggle("Let Poki learn", isOn: $enabled)
                .onChange(of: enabled) {
                    if !enabled { discard() }
                }
            if enabled {
                if session.job != nil {
                    if let date = session.deadline {
                        ProgressView(timerInterval: date.addingTimeInterval(-Double(window.rawValue))...date, countsDown: false)
                        Text(timerInterval: date.addingTimeInterval(-Double(window.rawValue))...date)
                        if session.paused { Text("Waiting for the chosen app").settingsFooter() }
                    } else {
                        ProgressView("Preparing to learn")
                    }
                    Button("Stop Recording", role: .destructive) { session.job?.cancel() }
                } else if let draft = Binding($session.draft) {
                    Label {
                        Text(verbatim: MemoryFormat.appName(draft.wrappedValue.bundle))
                    } icon: {
                        AppIconView(app: draft.wrappedValue.bundle, size: 26)
                    }
                    if draft.wrappedValue.interruption == .system {
                        Text("Learning ended early. Poki cleared the steps and saved nothing.").settingsFooter()
                    } else if draft.wrappedValue.interruption == .readFailed {
                        Text("Poki lost access to the screen and discarded the demonstration.").settingsFooter()
                    } else if draft.wrappedValue.interruption == .secureField {
                        Text("A password field appeared. Poki discarded the demonstration.").settingsFooter()
                    } else if draft.wrappedValue.interruption == .unsupportedChange {
                        Text("Poki stopped at an unsupported change. Discard this attempt and demonstrate a shorter task.").settingsFooter()
                    } else if draft.wrappedValue.changes.isEmpty {
                        Text("No supported changes found").settingsFooter()
                    } else {
                        Picker("Keep as", selection: $saveMemory) {
                            Text("Skill").tag(false)
                            Text("Memory").tag(true)
                        }.pickerStyle(.segmented).onChange(of: saveMemory) { failed = false }
                        if saveMemory {
                            TextField("What should Poki remember?", text: $memory, axis: .vertical)
                            Button("Save Memory") {
                                if SkillStore.shared.saveLearningNote(memory, app: bundle) {
                                    discard()
                                    saved = "Memory saved"
                                } else { failed = true }
                            }.disabled(memory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || memory.count > 300)
                            if failed { Text("Could not save this memory").settingsFooter() }
                        } else {
                            Text("Check each guess and remove any you don't want. Switches toggle from their current state.").settingsFooter()
                            ForEach(draft.changes) { $change in
                                HStack {
                                    Image(systemName: change.control.field ? "keyboard" : "switch.2")
                                    Text(verbatim: change.control.name)
                                    Spacer()
                                    Text(Duration.seconds(change.second), format: .units(allowed: [.seconds])).settingsFooter()
                                    Button("Remove", systemImage: "minus.circle", role: .destructive) {
                                        let id = change.id
                                        draft.wrappedValue.changes.removeAll { $0.id == id }
                                        memory = draft.wrappedValue.changes.map(\.control.name).joined(separator: " → ")
                                    }.labelStyle(.iconOnly).buttonStyle(.borderless)
                                }
                                if change.control.field { TextField("Replacement text", text: $change.replacement) }
                            }
                            TextField("Skill name", text: $name)
                            Button("Save Skill") {
                                guard let skill = draft.wrappedValue.skill(named: name) else { return }
                                if SkillStore.shared.saveNewSkill(skill) {
                                    discard()
                                    saved = "Skill saved"
                                } else { failed = true }
                            }.disabled(draft.wrappedValue.skill(named: name) == nil)
                            if failed { Text("Could not save the skill. Check the name and available space.").settingsFooter() }
                        }
                    }
                    Button("Discard", role: .destructive) { discard() }
                } else {
                    Picker("Learning time", selection: $window) {
                        Text("Teach Poki").tag(LearningWindow.demonstration)
                        Text("10 minutes").tag(LearningWindow.tenMinutes)
                        Text("1 hour").tag(LearningWindow.hour)
                    }.pickerStyle(.segmented)
                    NavigationLink {
                        LearningApps(bundle: $bundle)
                    } label: {
                        LabeledContent("Choose an app") {
                            if !bundle.isEmpty { Text(verbatim: MemoryFormat.appName(bundle)) }
                        }
                    }
                    Button {
                        saved = nil
                        session.start(bundle: bundle, model: model, window: window)
                    } label: {
                        Label(window.isLong ? "Start Learning" : "Start Demonstration", systemImage: "record.circle")
                    }.disabled(bundle.isEmpty)
                    if session.denied { Text("Longer learning is unavailable. Try a short demonstration instead.").settingsFooter() }
                    if session.unavailable { Text("Check automation and Live Activities").settingsFooter() }
                    if let saved { Label(saved, systemImage: "checkmark.circle").settingsFooter() }
                }
            }
        } footer: {
            Group {
                if !enabled {
                    Text("Show Poki a task in one app. Review the steps before saving a skill or memory.")
                } else if window.isLong {
                    Text("Poki checks the chosen app every 15 seconds or less often. Learning pauses when you lock your phone. Return to stop and review. Nothing is saved until you choose.")
                } else {
                    Text("Open the chosen app for up to 30 seconds. Poki checks switches and text fields without keeping what you type. Return to review. Saved skills and replacement text are available to agents.")
                }
            }.settingsFooter()
        }
        .onChange(of: session.draft != nil) {
            if let draft = session.draft {
                memory = draft.changes.map(\.control.name).joined(separator: " → ")
            }
        }
        .onDisappear { if session.job != nil || session.draft != nil { discard() } }
    }

    private func discard() {
        session.job?.cancel()
        session = TeachingSession()
        name = ""
        failed = false
        saved = nil
        memory = ""
        saveMemory = false
    }
}

private struct LearningApps: View {
    @Binding var bundle: String
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var apps = [String]()

    var body: some View {
        List {
            ForEach(apps.filter { query.isEmpty || MemoryFormat.appName($0).localizedCaseInsensitiveContains(query) || $0.localizedCaseInsensitiveContains(query) }, id: \.self) { id in
                Button {
                    bundle = id
                    dismiss()
                } label: {
                    HStack {
                        AppIconView(app: id, size: 32)
                        Text(verbatim: MemoryFormat.appName(id)).foregroundStyle(.primary)
                        Spacer()
                        if bundle == id { Image(systemName: "checkmark") }
                    }
                }
            }
            if HistoryCapture.shared.keeps(query) && !apps.contains(query) {
                Button(query) { bundle = query; dismiss() }
            }
        }
        .searchable(text: $query, prompt: Text("App name or bundle ID"))
        .navigationTitle(AppLocalization.text("Choose an app"))
        .task { apps = MemoryAppPicker.everyApp().filter { HistoryCapture.shared.keeps($0) } }
    }
}
#endif
