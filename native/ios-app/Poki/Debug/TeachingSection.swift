#if DEBUG
import ActivityKit
import PokiCore
import SwiftUI

actor TeachingReader {
    private var generation: UInt64?
    private var trace: TeachingTrace
    private var entered = false

    init(bundle: String) { trace = TeachingTrace(bundle: bundle) }

    func attach() -> Bool {
        let native = PKInProcess.shared()
        guard InProcessWDA.openThroughGate({ native.prepare() })["ok"] as? Bool == true else { return false }
        generation = native.generation()
        return true
    }

    func poll(start: ContinuousClock.Instant, until deadline: ContinuousClock.Instant) -> TeachingTrace.Poll {
        let native = PKInProcess.shared()
        guard !Task.isCancelled, ContinuousClock.now < deadline else { return .stopped }
        guard generation == native.generation(), let front = native.frontApp()["bundleId"] as? String,
              !front.isEmpty else { return trace.receive(nil, second: 0) }
        guard front == trace.bundle else { return entered ? .leftTarget : .waiting }
        entered = true
        var info: NSDictionary?
        guard !Task.isCancelled, ContinuousClock.now < deadline else { return .stopped }
        let nodes = native.sourceSnapshot(&info, focused: nil, maxDepth: 32, maxChildren: 128, code: nil)
        guard info?["bundleId"] as? String == trace.bundle, generation == native.generation() else {
            return trace.receive(nil, second: 0)
        }
        guard !Task.isCancelled, ContinuousClock.now < deadline else { return .stopped }
        return trace.receive(nodes, second: Int(start.duration(to: .now).components.seconds))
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

    func start(bundle: String, model: AppModel) {
        guard job == nil, !bundle.isEmpty, UIApplication.shared.applicationState == .active else { return }
        unavailable = false
        draft = nil
        guard HistoryCapture.shared.keeps(bundle), !HistoryCapture.isNoise(bundle),
              bundle.lowercased() != "com.apple.springboard", !HistoryAppNames.isProcess(bundle),
              !HistoryCapture.isWeb(bundle), model.claimTeachingSession() else { unavailable = true; return }
        job = Task { [self] in
            defer { job = nil; deadline = nil; model.releaseTeachingSession() }
            let start = ContinuousClock.now
            let end = start.advanced(by: .seconds(30))
            let date = Date.now.addingTimeInterval(30)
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
            lease = UIApplication.shared.beginBackgroundTask(withName: "Teach Poki") { [weak self] in
                self?.job?.cancel()
                endLease()
            }
            let reader = TeachingReader(bundle: bundle)
            if lease != .invalid, !Task.isCancelled, await reader.attach() {
                while !Task.isCancelled, ContinuousClock.now < end, activity.activityState == .active,
                      UIApplication.shared.isProtectedDataAvailable, !HistoryCapture.shared.screenOff,
                      HistoryCapture.shared.keeps(bundle) {
                    let result = await reader.poll(start: start, until: end)
                    guard result == .waiting || result == .sampled else { break }
                    try? await Task.sleep(for: .milliseconds(500))
                }
            } else { unavailable = true }
            let result = await reader.finish()
            await activity.end(nil, dismissalPolicy: .immediate)
            endLease()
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
    @State private var saved = false

    var body: some View {
        @Bindable var session = session
        Section {
            Toggle("Teach Poki", isOn: $enabled)
                .onChange(of: enabled) {
                    if !enabled { discard() }
                }
            if enabled {
                if session.job != nil {
                    if let date = session.deadline {
                        Text(timerInterval: date.addingTimeInterval(-30)...date)
                    }
                    Button("Stop Recording", role: .destructive) { session.job?.cancel() }
                } else if let draft = Binding($session.draft) {
                    Text(verbatim: draft.wrappedValue.bundle)
                    if draft.wrappedValue.interruption == .readFailed {
                        Text("Poki lost access to the screen and discarded the demonstration.").settingsFooter()
                    } else if draft.wrappedValue.interruption == .secureField {
                        Text("A password field appeared. Poki discarded the demonstration.").settingsFooter()
                    } else if draft.wrappedValue.interruption == .unsupportedChange {
                        Text("Poki stopped at an unsupported change. Discard this attempt and demonstrate a shorter task.").settingsFooter()
                    } else if draft.wrappedValue.changes.isEmpty {
                        Text("No supported changes found").settingsFooter()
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
                                }.labelStyle(.iconOnly).buttonStyle(.borderless)
                            }
                            if change.control.field { TextField("Replacement text", text: $change.replacement) }
                        }
                        TextField("Skill name", text: $name)
                        Button("Save Skill") {
                            guard let skill = draft.wrappedValue.skill(named: name) else { return }
                            if SkillStore.shared.saveNewSkill(skill) {
                                discard()
                                saved = true
                            } else { failed = true }
                        }.disabled(draft.wrappedValue.skill(named: name) == nil)
                        if failed { Text("Could not save the skill. Check the name and available space.").settingsFooter() }
                    }
                    Button("Discard", role: .destructive) { discard() }
                } else {
                    TextField("App bundle ID", text: $bundle)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("Start Demonstration") {
                        saved = false
                        session.start(bundle: bundle, model: model)
                    }.disabled(bundle.isEmpty)
                    if session.unavailable { Text("Check automation and Live Activities").settingsFooter() }
                    if saved { Text("Skill saved").settingsFooter() }
                }
            }
        } footer: {
            if enabled {
                Text("Open the chosen app for up to 30 seconds. Poki checks switches and text fields without keeping what you type. Return to review. Saved skills and replacement text are available to agents.").settingsFooter()
            }
        }
        .onDisappear { discard() }
    }

    private func discard() {
        session.job?.cancel()
        session = TeachingSession()
        name = ""
        failed = false
        saved = false
    }
}
#endif
