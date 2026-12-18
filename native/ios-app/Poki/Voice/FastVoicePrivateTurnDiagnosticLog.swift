import Foundation
import PokiCore

/// Local-only private diagnostic log correlating each Fast Voice turn's raw STT final transcript
/// with the exact user instruction text forwarded to the model, plus per-round model input
/// summaries (image dimensions, quality, element counts) and redacted action-time control labels.
///
/// Privacy & isolation guarantees:
/// - Stored strictly in dedicated local JSONL files marked `isExcludedFromBackup = true` and
///   protected on disk (`completeFileProtectionUntilFirstUserAuthentication`).
/// - Never written to `AppLog`, `OSLog`, `UserDefaults`, `SessionStore`, `ChatDebugLog`, or
///   `DebugBundle`, and never transmitted over the network.
/// - Strictly excludes passwords, credentials, typed user input, private messaging content,
///   raw images, full screen text, chat history, and system prompts.
enum FastVoicePrivateTurnDiagnosticLog {
    static let fileName = "fast-voice-private-turns.jsonl"
    static let stepFileName = "fast-voice-private-steps.jsonl"
    static let maxStoredEntries = 100
    static let maxStoredStepEntries = 400
    static let maxPartialsPerTurn = 24

    struct Entry: Codable, Equatable, Sendable {
        let session: Int
        let turn: Int
        let provider: String
        let recordedAt: String
        let sttPartials: [String]
        let partialCount: Int
        let firstPartialMs: Int?
        let finalMs: Int?
        let sttFinalRaw: String
        let partialToFinalDiffers: Bool
        let modelGoalSent: String?
        let modelRemainingGoal: String?
        let fastPathKind: String?
        let differs: Bool
    }

    struct ModelInputSummary: Codable, Equatable, Sendable {
        let kind: String
        let session: Int
        let turn: Int
        let round: Int
        let recordedAt: String
        let app: String?
        let imageSent: Bool
        let imageWidth: Int?
        let imageHeight: Int?
        let imageQuality: Double?
        let imageBytes: Int?
        let imageOmittedReason: String?
        let listedElementCount: Int
        let omittedElementCount: Int
    }

    struct ActionTargetSummary: Codable, Equatable, Sendable {
        let kind: String
        let session: Int
        let turn: Int
        let round: Int
        let recordedAt: String
        let app: String?
        let actionKind: String
        let ref: Int?
        let ptX: Int?
        let ptY: Int?
        let controlType: String?
        let controlLabel: String?
        let labelSource: String
        let labelRedactedReason: String?
        let reason: String
    }

    static func fileURL(in storage: PokiStorage) -> URL {
        storage.pairingFileURL
            .deletingLastPathComponent()
            .appendingPathComponent(fileName)
    }

    static func stepFileURL(in storage: PokiStorage) -> URL {
        storage.pairingFileURL
            .deletingLastPathComponent()
            .appendingPathComponent(stepFileName)
    }

    /// Redacts control labels before writing to local-only diagnostic storage.
    /// Excludes refused/blocked/declined/stale actions, payment/transfer/amount labels (including
    /// short payee names and amounts), typed input, password/auth/high-risk screens, secure/text
    /// fields, private messaging & finance apps, credentials/contact patterns, and long text.
    nonisolated static func sanitizeControlLabel(
        rawLabel: String?,
        controlType: String?,
        actionKind: String,
        appBundleID: String?,
        isPasscodeOrSecureScreen: Bool,
        isHighRiskScreen: Bool = false,
        isStaleDecisionScreen: Bool = false,
        reason: String = "none",
        forceRedact: Bool = false
    ) -> (label: String?, redactedReason: String?) {
        let result = FastVoiceDiagnosticSanitizer.sanitizeControlLabel(
            rawLabel: rawLabel,
            controlType: controlType,
            actionKind: actionKind,
            appBundleID: appBundleID,
            isPasscodeOrSecureScreen: isPasscodeOrSecureScreen,
            isHighRiskScreen: isHighRiskScreen,
            isStaleDecisionScreen: isStaleDecisionScreen,
            reason: reason,
            forceRedact: forceRedact
        )
        if let label = result.label, VoiceDirect.scrubSecrets(label) != label {
            return (nil, "credential_pattern")
        }
        return result
    }

