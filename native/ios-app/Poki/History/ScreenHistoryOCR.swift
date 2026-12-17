#if DEBUG && POKI_LEARNING_LAB
import AppIntents
import ImageIO
import Vision

enum ScreenHistoryOCR {
    static let unknownApp = "local.poki.shortcut"

    static func read(_ image: IntentFile, app: String) async -> HistoryBridge.Read? {
        await Task.detached(priority: .utility) {
            let data = image.data
            guard data.count <= 32 * 1024 * 1024,
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let pixels = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 2600
                  ] as CFDictionary) else { return nil }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            do {
                try VNImageRequestHandler(cgImage: pixels).perform([request])
            } catch { return nil }
            return reduce((request.results ?? []).compactMap { $0.topCandidates(1).first?.string }, app: app)
        }.value
    }

    static func reduce(_ lines: [String], app: String) -> HistoryBridge.Read? {
        let normalized = lines.joined(separator: " ").folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        let sensitive = #"pass\s*(word|code)|one[\s-]*time|verif(?:y|ication)\s*code|security\s*code|authenticat(?:ion|or)\s*code|\b(?:otp|pin|2fa|cvv|cvc)\b|密\s*[码碼]|驗證碼|验证码|動態碼|动态码|安全[码碼]|口令|[•●∙*]{3,}|(?<!\d)(?:\d[ -]?){5,7}\d(?!\d)"#
        guard normalized.range(of: sensitive, options: .regularExpression) == nil else { return nil }
        var text = [String]()
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !text.contains(trimmed) else { continue }
            text.append(String(trimmed.prefix(200)))
            if text.count == 40 { break }
        }
        guard !text.isEmpty else { return nil }
        return HistoryBridge.Read(["ok": true, "app": app, "text": text])
    }
}
#endif
