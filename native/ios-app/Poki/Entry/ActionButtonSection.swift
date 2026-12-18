import SwiftUI

/// Settings › Models › Voice: where to put Poki on the Action Button, in Control Center and on the Lock Screen.
struct ActionButtonSection: View {
    var body: some View {
        Section {
            Label {
                Text("Settings › Action Button › Shortcut › Poki Voice", tableName: "Entry")
            } icon: {
                Image(systemName: "button.programmable")
            }
        } header: {
            Group {
                Text("Action Button", tableName: "Entry")
            }
            .settingsHeader()
        } footer: {
            Group {
                Text("Press and hold to talk. Press and hold again to end the conversation. You can also add Poki Voice to Control Center or the Lock Screen. To type a task, choose Send Task.", tableName: "Entry")
            }
            .settingsFooter()
        }
    }
}
