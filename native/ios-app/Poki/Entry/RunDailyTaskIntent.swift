import AppIntents
import Foundation

struct RunDailyTaskIntent: AppIntent {
    static let title = LocalizedStringResource("Run Due Poki Tasks", table: "Entry")
    static let openAppWhenRun = false
    // iOS may deliver the trigger while locked. Only the scheduler can authorize the saved
    // occurrence and ask the existing, separately enabled Auto Unlock flow to unlock.
    static let authenticationPolicy: IntentAuthenticationPolicy = .alwaysAllowed

    @MainActor
    func perform() async throws -> some IntentResult {
        try await DailyTaskNotice.wake()
        return .result()
    }
}

extension DailyTask.WakeError: LocalizedError {
    var errorDescription: String? {
        let message: LocalizedStringResource = switch self {
        case .unavailable: LocalizedStringResource("Poki couldn’t read or save daily tasks.", table: "Entry")
        case .changed: LocalizedStringResource("The daily task changed, was paused, or was deleted.", table: "Entry")
        case .notDue: LocalizedStringResource("Poki received the action outside the scheduled time. The task didn’t start.", table: "Entry")
        case .busy: LocalizedStringResource("Poki is busy. Wait for the current task to finish and try again.", table: "Entry")
        case .session: LocalizedStringResource("Open Poki and check that it’s set up and turned on.", table: "Entry")
        case .lockUnknown: LocalizedStringResource("Poki couldn’t confirm that your iPhone is unlocked.", table: "Entry")
        case .taskUnlockDisabled: LocalizedStringResource("Automatic Unlock is off for this task. The task didn’t start.", table: "Entry")
        case .unlockUnavailable: LocalizedStringResource("Automatic Unlock is unavailable on this iPhone. The task didn’t start.", table: "Entry")
        case .unlockFailed: LocalizedStringResource("Poki couldn’t unlock your iPhone. The daily task did not start.", table: "Entry")
        case .timedOut: LocalizedStringResource("The daily task timed out before it could start.", table: "Entry")
        case .notStarted: LocalizedStringResource("Poki couldn’t start the task. The chat says why.", table: "Entry")
        }
        return String(localized: message)
    }
}
