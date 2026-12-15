import SwiftUI

struct ComputerPreparationSection: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var phase
    @State private var observed = false

    var body: some View {
        Section {
            LabeledContent("Developer Disk Image") {
                Text(observed ? "Mounted" : "Not Mounted")
            }
            .accessibilityIdentifier("prepared.image")
            if model.hasOpenInProcessSession {
                Label("Automation is active", systemImage: "checkmark.circle")
            }
            Button("Check Again") { check() }
            ForEach([SetupStep.developerMode, .automation, .background]) { step in
                NavigationLink(value: step) { Text(LocalizedStringKey(step.title)) }
            }
        } header: {
            Text("Computer Preparation")
        } footer: {
            Group {
                if observed {
                    Text("Poki asks for permission when a task needs to use another app.")
                } else {
                    Text(verbatim: AppModel.preparationNeeded)
                }
            }
            .settingsFooter()
        }
        .onChange(of: phase, initial: true) { _, value in
            if value == .active { check() }
        }
        Section {
            if model.sessionOn {
                Button("End Session", role: .destructive) { model.stopSession() }
                    .disabled(!model.approvals.isEmpty)
            } else {
                Button("Start Agent Session") { model.startSession() }
                    .disabled(model.sessionStarting)
            }
        } footer: {
            Text("Phone tasks also start a session. Trusted agents can connect over USB, Wi-Fi or your relay. Connecting does not authorize phone control.")
                .settingsFooter()
        }
    }

    private func check() {
        observed = model.imageMounted()
        if observed, model.runner.code == "ddi_not_mounted" { model.restartRunner() }
    }
}