    /// Parses actual pixel dimensions from a JPEG payload's SOF0/SOF1/SOF2 marker without guessing.
    nonisolated static func jpegDimensions(from data: Data?) -> (width: Int, height: Int)? {
        guard let data, data.count >= 4, data[0] == 0xFF, data[1] == 0xD8 else { return nil }
        var i = 2
        while i + 3 < data.count {
            while i < data.count && data[i] != 0xFF { i += 1 }
            while i < data.count && data[i] == 0xFF { i += 1 }
            guard i < data.count else { break }
            let marker = data[i]
            i += 1
            if marker == 0xD9 || marker == 0xDA { break }
            if marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7) { continue }
            guard i + 1 < data.count else { break }
            let segLen = (Int(data[i]) << 8) | Int(data[i + 1])
            guard segLen >= 2, i + segLen <= data.count else { break }
            let isSOF = (marker >= 0xC0 && marker <= 0xC3)
                || (marker >= 0xC5 && marker <= 0xC7)
                || (marker >= 0xC9 && marker <= 0xCB)
                || (marker >= 0xCD && marker <= 0xCF)
            if isSOF, segLen >= 7, i + 6 < data.count {
                let height = (Int(data[i + 3]) << 8) | Int(data[i + 4])
                let width = (Int(data[i + 5]) << 8) | Int(data[i + 6])
                if width > 0 && height > 0 {
                    return (width, height)
                }
            }
            i += segLen
        }
        return nil
    }

    @MainActor
    static func record(
        storage: PokiStorage,
        session: Int,
        turn: Int,
        provider: String,
        sttFinalRaw: String,
        sttPartials: [String] = [],
        partialCount: Int? = nil,
        firstPartialMs: Int? = nil,
        finalMs: Int? = nil,
        modelGoalSent: String?,
        modelRemainingGoal: String? = nil,
        fastPathKind: String? = nil,
        forceRedact: Bool = false,
        now: Date = Date()
    ) {
        let boundedPartials = sttPartials.count > maxPartialsPerTurn
            ? Array(sttPartials.suffix(maxPartialsPerTurn))
            : sttPartials
        let totalPartials = max(partialCount ?? boundedPartials.count, boundedPartials.count)
        let partialToFinalDiffers = boundedPartials.last.map { $0 != sttFinalRaw } ?? false
        let differs = (modelGoalSent != nil && modelGoalSent != sttFinalRaw) || modelRemainingGoal != nil
        let sanitized = FastVoiceDiagnosticSanitizer.sanitizeTurnDiagnostic(
            sttFinalRaw: sttFinalRaw,
            sttPartials: boundedPartials,
            modelGoalSent: modelGoalSent,
            modelRemainingGoal: modelRemainingGoal,
            forceRedact: forceRedact
        )
        let entry = Entry(
            session: session,
            turn: turn,
            provider: provider,
            recordedAt: ISO8601DateFormatter().string(from: now),
            sttPartials: sanitized.sttPartials,
            partialCount: totalPartials,
            firstPartialMs: firstPartialMs,
            finalMs: finalMs,
            sttFinalRaw: sanitized.sttFinalRaw,
            partialToFinalDiffers: partialToFinalDiffers,
            modelGoalSent: sanitized.modelGoalSent,
            modelRemainingGoal: sanitized.modelRemainingGoal,
            fastPathKind: fastPathKind,
            differs: differs
        )
        writeEncodable(entry, to: fileURL(in: storage), maxLines: maxStoredEntries)
    }

    @MainActor
    static func recordModelInput(
        storage: PokiStorage,
        session: Int,
        turn: Int,
        round: Int,
        app: String?,
        imageSent: Bool,
        imageWidth: Int?,
        imageHeight: Int?,
        imageQuality: Double?,
        imageBytes: Int?,
        imageOmittedReason: String?,
        listedElementCount: Int,
        omittedElementCount: Int,
        now: Date = Date()
    ) {
        let entry = ModelInputSummary(
            kind: "model_input",
            session: session,
            turn: turn,
            round: round,
            recordedAt: ISO8601DateFormatter().string(from: now),
            app: app,
            imageSent: imageSent,
            imageWidth: imageSent ? imageWidth : nil,
            imageHeight: imageSent ? imageHeight : nil,
            imageQuality: imageSent ? imageQuality : nil,
            imageBytes: imageSent ? imageBytes : nil,
            imageOmittedReason: imageSent ? nil : imageOmittedReason,
            listedElementCount: listedElementCount,
            omittedElementCount: omittedElementCount
        )
        writeEncodable(entry, to: stepFileURL(in: storage), maxLines: maxStoredStepEntries)
    }

    @MainActor
    static func recordActionTarget(
        storage: PokiStorage,
        session: Int,
        turn: Int,
        round: Int,
        app: String?,
        actionKind: String,
        ref: Int?,
        point: (x: Int, y: Int)?,
        controlType: String?,
        rawLabel: String?,
        labelSource: String,
        isPasscodeOrSecureScreen: Bool,
        isHighRiskScreen: Bool = false,
        isStaleDecisionScreen: Bool = false,
        reason: String,
        forceRedact: Bool = false,
        now: Date = Date()
    ) {
        let sanitized = sanitizeControlLabel(
            rawLabel: rawLabel,
            controlType: controlType,
            actionKind: actionKind,
            appBundleID: app,
            isPasscodeOrSecureScreen: isPasscodeOrSecureScreen,
            isHighRiskScreen: isHighRiskScreen,
            isStaleDecisionScreen: isStaleDecisionScreen,
            reason: reason,
            forceRedact: forceRedact
        )
        let effectiveSource = sanitized.redactedReason != nil ? "redacted" : labelSource
        let entry = ActionTargetSummary(
            kind: "action_target",
            session: session,
            turn: turn,
            round: round,
            recordedAt: ISO8601DateFormatter().string(from: now),
            app: app,
            actionKind: actionKind,
            ref: ref,
            ptX: point?.x,
            ptY: point?.y,
            controlType: controlType,
            controlLabel: sanitized.label,
            labelSource: effectiveSource,
            labelRedactedReason: sanitized.redactedReason,
            reason: reason
        )
        writeEncodable(entry, to: stepFileURL(in: storage), maxLines: maxStoredStepEntries)
    }

    private static func writeEncodable<T: Encodable>(_ value: T, to url: URL, maxLines: Int) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let encoded = try? encoder.encode(value),
              let line = String(data: encoded, encoding: .utf8) else {
            return
        }
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        var lines: [String] = []
        if let existing = try? String(contentsOf: url, encoding: .utf8) {
            lines = existing.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        }
        lines.append(line)
        if lines.count > maxLines {
            lines.removeFirst(lines.count - maxLines)
        }
        let payload = Data((lines.joined(separator: "\n") + "\n").utf8)
        do {
            try payload.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            try? payload.write(to: url, options: .atomic)
        }
        var targetURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? targetURL.setResourceValues(values)
    }
}
