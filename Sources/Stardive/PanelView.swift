import AppKit
import StardiveCore
import SwiftUI

struct PanelView: View {
    @ObservedObject var controller: Controller
    @ObservedObject var theme: ThemeWatcher

    var body: some View {
        ChatPanel(status: controller.status, onCall: controller.call != .off, history: controller.history,
                  missing: controller.missingPermissions, memoryTree: controller.memoryTree,
                  holdKey: controller.settings.talkKey, callKey: controller.settings.callHotkey,
                  accent: Color(cgColor: theme.theme.accent(for: CGMainDisplayID()).cgColor), recheck: controller.refreshPermissions,
                  clear: controller.clearHistory, closeMemory: controller.hideMemory, stop: controller.stop)
    }
}

/// Stardive's panel: permissions first when any are missing, otherwise the back-and-forth of this run.
struct ChatPanel: View {
    let status: Controller.Status
    let onCall: Bool
    let history: ChatHistory
    let missing: [Permission]
    var memoryTree: String?
    var holdKey = TalkKey.rightOption
    var callKey = CallHotkey.rightCommand
    /// The wallpaper accent (or the system's), for the user's messages and links.
    var accent = Color.accentColor
    var recheck: () -> Void = {}
    var clear: () -> Void = {}
    var closeMemory: () -> Void = {}
    var stop: () -> Void = {}
    /// Offscreen renders can't draw a ScrollView's contents.
    var scrolls = true

    static let size = CGSize(width: 380, height: 520)

    /// The empty-panel hint, naming the keys set in Settings.
    static func hint(holdKey: TalkKey, callKey: CallHotkey) -> String {
        let call = callKey.phrase.map { ", or \($0) for a hands-free call" } ?? ""
        return "Hold \(holdKey.phrase) and say what you want\(call). Replies appear by the pointer; the whole conversation shows here."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if !missing.isEmpty {
                setup
            } else if let memoryTree {
                memory(memoryTree)
            } else if history.isEmpty {
                Text(Self.hint(holdKey: holdKey, callKey: callKey))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else if scrolls {
                ChatScroll(history: history, accent: accent)
            } else {
                ChatLog(history: history, accent: accent).frame(maxHeight: .infinity, alignment: .bottom).clipped()
            }
            footer
        }
        .padding(14)
        .frame(width: Self.size.width, height: Self.size.height)
        .tint(accent)
    }

    private var header: some View {
        HStack {
            Text("Stardive").font(.headline)
            Spacer()
            if !history.isEmpty {
                Text("Clear").font(.caption).foregroundStyle(accent).onTapGesture(perform: clear)
            }
            Text(statusText)
                .font(.caption.weight(.medium))
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(statusColor.opacity(0.18), in: Capsule())
                .foregroundStyle(statusColor)
        }
    }

    private func memory(_ tree: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Memory").font(.callout.weight(.semibold))
                Spacer()
                Text("Back to chat").font(.caption).foregroundStyle(accent).onTapGesture(perform: closeMemory)
            }
            ScrollView {
                Text(tree).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Stardive needs a few permissions, once:").font(.callout)
            ForEach(Permission.allCases) { p in
                HStack {
                    Image(systemName: p.isGranted ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(p.isGranted ? .green : .secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(p.rawValue)
                        Text(p.why(holdKey: holdKey)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !p.isGranted { Button("Allow…") { p.request() } }
                }
            }
            Button("Check again", action: recheck)
            Spacer()
        }
    }

    private var footer: some View {
        HStack {
            Text("Esc Esc stops").font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button(role: .destructive, action: stop) {
                Label("Stop", systemImage: "stop.fill")
            }
            .disabled([.ready, .stopped].contains(status))
        }
    }

    private var statusText: String {
        switch status {
        case .ready, .stopped: onCall ? "On call" : status == .ready ? "Ready" : "Stopped"
        case .listening: "Listening"
        case .working: "Working"
        case .waitingForYou: "Waiting"
        }
    }

    /// Every active state wears the wallpaper accent; idle is grey and Stopped stays red.
    private var statusColor: Color {
        switch status {
        case .ready: onCall ? accent : .secondary
        case .stopped: onCall ? accent : .red
        case .listening, .working, .waitingForYou: accent
        }
    }
}

/// Follows the newest message unless the user has scrolled up to read. The anchor does the following: `scrollTo` stops
/// short in a lazy stack, whose heights are estimates until its rows are built.
struct ChatScroll: View {
    let history: ChatHistory
    var accent = Color.accentColor

    var body: some View {
        ScrollView { ChatLog(history: history, accent: accent) }
            .defaultScrollAnchor(.bottom)
    }
}

struct ChatLog: View {
    let history: ChatHistory
    var accent = Color.accentColor

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 8) {
            ForEach(history.entries) { ChatRow(entry: $0, accent: accent) }
        }
        .padding(.vertical, 2)
    }
}

/// One view per entry, so the lazy stack can count its rows without building them.
struct ChatRow: View {
    let entry: ChatHistory.Entry
    var accent = Color.accentColor

    var body: some View {
        content.help(entry.at.formatted(date: .omitted, time: .standard))
    }

    @ViewBuilder
    private var content: some View {
        switch entry.kind {
        case .user(let text):
            Text(text)
                .textSelection(.enabled)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(accent.opacity(0.22), in: RoundedRectangle(cornerRadius: 10))
                .frame(maxWidth: 280, alignment: .trailing)
                .frame(maxWidth: .infinity, alignment: .trailing)
        case .stardive(let text, let steps):
            VStack(alignment: .leading, spacing: 4) {
                if !text.isEmpty {
                    Text(text)
                        .textSelection(.enabled)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                }
                if !steps.isEmpty { StepList(steps: steps) }
                if let note = entry.note { Text(note).font(.caption2).foregroundStyle(.tertiary) }
            }
            .frame(maxWidth: 300, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        case .newConversation:
            HStack {
                VStack { Divider() }
                Text("New conversation").font(.caption2).foregroundStyle(.tertiary).fixedSize()
                VStack { Divider() }
            }
        }
    }
}

struct StepList: View {
    let steps: [String]
    @State private var open = true

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Label("\(steps.count) step\(steps.count == 1 ? "" : "s")", systemImage: open ? "chevron.down" : "chevron.right")
                .contentShape(Rectangle())
                .onTapGesture { open.toggle() }
            if open {
                ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                    Text(step).padding(.leading, 14)
                }
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}

final class StardivePanel: NSPanel {
    init(content: some View) {
        super.init(
            contentRect: NSRect(origin: .zero, size: ChatPanel.size),
            styleMask: [.nonactivatingPanel, .titled, .closable, .fullSizeContentView, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        title = "Stardive"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        level = .floating
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isOpaque = false
        backgroundColor = .clear
        contentView = Self.glass(around: NSHostingView(rootView: content))
        placeTopRight()
    }

    /// The system's glass on macOS 26+, else a vibrant material: both pick up the wallpaper like system panels do.
    static func glass(around content: NSView) -> NSView {
        if #available(macOS 26, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = 16
            glass.contentView = content
            return glass
        }
        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        content.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: effect.leadingAnchor), content.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            content.topAnchor.constraint(equalTo: effect.topAnchor), content.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
        ])
        return effect
    }

    private func placeTopRight() {
        guard let screen = NSScreen.main?.visibleFrame else { return }
        setFrameOrigin(NSPoint(x: screen.maxX - frame.width - 16, y: screen.maxY - frame.height - 16))
    }
}
