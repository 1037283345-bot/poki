import Foundation
import QuartzCore
import SwiftUI
import UIKit

enum StartupView: String {
    case topBar = "ChatTopBar"
    case composer = "ComposerInputView"
    case suggestions = "HomeSuggestions"
    case welcome = "FirstRunGuide"
}

extension EnvironmentValues {
    @Entry var startupLog: StartupLog? = nil
}

extension View {
    func logStartupAppearance(_ view: StartupView) -> some View {
        modifier(StartupAppearance(view: view))
    }
}

private struct StartupAppearance: ViewModifier {
    @Environment(\.startupLog) private var log
    let view: StartupView

    func body(content: Content) -> some View {
        content.onAppear { log?.appeared(view) }
    }
}

@MainActor
final class StartupLog {
    private static let recordedBuildKey = "pokiStartupLogBuild"
    private let build: String
    private let startedAt: CFTimeInterval
    private var views: [(StartupView, Int)] = []
    private var firstFrame: (milliseconds: Int, glassDeferred: Bool)?
    private var finished = false

    private init(build: String, startedAt: CFTimeInterval) {
        self.build = build
        self.startedAt = startedAt
    }

    static func begin() -> StartupLog? {
        let startedAt = CACurrentMediaTime()
        guard let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let number = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String else { return nil }
        let build = "\(version)-\(number)"
        guard UserDefaults.standard.string(forKey: recordedBuildKey) != build else { return nil }
        return StartupLog(build: build, startedAt: startedAt)
    }

    func appeared(_ view: StartupView) {
        guard !finished, !views.contains(where: { $0.0 == view }) else { return }
        views.append((view, milliseconds(sinceStart: CACurrentMediaTime())))
    }

    func frameDisplayed(at timestamp: CFTimeInterval, glassDeferred: Bool) {
        guard firstFrame == nil else { return }
        firstFrame = (milliseconds(sinceStart: timestamp), glassDeferred)
    }

    func finish() {
        guard !finished, let firstFrame else { return }
        finished = true
        let glass = firstFrame.glassDeferred ? "deferred" : "enabled"
        let appearances = views.map { "\($0.rawValue)@\($1)ms" }.joined(separator: ",")
        let line = "build=\(build) first_frame_ms=\(firstFrame.milliseconds) first_frame_custom_glass=\(glass) views=\(appearances)"
        AppLog.shared.add("startup", line)

        // Poki Setup includes .log files from this directory in its support bundle.
        let build = self.build
        let key = Self.recordedBuildKey
        Task.detached(priority: .utility) {
            let file = AppFiles.support.appendingPathComponent("startup.log")
            do {
                try (line + "\n").write(to: file, atomically: true, encoding: .utf8)
                UserDefaults.standard.set(build, forKey: key)
            } catch {
                await AppLog.shared.add("startup", "Could not save the startup log")
            }
        }
    }

    private func milliseconds(sinceStart timestamp: CFTimeInterval) -> Int {
        Int((timestamp - startedAt) * 1_000)
    }
}

/// Passive opt-in ProMotion frame pacing probe (`-pokiFrameProbe YES`). Uses `preferred: 0` with
/// `maximum: 120` so it can observe 120Hz ProMotion callbacks without requesting or forcing a higher
/// refresh rate on its own. Automatically pauses while the app is inactive or backgrounded so
/// OS background-throttled runloop wakeups are never miscounted as foreground frame hitches.
@MainActor
final class FramePacingProbe {
    static let shared = FramePacingProbe()
    var isActive: Bool { link != nil }
    var isPausedForLifecycle: Bool { link?.isPaused == true }
    private var link: CADisplayLink?
    private var observers: [NSObjectProtocol] = []
    private var notificationCenter: NotificationCenter = .default
    private var lastTimestamp: CFTimeInterval = 0
    private var windowStart: CFTimeInterval = 0
    private var frameIntervalsMS: [Double] = []
    private var hardwareHzSamples: [Int] = []
    private var hitchesOver12ms = 0
    private var hitchesOver16ms = 0
    private var hitchesOver33ms = 0
    private var currentPhase = "startup"
    private(set) var lines: [String] = []

    func startIfRequested() {
        guard link == nil, UserDefaults.standard.bool(forKey: "pokiFrameProbe") else { return }
        start(notificationCenter: .default)
    }

