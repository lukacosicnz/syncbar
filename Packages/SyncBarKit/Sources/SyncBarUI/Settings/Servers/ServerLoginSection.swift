import ServerSetup
import SwiftUI
import SyncCore
import SyncthingKit

/// How SyncBar gets onto the server itself, and how busy it is there. Syncthing's connection doesn't tell that.
struct ServerLoginSection: View {
    var server: Server
    /// Counts up with every change, for others who need the login.
    @Binding var changes: Int

    @Environment(AppModel.self) private var model
    /// The login that works.
    @State private var known: SSHTarget?
    @State private var text = ""
    @State private var error: String?

    var body: some View {
        let new = text.trimmingCharacters(in: .whitespacesAndNewlines), isRunning = model.isRunning(activity)
        Section {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    TextField("SSH address", text: $text, prompt: Text(verbatim: "user@example.com"))
                        .autocorrectionDisabled()
                        .onSubmit { save(new) }
                        .disabled(isRunning)
                    if isRunning {
                        ProgressView().controlSize(.small)
                    } else if new != known?.text ?? "" {
                        Button(new.isEmpty ? "Forget" : "Log In") { save(new) }
                    }
                }
                if let error { InputError(error) }
            }
            .onChange(of: text) { error = nil }
            if let known { HealthRows(server: server).id(known) }
        } header: {
            Text("Login").task(id: server.id) { await load() }
        } footer: {
            Text("What you type after “ssh” in Terminal. SyncBar uses it to see how busy \(server.name) is, which folders it has, and why files don’t arrive there.")
        }
    }

    private var activity: AppModel.Activity { .other("login-\(server.id)") }

    private func load() async {
        known = await model.service.sshTarget(for: server.id)
        text = known?.text ?? ""
    }

    private func save(_ new: String) {
        guard new != known?.text ?? "" else { return }
        let target = SSHTarget(parsing: new)
        guard new.isEmpty || target != nil else {
            error = String(localized: "Enter it the way you log in from Terminal, such as user@example.com.")
            return
        }
        Task {
            guard await model.perform(activity, failureTitle: "Couldn’t log in to \(server.name)", { [id = server.id] in try await $0.setSSHTarget(target, for: id) }) else { return }
            await load()
            changes += 1
        }
    }
}

private struct HealthRows: View {
    var server: Server
    @Environment(AppModel.self) private var model
    @State private var report = HealthReport()

    var body: some View {
        Group {
            if let failure = report.failure {
                LabeledContent("CPU and memory") { Text(verbatim: failure).foregroundStyle(.secondary) }
            } else {
                LabeledContent("CPU") { Text(verbatim: report.health?.processorText ?? "…") }
                LabeledContent("Memory") { Text(verbatim: report.health?.memoryText ?? "…") }
                if let battery = report.health?.battery {
                    LabeledContent("Battery") { Text(verbatim: "\(battery.levelText), \(battery.powerText)") }
                }
            }
        }
        .monospacedDigit()
        .taskWhileVisible { await follow() }
    }

    /// Tries again now and then: the server may only be asleep.
    private func follow() async {
        while !Task.isCancelled {
            guard let readings = await model.service.health(of: server.id) else { return }
            do {
                for try await health in readings { report.note(health) }
            } catch {
                guard !Task.isCancelled else { return }
                report.note(error)
            }
            try? await Task.sleep(for: .seconds(30))
        }
    }
}
