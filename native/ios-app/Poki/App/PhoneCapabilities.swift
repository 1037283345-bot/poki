import Foundation
import PokiCore

enum ComputerPreparation {
    static let key = "testing.computerPrepared"
    static let enabled = UserDefaults.standard.bool(forKey: key)
}

struct PhoneCapabilities {
    static func isBasicTool(_ name: String) -> Bool {
        ["status", "skills", "routines", "screen_history"].contains(name)
    }

    enum Inventory: Equatable { case unknown, cached(Date), fresh(Date) }
    enum CaptureSource { case unavailable, developerConnection, localSession }
    enum InstallRoute { case computer, selfSigner }

    let imageObserved: Bool
    let sessionAuthorized: Bool
    let inventory: Inventory
    let captureConsent: Bool
    let captureSource: CaptureSource
    let installRoute: InstallRoute
    let localListening: Bool
    let relay: RelayStatus
    let developerCompanionConnected: Bool

    var canCollect: Bool { captureConsent && captureSource != .unavailable }
    var canAttemptAutomation: Bool { sessionAuthorized || imageObserved }
}

extension AppModel {
    private var historySource: PhoneCapabilities.CaptureSource {
        guard computerPrepared else { return .developerConnection }
        #if DEBUG && POKI_LEARNING_LAB
        if LocalHistory.shared.recording, LocalHistory.shared.isAuthorized, !LocalHistory.shared.pausedForTask { return .localSession }
        #endif
        return .unavailable
    }

    var capabilities: PhoneCapabilities {
        PhoneCapabilities(imageObserved: imageMounted(), sessionAuthorized: hasOpenInProcessSession,
                          inventory: InstalledApps.shared.inventoryAge, captureConsent: HistoryCapture.isEnabled,
                          captureSource: historySource,
                          installRoute: computerPrepared ? .computer : .selfSigner,
                          localListening: localListening, relay: relayStatus, developerCompanionConnected: false)
    }

    static var preparationNeeded: String {
        AppLocalization.text(LocalizedStringResource("Use Poki Setup on your computer to mount the developer disk image. You can still chat without it."))
    }
}
