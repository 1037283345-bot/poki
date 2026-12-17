#if DEBUG && POKI_LEARNING_LAB
import SwiftUI

enum LocalHistorySample {
    static func reduce(_ nodes: [PKElementNode], app: String) -> HistoryBridge.Read? {
        guard nodes.count < 10_000, !nodes.contains(where: {
            $0.depth >= 63 || $0.type.hasSuffix("Field") || ["Keyboard", "TextView"].contains($0.type)
        }) else { return nil }
        var lines = [String]()
        var title = ""
        for node in nodes where ["NavigationBar", "StaticText", "Button", "Switch"].contains(node.type) {
            guard !node.frame.isEmpty, let label = node.label?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !label.isEmpty, label.count <= 160, !lines.contains(label) else { continue }
            if node.type == "NavigationBar" { title = label }
            lines.append(label)
            if lines.count == 24 { break }
        }
        guard !lines.isEmpty else { return nil }
        return HistoryBridge.Read(["ok": true, "app": app, "title": title, "text": lines])
    }
}

@MainActor
@Observable
final class HistoryBoundaryProbe {
    enum Stage: String, CaseIterable {
        case session = "A", accessibility = "B", tree = "C", frameworks = "D", focus = "E"

        var title: LocalizedStringResource {
            switch self {
            case .session: "A  Open the XCTest session"
            case .accessibility: "B  Load accessibility"
            case .tree: "C  Read the frontmost tree"
            case .frameworks: "D  Load frameworks only"
            case .focus: "E  Check UIKit focus"
            }
        }

        var steps: [Stage] {
            switch self {
            case .session: [.session]
            case .accessibility: [.session, .accessibility]
            case .tree: [.session, .accessibility, .tree]
            case .frameworks: [.frameworks]
            case .focus: [.focus]
            }
        }
    }

    private(set) var task: Task<Void, Never>?
    private(set) var result: String?
    private(set) var end: Date?

    func run(_ stage: Stage, model: AppModel) {
        guard task == nil else { return }
        guard model.claimTeachingSession() else {
            result = AppLocalization.text("Stop Screen History and phone tasks, then check computer preparation.")
            return
        }
        result = AppLocalization.text(stage.title)
        task = Task {
            await perform(stage, step: { part in
                if part == .focus { return UIAccessibility.focusedElement(using: nil) == nil ? 0 : 1 }
                return await Task.detached {
                    let native = PKInProcess.shared()
                    switch part {
                    case .session: return native.openHistoryReader() ? 1 : 0
                    case .accessibility: return native.probeHistoryAccessibility() ? 1 : 0
                    case .tree: return native.probeHistoryTree()
                    case .frameworks: return native.developerFrameworksAvailable() ? 1 : 0
                    case .focus: return 0
                    }
                }.value
            }, close: {
                await Task.detached { PKInProcess.shared().close()["closed"] as? Bool == true }.value
            })
            model.releaseTeachingSession()
            task = nil
        }
    }

    func perform(_ stage: Stage, duration: Duration = .seconds(10), step: (Stage) async -> Int,
                 close: () async -> Bool) async {
        let prefix = "probe \(stage.rawValue)"
        var success = false
        var opened = false
        for part in stage.steps {
            guard !Task.isCancelled else { break }
            if part == .session { opened = true }
            AppLog.shared.add("senses-probe", "\(prefix) \(part.rawValue) begin")
            let count = await step(part)
            let on = PKInProcess.shared().historyAutomationOn()
            AppLog.shared.add("senses-probe", "\(prefix) \(part.rawValue) result=\(count) automation=\(on)")
            success = count > 0 && !on
            if !success { break }
        }
        let outcome = success ? AppLocalization.text("Completed") : AppLocalization.text("No result")
        result = "\(AppLocalization.text(stage.title))\n\(outcome)"
        end = Date.now.addingTimeInterval(10)
        try? await Task.sleep(for: duration)
        end = nil
        if opened {
            AppLog.shared.add("senses-probe", "\(prefix) closing")
            let closed = await close()
            AppLog.shared.add("senses-probe", "\(prefix) closed=\(closed)")
        } else {
            AppLog.shared.add("senses-probe", "\(prefix) finished without session")
        }
    }
}

struct HistoryBoundarySection: View {
    @Environment(AppModel.self) private var model
    @State private var probe = HistoryBoundaryProbe()
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Section {
            ForEach(HistoryBoundaryProbe.Stage.allCases, id: \.rawValue) { stage in
                Button { probe.run(stage, model: model) } label: { Text(stage.title) }
                    .disabled(probe.task != nil)
            }
            if let result = probe.result {
                HStack {
                    Text(verbatim: result)
                    Spacer()
                    if let end = probe.end { Text(end, style: .timer).monospacedDigit() }
                }
            }
        } header: {
            Text("Senses diagnostics").settingsHeader()
        } footer: {
            Text("Keep Poki in front and watch for the automation message for 10 seconds. B adds accessibility to A. C adds one read of this screen. D and E do not start a test session. Only timings and counts are logged.")
                .settingsFooter()
        }
        .onDisappear { probe.task?.cancel() }
        .onChange(of: phase) { _, phase in if phase == .background { probe.task?.cancel() } }
    }
}
#endif
