import AppIntents
import Foundation
import Observation

/// What a system entry asked Poki to show. The intent only records it; RootView takes it when its
/// scene is up, so a cold launch, Poki in the background and Poki in front all go the same way.
@MainActor
@Observable
final class PokiEntry {
    enum Request: Equatable { case talk, show, recoverTalk(UUID) }

    static let shared = PokiEntry()
    private(set) var pending: Request?
    @ObservationIgnored private var deadline = ContinuousClock.now
    @ObservationIgnored private var recovery: UUID?
    var awaitingTalkRecovery: Bool { recovery != nil && .now < deadline }

    func ask(_ request: Request) {
        recovery = nil
        deadline = .now + .seconds(15)
        pending = request
    }

    /// The scene may become active while the system is still asking the user. Only publish a
    /// microphone request on success, without extending its lifetime by the time spent waiting.
    func requestTalkRecovery(open: @MainActor () async throws -> Void) async throws {
        let id = UUID()
        recovery = id
        deadline = .now + .seconds(15)
        pending = nil
        do {
            try Task.checkCancellation()
            try await open()
            try Task.checkCancellation()
        } catch {
            if recovery == id { recovery = nil }
            throw error
        }
        guard recovery == id else { return }
        pending = .recoverTalk(id)
    }

    @discardableResult
    func cancelTalkRecovery() -> Bool {
        let cancelled = recovery != nil && .now < deadline
        recovery = nil
        if case .recoverTalk = pending { pending = nil }
        return cancelled
    }

    /// A previous conversation may still be closing when the scene takes the request.
    func claimTalkRecovery(_ id: UUID) -> Bool {
        guard recovery == id else { return false }
        recovery = nil
        return .now < deadline
    }

    /// A Talk request that waited more than a few seconds only shows the chat: the microphone starts
    /// on a press, never later on its own.
    func take() -> Request? {
        defer { pending = nil }
        if let pending, pending != .show, .now >= deadline {
            recovery = nil
            return .show
        }
        return pending
    }
}

/// Keep the existing shortcut identifier when the control and Siri use the same voice action.
/// LiveActivityIntent runs in the app. Only the app target can continue in the foreground on iOS 18.
struct TalkHereIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title = LocalizedStringResource("Poki Voice", table: "Entry")
    static let description = IntentDescription(
        LocalizedStringResource("Talk with Poki in the current app. Poki opens if needed. Run again to end the talk or send unconfirmed speech as text if the connection failed.", table: "Entry"),
        searchKeywords: [LocalizedStringResource("Talk", table: "Entry"), LocalizedStringResource("Microphone", table: "Entry")]
    )
    static let isDiscoverable = true
    static let openAppWhenRun = false
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }
    @available(iOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    init() {}

    #if !POKI_APP
    func perform() async throws -> some IntentResult { .result() }
    #endif
}

/// Keep saved shortcuts that reference the former foreground action working without offering a
/// second action in the picker. The app opens before this intent runs.
struct TalkToPokiIntent: DeprecatedAppIntent {
    static let title = LocalizedStringResource("Poki Voice", table: "Entry")
    static let deprecation = IntentDeprecation(replacedBy: TalkHereIntent.self)
    static let isDiscoverable = false
    static let openAppWhenRun = true
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }

    @MainActor
    func perform() async throws -> some IntentResult {
        try Task.checkCancellation()
        PokiEntry.shared.ask(.talk)
        return .result()
    }
}
