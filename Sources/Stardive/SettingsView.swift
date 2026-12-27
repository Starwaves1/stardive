import AppKit
import StardiveCore
import SwiftUI

struct SettingsView: View {
    @ObservedObject var controller: Controller
    @ObservedObject var theme: ThemeWatcher

    var body: some View {
        SettingsForm(settings: $controller.settings, missing: controller.missingPermissions, usage: controller.usage,
                     connectors: controller.connectors + [.claudeCode], grants: controller.grants, revoke: controller.revoke,
                     openMemory: controller.openMemoryFolder, clearMemory: controller.clearMemory,
                     resetUsage: controller.resetUsage, recheck: controller.refreshPermissions)
            .tint(Color(cgColor: theme.theme.accent(for: CGMainDisplayID()).cgColor))
    }
}

struct SettingsForm: View {
    @Binding var settings: StardiveSettings
    let missing: [Permission]
    var usage = UsageSummary()
    var connectors: [Connector] = []
    var grants = Grants()
    var revoke: (String) -> Void = { _ in }
    var openMemory: () -> Void = {}
    var clearMemory: () -> Void = {}
    var resetUsage: () -> Void = {}
    @State private var confirmingReset = false
    var recheck: () -> Void = {}
    @State private var confirmingClear = false

    static let size = CGSize(width: 460, height: 700)

    var body: some View {
        Form {
            Section("Model") {
                Picker("Claude model", selection: $settings.model) {
                    Text("Sonnet").tag(StardiveSettings.Model.sonnet)
                    Text("Opus").tag(StardiveSettings.Model.opus)
                    Text("Haiku").tag(StardiveSettings.Model.haiku)
                    Text("Opus Fast").tag(StardiveSettings.Model.opusFast)
                }
                note(settings.model == .opusFast
                     ? "Applies to the next task. Opus Fast needs Extra Usage turned on in your Claude account."
                     : "Applies to the next task.")
            }
            Section("Voice") {
                Picker("Listen with", selection: $settings.voiceEngine) {
                    Text("Auto (Wispr Flow when it's running)").tag(VoiceEngine.auto)
                    Text("Wispr Flow").tag(VoiceEngine.wispr)
                    Text("Apple on-device").tag(VoiceEngine.apple)
                }
                note("Applies to hold to talk. Calls always use Apple on-device.")
                Picker("Hold to talk", selection: $settings.talkKey) {
                    ForEach(TalkKey.allCases, id: \.self) { Text($0.label).tag($0) }
                }
            }
            Section("Call mode") {
                Picker("Start or end a call", selection: $settings.callHotkey) {
                    ForEach(CallHotkey.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                Stepper("Send after \(settings.callSilence, specifier: "%.1f") s of silence", value: $settings.callSilence, in: 0.4...5, step: 0.1)
                Toggle("Pause while another app is on a call", isOn: $settings.autoPauseInCalls)
                Toggle("On calls, listen only when I start with \"Stardive\"", isOn: $settings.callWakeWord)
                note("Silence applies from the next call.")
            }
            Section("Replies") {
                Stepper("Text size \(Int(settings.bubbleSize)) pt", value: $settings.bubbleSize, in: 10...40, step: 1)
                Stepper("Stay on screen \(settings.bubbleTime, specifier: "%.2g")×", value: $settings.bubbleTime, in: 0.5...4, step: 0.25)
            }
            Section("Scripts and memory") {
                Toggle("Let Stardive run scripts (sandboxed, no network)", isOn: $settings.scripts)
                Toggle("Memory", isOn: $settings.memory)
                HStack {
                    Button("Open Memory Folder", action: openMemory)
                    Button("Clear All Memory…", role: .destructive) { confirmingClear = true }
                }
                note("Applies to the next task.")
            }
            Section("Usage at API prices (Stardive runs on your subscription)") {
                usageRow("Today", usage.today)
                usageRow("This week", usage.week)
                usageRow("This month", usage.month)
                usageRow("All time", usage.all)
                ForEach(usage.byModel.keys.sorted(), id: \.self) { model in
                    usageRow(model.replacingOccurrences(of: "claude-", with: ""), usage.byModel[model] ?? .init()).font(.caption)
                }
                Button("Reset Usage…", role: .destructive) { confirmingReset = true }
            }
            Section("Connectors and Claude Code (used only when you allow them)") {
                if connectors.isEmpty { note("None found yet; Stardive checks `claude mcp list` when a task starts or Settings opens, at most once an hour.") }
                ForEach(connectors, id: \.id) { connector in
                    HStack {
                        Toggle("\(connector.name), always", isOn: always(connector.id)).disabled(!connector.available)
                        if !connector.available { Text("unavailable").font(.caption).foregroundStyle(.secondary) }
                        if let scope = grants.scope(of: connector.id, always: []), scope != .always {
                            Text(scope == .once ? "this task" : "this session (until quit, call end or 4 h idle)").font(.caption).foregroundStyle(.secondary)
                            Button("Revoke") { revoke(connector.id) }
                        }
                    }
                }
                note("Changes apply when the next task starts.")
            }
            Section("General") {
                Toggle("Match wallpaper", isOn: $settings.matchWallpaper)
                Toggle("Launch Stardive at login", isOn: $settings.launchAtLogin)
                Toggle("Show the panel when a task starts", isOn: $settings.showPanelOnTask)
            }
            Section("Permissions") {
                ForEach(Permission.allCases) { p in
                    HStack {
                        Image(systemName: p.isGranted ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(p.isGranted ? .green : .secondary)
                        Text(p.rawValue)
                        Spacer()
                        if !p.isGranted { Button("Allow…") { p.request() } }
                    }
                }
                Button("Check again", action: recheck)
            }
        }
        .formStyle(.grouped)
        .frame(width: Self.size.width, height: Self.size.height)
        .confirmationDialog("Reset all usage history?", isPresented: $confirmingReset) {
            Button("Reset Usage", role: .destructive, action: resetUsage)
        }
        .confirmationDialog("Delete everything Stardive remembers?", isPresented: $confirmingClear) {
            Button("Clear All Memory", role: .destructive, action: clearMemory)
        } message: {
            Text("This can't be undone.")
        }
    }

    private func always(_ id: String) -> Binding<Bool> {
        Binding(get: { settings.connectorsAlways.contains(id) }, set: { on in
            settings.connectorsAlways.removeAll { $0 == id }
            if on { settings.connectorsAlways.append(id) }
        })
    }

    private func usageRow(_ label: String, _ t: UsageSummary.Totals) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text("≈ \(UsageRecord.dollars(t.usd))" + (t.claudeUSD > 0 ? " (claude \(UsageRecord.dollars(t.claudeUSD)))" : "")
                 + " · \(t.results) results · \(UsageRecord.count(t.tokens.read)) in / \(UsageRecord.count(t.tokens.output)) out")
                .foregroundStyle(.secondary)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
    }
}

/// A plain window that comes to the front even though Stardive has no Dock icon.
@MainActor
final class SettingsWindow {
    private var window: NSWindow?
    private let content: () -> AnyView

    init(content: @escaping () -> AnyView) {
        self.content = content
    }

    func show() {
        if window == nil {
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: SettingsForm.size),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "Stardive Settings"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: content())
            window.center()
            self.window = window
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
    }
}
