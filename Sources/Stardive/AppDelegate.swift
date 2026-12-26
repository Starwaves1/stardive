import AppKit
import Combine
import SwiftUI
import StardiveCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controller: Controller!
    private var panel: StardivePanel!
    private var statusItem: NSStatusItem!
    private var drawingWindows: DrawingWindows!
    private var replyWindow: ReplyWindow!
    private var watches: [AnyCancellable] = []
    private let lastReply = NSMenuItem(title: "No replies yet", action: nil, keyEquivalent: "")
    private var callItem: NSMenuItem!
    private let usageItem = NSMenuItem(title: "Today ≈ $0.00 · This week ≈ $0.00", action: nil, keyEquivalent: "")
    private var callPill: CallPillWindow!
    private var settingsWindow: SettingsWindow!
    private let theme = ThemeWatcher()

    func applicationDidFinishLaunching(_ notification: Notification) {
        var options = SessionOptions()
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--fake"), i + 1 < args.count { options.fakeFixture = args[i + 1] }

        drawingWindows = DrawingWindows()
        replyWindow = ReplyWindow()
        replyWindow.onClick = { [weak self] in self?.controller.closeReply() }
        callPill = CallPillWindow()
        controller = Controller(options: options, drawings: DrawingOverlay { [weak self] in self?.drawingWindows.show($0) })
        panel = StardivePanel(content: PanelView(controller: controller, theme: theme))
        controller.onNeedsAttention = { [weak self] in self?.showPanel() }
        controller.onTaskStarted = { [weak self] in self?.showPanel() }
        settingsWindow = SettingsWindow { [controller, theme] in AnyView(SettingsView(controller: controller!, theme: theme)) }
        controller.onOpenSettings = { [weak self] in self?.showSettings() }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.menu = makeMenu()
        watches = [
            controller.$isListening.combineLatest(controller.$agentStatus, controller.$conductor.map(\.lifecycle.phase))
                .map { Controller.shown(listening: $0, agent: $1, phase: $2) }.removeDuplicates().sink { [weak self] in self?.updateIcon($0) },
            controller.$conductor.map(\.replies.current).removeDuplicates().sink { [weak self] in self?.replyWindow.show($0) },
            controller.$usage.sink { [weak self] in self?.usageItem.title = $0.menuLine },
            theme.$theme.removeDuplicates().sink { [weak self] theme in
                guard let self else { return }
                ThemeNow.theme = theme
                replyWindow.restyle()
                callPill.show(controller.call)
            },
            controller.$settings.map(\.matchWallpaper).removeDuplicates().sink { [weak self] in self?.theme.matchWallpaper = $0 },
            controller.$call.removeDuplicates().sink { [weak self] status in
                self?.callPill.show(status)
                self?.callItem.isHidden = status == .off
            },
            controller.$conductor.compactMap(\.replies.last).removeDuplicates().sink { [weak self] in self?.showLastReply($0) },
        ]

        theme.start()
        controller.start()
        if !controller.missingPermissions.isEmpty { showPanel() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.stop()
    }

    private func showPanel() {
        controller.refreshPermissions()
        panel.orderFrontRegardless()
    }

    private func showSettings() {
        controller.refreshConnectors()
        settingsWindow.show()
    }

    private func updateIcon(_ status: Controller.Status) {
        let name = switch status {
        case .listening: "waveform"
        case .working: "bolt.fill"
        case .waitingForYou: "questionmark.bubble"
        default: "arrow.down.to.line"
        }
        statusItem.button?.image = NSImage(systemSymbolName: name, accessibilityDescription: "Stardive")
    }

    private func showLastReply(_ text: String) {
        let oneLine = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        lastReply.title = oneLine.count > 90 ? String(oneLine.prefix(89)) + "…" : oneLine
        lastReply.toolTip = text
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        lastReply.isEnabled = false
        menu.addItem(lastReply)
        usageItem.isEnabled = false
        menu.addItem(usageItem)
        menu.addItem(.separator())
        menu.addItem(item("Show Stardive", #selector(menuShow)))
        menu.addItem(item("Settings…", #selector(menuSettings), key: ","))
        menu.addItem(item("Stop", #selector(menuStop)))
        // Calls start only from the call hotkey; the menu can end one.
        callItem = item("End Call", #selector(menuEndCall))
        callItem.isHidden = true
        menu.addItem(callItem)
        menu.addItem(.separator())
        menu.addItem(item("Show Memory", #selector(menuMemory)))
        menu.addItem(item("Open Memory Folder", #selector(menuMemoryFolder)))
        menu.addItem(item("Open Debug Log", #selector(menuLog)))
        menu.addItem(.separator())
        menu.addItem(item("Quit Stardive", #selector(menuQuit), key: "q"))
        return menu
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    @objc private func menuShow() { showPanel() }
    @objc private func menuStop() { controller.stop() }
    @objc private func menuEndCall() { controller.endCallFromMenu() }
    @objc private func menuSettings() { showSettings() }
    @objc private func menuMemory() {
        controller.showMemory()
        showPanel()
    }
    @objc private func menuMemoryFolder() { controller.openMemoryFolder() }
    @objc private func menuLog() { NSWorkspace.shared.open(StardiveLog.directory.appending(path: "stardive.log")) }
    @objc private func menuQuit() { NSApp.terminate(nil) }
}
