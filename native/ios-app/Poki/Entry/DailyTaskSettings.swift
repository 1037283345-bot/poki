import SwiftUI
import UserNotifications

@MainActor
struct DailyTaskSettings: View {
    @Environment(\.dismiss) private var dismissDailyTasks
    private let tasks = DailyTask.shared
    @State private var editing: DailyTask.Plan?
    @State private var updating: UUID?
    @State private var saveFailed = false
    @State private var notificationsOff = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        List {
            if !tasks.isAvailable {
                Section {
                    Text("Couldn’t load daily tasks")
                    Button("Try Again") { DailyTaskNotice.schedulesChanged() }
                } footer: {
                    Text("Your saved schedules are unchanged. Try again.")
                }
            }
            Section {
                NavigationLink {
                    DailyTaskEditor(plan: nil, dismissDailyTasks: dismissDailyTasks).settingsPage()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "plus")
                        Text("Add Daily Task")
                    }
                    .font(.allo(.body, .semibold))
                    .foregroundStyle(Tint.blueText)
                    .frame(minHeight: 36)
                }
                .disabled(!tasks.isAvailable || tasks.plans.count >= DailyTask.capacity)
                .accessibilityIdentifier("dailyTask.add")
            } footer: {
                if tasks.plans.count >= DailyTask.capacity {
                    Text("Delete a daily task before adding another.")
                }
            }

            Section {
                if tasks.isAvailable && tasks.plans.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "clock").font(.largeTitle)
                        Text("No daily tasks yet.")
                    }
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 32)
                    .listRowBackground(Color.clear)
                }
                ForEach(tasks.plans.sorted { ($0.hour, $0.minute) < ($1.hour, $1.minute) }) { plan in
                    row(plan)
                }
            }
        }
        .navigationTitle(AppLocalization.text("Daily Tasks"))
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $editing) { plan in
            DailyTaskEditor(plan: plan, dismissDailyTasks: dismissDailyTasks).settingsPage()
        }
        .alert("Couldn’t update the schedule", isPresented: $saveFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Try again from Daily Tasks.")
        }
        .alert("Allow notifications so Poki can remind you when it isn’t open.", isPresented: $notificationsOff) {
            Button("Open Notification Settings") {
                if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func row(_ plan: DailyTask.Plan) -> some View {
        let title = plan.name ?? plan.prompt
        let time = Self.time(for: plan).formatted(.dateTime.hour().minute().locale(AppLocalization.locale))
        return HStack(spacing: 12) {
            Button { editing = plan } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: title).lineLimit(2)
                    Text("Every day \(time)").font(.allo(.subheadline)).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(updating == plan.id)
            .accessibilityIdentifier("dailyTask.edit")
            Toggle(isOn: Binding(get: { plan.isEnabled }, set: { update(plan, enabled: $0) })) {
                Text(verbatim: title)
            }
            .labelsHidden()
            .fixedSize()
            .disabled(updating != nil)
            .accessibilityIdentifier("dailyTask.toggle")
        }
    }

    private func update(_ plan: DailyTask.Plan, enabled: Bool) {
        guard updating == nil, plan.isEnabled != enabled else { return }
        updating = plan.id
        Task {
            defer { updating = nil }
            do {
                let saved = try await DailyTaskNotice.save(plan.settingEnabled(enabled), replacing: plan.noticeID)
                if !saved { notificationsOff = true }
            } catch {
                saveFailed = true
            }
        }
    }

    fileprivate static func time(for plan: DailyTask.Plan?) -> Date {
        DailyTask.localCalendar.date(bySettingHour: plan?.hour ?? 9, minute: plan?.minute ?? 0,
                                     second: 0, of: .now) ?? .now
    }
}

@MainActor
private struct DailyTaskEditor: View {
    private enum Action { case save, configure, manual }
    private enum Phase: Equatable {
        case idle, working, notificationsOff
        case setupFailed(String)
    }

    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    @State private var plan: DailyTask.Plan?
    @State private var name: String
    @State private var prompt: String
    @State private var time: Date
    @State private var enabled: Bool
    @State private var autoUnlockWhenLocked: Bool
    @State private var phase = Phase.idle
    @State private var saveFailed = false
    @State private var shortcutsUnavailable = false
    @State private var confirmingRemoval = false
    @State private var guideExpanded = false
    private let dismissDailyTasks: DismissAction
    private static let actionTint = Color(light: 0x0064CF, dark: 0x76B7FF)

