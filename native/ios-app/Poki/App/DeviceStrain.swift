import Foundation
import Observation

/// What the phone asks of the app to spare it: Low Power Mode, and heat. The home page's suggestion
/// rows, its light and the three-dimensional bear all read it here, so they rest together and go on
/// together when the phone is back to normal: the rows and the light stand still, and the bear is
/// its flat picture.
///
/// `-pokiStrain lowPower`, `-pokiStrain hot` or both hold a state on, to see it in the simulator,
/// which never has Low Power Mode and never runs hot. Debug builds only.
@MainActor @Observable
final class DeviceStrain {
    static let shared = DeviceStrain()

    /// Low Power Mode is on.
    var lowPower: Bool
    /// The phone runs hot: its thermal state is serious or critical, when the system itself starts to
    /// slow the phone down.
    var hot: Bool
    /// Current thermal state so heavy GPU effects can step down at `.fair` before hitting `.serious`.
    var thermalState: ProcessInfo.ThermalState
    /// Either of the two: what moves by itself on the home page rests.
    var resting: Bool { lowPower || hot }
    /// Reduced-cost mode for heavy continuous GPU effects (Low Power Mode or warm `.fair`+ thermal state).
    var conservingGPU: Bool { resting || thermalState.rawValue >= ProcessInfo.ThermalState.fair.rawValue }

    @ObservationIgnored private let forced: Set<String>
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private init() {
        #if DEBUG
        forced = Set((UserDefaults.standard.string(forKey: "pokiStrain") ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
        #else
        forced = []
        #endif
        lowPower = false
        hot = false
        thermalState = .nominal
        read()
        // Posted on whichever thread changed the state; read on the main one.
        observers.append(NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.read() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.read() }
        })
    }

    private func read() {
        let lowPower = forced.contains("lowPower") || ProcessInfo.processInfo.isLowPowerModeEnabled
        if lowPower != self.lowPower { self.lowPower = lowPower }
        let thermal = forced.contains("hot") ? ProcessInfo.ThermalState.serious : ProcessInfo.processInfo.thermalState
        if thermal != self.thermalState {
            let previous = self.thermalState
            self.thermalState = thermal
            if thermal != .nominal || previous != .nominal {
                AppLog.shared.add("thermal", "state=\(Self.thermalName(thermal)) lowPower=\(lowPower)")
            }
        }
        let hot = thermal.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        if hot != self.hot { self.hot = hot }
    }

    private static func thermalName(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown(\(state.rawValue))"
        }
    }
}
