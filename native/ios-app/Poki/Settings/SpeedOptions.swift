import SwiftUI


enum SpeedOptions {
    static let appNamesKey = "testing.appNames"
    static let quickReadKey = "testing.quickRead"
    static let instantKey = "testing.instant"
    static var appNames: Bool { UserDefaults.standard.object(forKey: appNamesKey) as? Bool ?? true }
    static var quickRead: Bool { UserDefaults.standard.object(forKey: quickReadKey) as? Bool ?? true }
    static var instant: Bool { UserDefaults.standard.bool(forKey: instantKey) }
}

struct SpeedTestingSection: View {
    @AppStorage(SpeedOptions.appNamesKey) private var appNames = true
    @AppStorage(SpeedOptions.quickReadKey) private var quickRead = true
    @AppStorage(SpeedOptions.instantKey) private var instant = false
    var body: some View {
        Section {
            Toggle("Apps by Name", isOn: $appNames)
            Toggle("Read When the Screen Settles", isOn: $quickRead)
        } header: {
            Group {
                Text("Speed")
            }
            .settingsHeader()
        } footer: {
            Group {
                Text("On by default. Apps by Name lets an agent open an app by its name and keep it as the app it works in. Read When the Screen Settles reads the screen as soon as it has changed and holds still after an app opens, a swipe or a button, in place of a fixed pause. Changes count from the next step.")
            }
            .settingsFooter()
        }
        Section {
            Toggle("Quick Requests", isOn: $instant)
        } footer: {
            Text("Off by default. In text chat, Poki can open apps it recognizes by name or check your iOS version without waiting for a model reply.")
                .settingsFooter()
        }
    }
}