    init(plan: DailyTask.Plan?, dismissDailyTasks: DismissAction) {
        self.dismissDailyTasks = dismissDailyTasks
        _plan = State(initialValue: plan)
        _name = State(initialValue: plan?.name ?? "")
        _prompt = State(initialValue: plan?.prompt ?? "")
        _time = State(initialValue: DailyTaskSettings.time(for: plan))
        _enabled = State(initialValue: plan?.isEnabled ?? true)
        _autoUnlockWhenLocked = State(initialValue: plan?.autoUnlockWhenLocked ?? true)
    }

    var body: some View {
        Form {
            Section {
                TextField("What should Poki do? (required)", text: $prompt, axis: .vertical)
                    .lineLimit(2...6)
                    .accessibilityIdentifier("dailyTask.prompt")
                DatePicker("Every day at", selection: $time, displayedComponents: .hourAndMinute)
                    .accessibilityIdentifier("dailyTask.time")
                Toggle("Enable Task", isOn: $enabled)
                    .accessibilityIdentifier("dailyTask.enabled")
                if enabled && model.supportsAutoUnlock {
                    if model.autoUnlock.enabled && !model.autoUnlock.needsPasscode && !model.autoUnlock.deletionFailed {
                        Toggle("Auto Unlock When Locked", isOn: $autoUnlockWhenLocked)
                            .accessibilityIdentifier("dailyTask.autoUnlock")
                    } else {
                        NavigationLink {
                            AutoUnlockSettingsView().settingsPage()
                        } label: {
                            HStack {
                                Text("Auto Unlock When Locked")
                                Spacer()
                                Text("Go to Settings")
                                    .font(.allo(.subheadline))
                                    .foregroundStyle(Tint.blueText)
                            }
                        }
                        .accessibilityIdentifier("dailyTask.autoUnlockSettings")
                    }
                }
            }
            Section {
                TextField("Reminder name (optional)", text: $name)
                    .accessibilityIdentifier("dailyTask.name")
            }
            if enabled {
                Section {
                    automation
                        .listRowInsets(EdgeInsets(top: 16, leading: 16, bottom: 0, trailing: 16))
                }
            }
            if hasChanges {
                Section {
                    Button { perform(.save) } label: {
                        saveLabel
                            .font(.allo(.body, .semibold))
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(.rect)
                    }
                    .tint(Self.actionTint)
                    .disabled(trimmedPrompt.isEmpty || phase == .notificationsOff)
                    .accessibilityIdentifier("dailyTask.save")
                }
            }
            if plan != nil {
                Section {
                    Button(role: .destructive) { confirmingRemoval = true } label: {
                        Text("Delete Schedule")
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(.rect)
                    }
                    .accessibilityIdentifier("dailyTask.delete")
                }
            }
        }
        .disabled(phase == .working)
        .navigationBarBackButtonHidden(phase == .working)
        .listSectionSpacing(.custom(16))
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(plan == nil ? AppLocalization.text("Add Daily Task") : AppLocalization.text("Edit Daily Task"))
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: enabled) { phase = .idle }
        .onChange(of: time) {
            guideExpanded = false
            if case .setupFailed = phase { phase = .idle }
        }
        .onChange(of: hasChanges) {
            if hasChanges && phase != .notificationsOff { phase = .idle }
        }
        .task(id: scenePhase) {
            guard scenePhase == .active, phase == .notificationsOff else { return }
            let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
            if status != .denied && phase == .notificationsOff { phase = .idle }
        }
        .alert("Couldn’t update the schedule", isPresented: $saveFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Try again from Daily Tasks.")
        }
        .alert("Couldn’t open Shortcuts.", isPresented: $shortcutsUnavailable) {
            Button("OK", role: .cancel) {}
        }
        .confirmationDialog("Delete “\(deletionTitle)”?", isPresented: $confirmingRemoval, titleVisibility: .visible) {
            Button("Delete Schedule", role: .destructive, action: delete)
                .accessibilityIdentifier("dailyTask.confirmDelete")
            Button("Cancel", role: .cancel) {}
        }
    }

    private var deletionTitle: String { String((plan?.name ?? plan?.prompt ?? "").prefix(30)) }
    private var trimmedPrompt: String { prompt.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var hour: Int { DailyTask.localCalendar.component(.hour, from: time) }
    private var minute: Int { DailyTask.localCalendar.component(.minute, from: time) }

    private var timeChanged: Bool {
        guard let plan else { return false }
        return plan.hour != hour || plan.minute != minute
    }

    private var hasChanges: Bool {
        guard let plan else { return true }
        return timeChanged || plan.isEnabled != enabled || plan.autoUnlockWhenLocked != autoUnlockWhenLocked
            || trimmedPrompt != plan.prompt || trimmedName != (plan.name ?? "")
    }

    private var hasAutomation: Bool {
        DailyTask.shared.hasAutomation(hour: hour, minute: minute)
    }

    private var saveLabel: Text {
        if enabled && !hasAutomation && (plan?.isEnabled != true || timeChanged) {
            return Text("Save to Poki Only")
        }
        return plan == nil ? Text("Save") : Text("Save Changes")
    }

    private var automation: some View {
        let configured = hasAutomation
        let receipt = timeChanged ? nil : plan.flatMap { DailyTask.shared.shortcutReceipt(for: $0) }
        return VStack(alignment: .leading, spacing: 0) {
            Text("Shortcuts Automation").fontWeight(.semibold)
                .accessibilityAddTraits(.isHeader)
                .padding(.bottom, 8)
            if configured {
                Text("Configured for \(clock)")
                    .foregroundStyle(Tint.greenInk)
                    .accessibilityIdentifier("dailyTask.timeConfigured")
                    .padding(.bottom, 8)
            }
            Text("Tasks at the same time share one automation. Only new times need setup.")
                .font(.allo(.subheadline)).foregroundStyle(.secondary)
                .padding(.bottom, 16)
            if let due = receipt?.dueAt {
                Group {
                    if let started = receipt?.startedAt {
                        Text("This task last started \(timestamp(started)).")
                    } else {
                        Text("Poki received a run request for this task \(timestamp(due)).")
                    }
                }
                .font(.allo(.subheadline))
                .accessibilityIdentifier("dailyTask.receipt")
                .padding(.bottom, 16)
            }
            if phase == .notificationsOff {
                failure(Text("Notifications Are Off"), Text("Allow Poki to send notifications, then try saving again."))
                Button("Open Notification Settings") {
                    if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
                }
                .padding(.bottom, 16)
            } else if !configured {
                setup
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var setup: some View {
        if case .setupFailed(let message) = phase {
            failure(Text("Task saved. Couldn’t start automation setup."), Text(verbatim: message))
        }
        Button { perform(.configure) } label: {
            HStack {
                if phase == .working { ProgressView().tint(.white) }
                if case .setupFailed = phase {
                    Text("Retry Setup")
                } else {
                    Text("Let Poki Set It Up")
                }
            }
            .font(.allo(.body, .semibold))
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(Color(hex: 0x0064CF), in: Capsule())
        }
        .buttonStyle(.plain)
        .opacity(trimmedPrompt.isEmpty ? 0.5 : 1)
        .disabled(trimmedPrompt.isEmpty)
        .accessibilityIdentifier("dailyTask.configureAutomation")

        Button { guideExpanded.toggle() } label: {
            HStack {
                Text("Manual Setup")
                Spacer()
                Image(systemName: guideExpanded ? "chevron.down" : "chevron.forward")
                    .font(.allo(.footnote, .semibold))
                    .foregroundStyle(.tertiary)
            }
            .frame(minHeight: 58)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityValue(guideExpanded ? Text("Expanded") : Text("Collapsed"))
        .accessibilityIdentifier("dailyTask.automationGuide")
        if guideExpanded { manualSetup }
    }

    private func failure(_ title: Text, _ message: Text) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            title.fontWeight(.medium)
            message.font(.allo(.subheadline)).foregroundStyle(.secondary)
        }
        .padding(.bottom, 16)
    }

    private func timestamp(_ date: Date) -> String {
        let locale = AppLocalization.locale
        if DailyTask.localCalendar.isDateInToday(date) {
            let clock = date.formatted(.dateTime.hour().minute().locale(locale))
            return AppLocalization.text("today at \(clock)")
        }
        return date.formatted(.dateTime.year().month().day().hour().minute().locale(locale))
    }

    private var clock: String {
        time.formatted(.dateTime.hour().minute().locale(AppLocalization.locale))
    }

    private var manualSetup: some View {
        VStack(spacing: 0) {
            detail(Text("Time of Day"), Text("Every day \(clock)"))
            detail(Text("Run Mode"), Text("Run Immediately"))
            detail(Text("Action"), Text("Run Due Poki Tasks", tableName: "Entry"))
            detail(Text("Allow Running When Locked"), Text("On by default"))
            detail(Text("Run While Locked"), Text("Requires Automatic Unlock in Poki"))
            Divider()
            Button { perform(.manual) } label: {
                Text("Save and Open Shortcuts")
                    .font(.allo(.body, .semibold))
                    .foregroundStyle(Self.actionTint)
                    .frame(maxWidth: .infinity, minHeight: 54)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(trimmedPrompt.isEmpty)
            .accessibilityIdentifier("dailyTask.openShortcuts")
        }
        .font(.allo(.subheadline))
    }

    private func detail(_ title: Text, _ value: Text) -> some View {
        VStack(spacing: 0) {
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    title.foregroundStyle(.secondary).fixedSize()
                    Spacer(minLength: 0)
                    value.fixedSize()
                }
                VStack(alignment: .leading, spacing: 4) {
                    title.foregroundStyle(.secondary)
                    value
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 10)
            .frame(minHeight: 42)
            .accessibilityElement(children: .combine)
        }
    }

    private func perform(_ action: Action) {
        guard phase != .working, !trimmedPrompt.isEmpty else { return }
        phase = .working
        Task {
            defer { if phase == .working { phase = .idle } }
            do {
                guard let saved = try await saveIfNeeded() else {
                    phase = .notificationsOff
                    AppLog.shared.add("daily-task", "notification permission denied")
                    return
                }
                let configured = DailyTask.shared.hasAutomation(hour: saved.hour, minute: saved.minute)
                switch configured ? .save : action {
                case .save:
                    dismiss()
                case .manual:
                    guard let url = URL(string: "shortcuts://"), await UIApplication.shared.open(url) else {
                        shortcutsUnavailable = true
                        return
                    }
                    dismiss()
                case .configure:
                    await configure(saved)
                }
            } catch {
                saveFailed = true
            }
        }
    }

    private func saveIfNeeded() async throws -> DailyTask.Plan? {
        if let plan, !hasChanges {
            if enabled, await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied {
                return nil
            }
            return plan
        }
        let updated = DailyTask.Plan(id: plan?.id ?? UUID(), name: trimmedName.isEmpty ? nil : trimmedName,
                                     prompt: trimmedPrompt, hour: hour, minute: minute, isEnabled: enabled,
                                     autoUnlockWhenLocked: autoUnlockWhenLocked)
        guard try await DailyTaskNotice.save(updated, replacing: plan?.noticeID) else { return nil }
        plan = updated
        AppLog.shared.add("daily-task", "schedule saved")
        return updated
    }

    private func configure(_ saved: DailyTask.Plan) async {
        AppLog.shared.add("daily-task", "starting automation setup")
        do {
            try await DailyTaskAutomation.start(saved)
            dismissDailyTasks()
        } catch {
            phase = .setupFailed(error.localizedDescription)
            AppLog.shared.add("daily-task", "automation setup could not start")
        }
    }

    private func delete() {
        guard phase != .working, let plan else { return }
        do {
            try DailyTaskNotice.cancel(plan)
            dismiss()
        } catch { saveFailed = true }
    }
}
