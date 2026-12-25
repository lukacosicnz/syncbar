import SwiftUI
import SyncCore

struct SpeedPane: View {
    var body: some View {
        PaneForm {
            TrafficSection()
            StatusNotice()
            LimitsSection()
            SlowModeSection()
            AutoPauseSection()
        }
    }
}

/// The everyday limits. Syncthing enforces them, so they also hold while SyncBar is quit.
private struct LimitsSection: View {
    @Environment(AppModel.self) private var model
    @Environment(EngineOptionsEditor.self) private var options

    var body: some View {
        Section {
            SpeedLimitRow(title: "Limit download speed", limit: limits.download, suggestion: 4883)
            SpeedLimitRow(title: "Limit upload speed", limit: limits.upload, suggestion: 977)
            ExplainedToggle("Limit on your own network, too", "Servers on the same network as this Mac normally sync at full speed.", isOn: limits.includeLocalNetwork)
                .disabled(current.isUnlimited)
        } header: {
            Text("Limits")
        }
        .disabled(!model.canEditSyncing)
    }

    /// While slow mode is on, Syncthing holds the slow limits, and the normal ones wait in the settings.
    private var current: SpeedLimits {
        let engine = options.draft(model)?.value.limits
        return (model.snapshot.isSlowModeActive ? model.settings.normalLimits ?? engine : engine ?? model.settings.normalLimits) ?? SpeedLimits()
    }

    private var limits: Binding<SpeedLimits> {
        Binding { current } set: { new in
            model.settings.normalLimits = new
            if !model.snapshot.isSlowModeActive { options.draft(model)?.change { $0.limits = new } }
        }
    }
}

private struct SlowModeSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Section {
            ExplainedToggle("Turn on now", "Uses lower limits while you need the connection for something else.", isOn: $model.settings.slowMode.isOn)
            SpeedLimitRow(title: "Limit download speed", limit: $model.settings.slowMode.limits.download, suggestion: 977)
            SpeedLimitRow(title: "Limit upload speed", limit: $model.settings.slowMode.limits.upload, suggestion: 488)
            Toggle(isOn: $model.settings.slowMode.usesSchedule) {
                HStack(spacing: 8) {
                    Text("Turn on by schedule")
                    if model.snapshot.isSlowModeActive, !model.settings.slowMode.isOn { StatusLabel(text: "On now", tone: .active).font(.subheadline) }
                }
            }
            if model.settings.slowMode.usesSchedule { SlowModeSchedule(schedule: $model.settings.slowMode.schedule) }
        } header: {
            Text("Slow mode")
        } footer: {
            Text("SyncBar switches slow mode on and off, so the schedule only works while SyncBar is running.")
        }
    }
}

private struct SlowModeSchedule: View {
    @Binding var schedule: AppSettings.SlowMode.Schedule

    var body: some View {
        LabeledContent {
            HStack(spacing: 6) {
                DatePicker("From", selection: time(\.start), displayedComponents: .hourAndMinute).labelsHidden()
                Text("to").foregroundStyle(.secondary)
                DatePicker("To", selection: time(\.end), displayedComponents: .hourAndMinute).labelsHidden()
            }
        } label: {
            Text("Time")
            if schedule.start == schedule.end { Text("Start and end are the same, so slow mode never turns on.") }
            else if schedule.end < schedule.start { Text("Ends the next day.") }
        }
        Toggle("Weekdays only", isOn: $schedule.weekdaysOnly)
    }

    /// The schedule counts minutes after midnight; the picker wants a date.
    private func time(_ part: WritableKeyPath<AppSettings.SlowMode.Schedule, Int>) -> Binding<Date> {
        Binding {
            let minutes = schedule[keyPath: part]
            return Calendar.current.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: .now) ?? .now
        } set: { date in
            let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
            schedule[keyPath: part] = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        }
    }
}

private struct AutoPauseSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Section {
            rule("On battery power", .battery, $model.settings.pausesOnBattery)
            rule("In Low Power Mode", .lowPowerMode, $model.settings.pausesInLowPowerMode)
            rule("On a personal hotspot", .hotspot, $model.settings.pausesOnHotspot)
            rule("On networks with Low Data Mode", .lowDataMode, $model.settings.pausesInLowDataMode)
        } header: {
            Text("Pause automatically")
        } footer: {
            Text("Syncing resumes by itself afterwards. This also needs SyncBar to be running.")
        }
    }

    private func rule(_ title: LocalizedStringKey, _ reason: PauseState.Reason, _ isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            HStack(spacing: 8) {
                Text(title)
                if model.snapshot.pause?.reason == reason { StatusLabel(text: "Paused now", tone: .neutral).font(.subheadline).foregroundStyle(.secondary) }
            }
        }
    }
}