    func start(notificationCenter: NotificationCenter) {
        guard link == nil else { return }
        self.notificationCenter = notificationCenter
        let maxHz = UIScreen.main.maximumFramesPerSecond
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let thermal = ProcessInfo.processInfo.thermalState.rawValue
        let header = "started screen_max_hz=\(maxHz) low_power=\(lowPower) thermal=\(thermal)"
        record(header, flush: true)

        let displayLink = CADisplayLink(target: self, selector: #selector(tick(_:)))
        displayLink.preferredFrameRateRange = CAFrameRateRange(minimum: 10, maximum: 120, preferred: 0)
        displayLink.add(to: .main, forMode: .common)
        link = displayLink

        installObservers(on: notificationCenter)
    }

    func stop() {
        for observer in observers {
            notificationCenter.removeObserver(observer)
        }
        observers.removeAll()
        link?.invalidate()
        link = nil
        resetWindow()
    }

    func note(_ detail: String) {
        guard isActive else { return }
        record(detail, flush: false)
    }

    func markPhase(_ phase: String) {
        guard isActive else { return }
        if !frameIntervalsMS.isEmpty, lastTimestamp > windowStart, (lastTimestamp - windowStart) >= 0.2 {
            flushWindow(elapsed: lastTimestamp - windowStart)
            windowStart = lastTimestamp
            frameIntervalsMS.removeAll(keepingCapacity: true)
            hardwareHzSamples.removeAll(keepingCapacity: true)
            hitchesOver12ms = 0
            hitchesOver16ms = 0
            hitchesOver33ms = 0
        }
        currentPhase = phase
        let ms = Int((CACurrentMediaTime() * 1000).rounded())
        record("phase=\(phase) t_ms=\(ms)", flush: true)
    }

    private func installObservers(on center: NotificationCenter) {
        observers = [
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.pauseForLifecycle("resign_active") }
            },
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.pauseForLifecycle("background") }
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.resumeFromLifecycle("become_active") }
            },
            center.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.markPhase("keyboard_will_show") }
            },
            center.addObserver(forName: UIResponder.keyboardDidShowNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.markPhase("keyboard_did_show") }
            },
            center.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.markPhase("keyboard_will_hide") }
            },
            center.addObserver(forName: UIResponder.keyboardDidHideNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.markPhase("keyboard_did_hide") }
            }
        ]
    }

    private func pauseForLifecycle(_ reason: String) {
        guard let link else { return }
        if !frameIntervalsMS.isEmpty, lastTimestamp > windowStart {
            flushWindow(elapsed: lastTimestamp - windowStart)
        }
        link.isPaused = true
        resetWindow()
        currentPhase = reason
        record("paused reason=\(reason)", flush: true)
    }

    private func resumeFromLifecycle(_ reason: String) {
        guard let link else { return }
        resetWindow()
        link.isPaused = false
        currentPhase = reason
        record("resumed reason=\(reason)", flush: true)
    }

    private func resetWindow() {
        lastTimestamp = 0
        windowStart = 0
        frameIntervalsMS.removeAll(keepingCapacity: true)
        hardwareHzSamples.removeAll(keepingCapacity: true)
        hitchesOver12ms = 0
        hitchesOver16ms = 0
        hitchesOver33ms = 0
    }

    private func record(_ line: String, flush: Bool) {
        AppLog.shared.add("frame-probe", line)
        lines.append(line)
        guard flush else { return }
        let snapshot = lines.suffix(120).joined(separator: "\n") + "\n"
        Task.detached(priority: .utility) {
            let file = AppFiles.support.appendingPathComponent("frame-probe.log")
            try? snapshot.write(to: file, atomically: true, encoding: .utf8)
        }
    }

    private func flushWindow(elapsed: CFTimeInterval) {
        guard elapsed > 0.05, !frameIntervalsMS.isEmpty else { return }
        let sortedMS = frameIntervalsMS.sorted()
        let sortedHz = hardwareHzSamples.sorted()
        let p50MS = sortedMS[sortedMS.count / 2]
        let p95MS = sortedMS[min(sortedMS.count - 1, Int(Double(sortedMS.count) * 0.95))]
        let maxMS = sortedMS.last ?? 0
        let deliveredFPS = Double(sortedMS.count) / elapsed
        let hzP50 = sortedHz.isEmpty ? 0 : sortedHz[sortedHz.count / 2]
        let hzMin = sortedHz.first ?? 0
        let hzMax = sortedHz.last ?? 0
        let summary = String(
            format: "phase=%@ window_s=%.2f frames=%d delivered_fps=%.1f hw_hz_p50=%d hw_hz_min=%d hw_hz_max=%d frame_ms_p50=%.2f frame_ms_p95=%.2f frame_ms_max=%.2f hitches_gt12ms=%d hitches_gt16ms=%d hitches_gt33ms=%d",
            currentPhase, elapsed, sortedMS.count, deliveredFPS, hzP50, hzMin, hzMax, p50MS, p95MS, maxMS, hitchesOver12ms, hitchesOver16ms, hitchesOver33ms
        )
        record(summary, flush: true)
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard !link.isPaused else { return }
        let now = link.timestamp
        if lastTimestamp > 0 {
            let dtMS = (now - lastTimestamp) * 1_000.0
            if dtMS > 0 && dtMS < 2_000 {
                frameIntervalsMS.append(dtMS)
                if dtMS > 12.5 { hitchesOver12ms += 1 }
                if dtMS > 16.8 { hitchesOver16ms += 1 }
                if dtMS > 33.5 { hitchesOver33ms += 1 }
            }
            let hwPeriod = link.targetTimestamp - now
            if hwPeriod > 0.002 && hwPeriod < 0.25 {
                hardwareHzSamples.append(Int((1.0 / hwPeriod).rounded()))
            }
        } else {
            windowStart = now
        }
        lastTimestamp = now

        let elapsed = now - windowStart
        guard elapsed >= 2.0, !frameIntervalsMS.isEmpty else { return }
        flushWindow(elapsed: elapsed)
        windowStart = now
        frameIntervalsMS.removeAll(keepingCapacity: true)
        hardwareHzSamples.removeAll(keepingCapacity: true)
        hitchesOver12ms = 0
        hitchesOver16ms = 0
        hitchesOver33ms = 0
    }
}
