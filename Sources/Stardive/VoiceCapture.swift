import AppKit
import CoreAudio
import StardiveCore
import SwiftUI

extension SpeechCapture: Transcriber {}

/// Wispr Flow through its public links only, opened without bringing Wispr forward.
struct WisprApp: WisprLink {
    var isRunning: Bool {
        NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier?.hasPrefix(CallDetector.wisprPrefix) == true }
    }

    func startHandsFree() { open("wispr-flow://start-hands-free") }
    func stopHandsFree() { open("wispr-flow://stop-hands-free") }

    private func open(_ link: String) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        NSWorkspace.shared.open(URL(string: link)!, configuration: configuration)
    }
}

struct AppFocus: FocusTracker {
    func front() -> Int32? { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    var stardiveActive: Bool { NSApp.isActive }

    func restore(_ pid: Int32) {
        guard pid != getpid(), let app = NSRunningApplication(processIdentifier: pid) else { return }
        NSApp.yieldActivation(to: app)
        app.activate()
    }
}

/// CoreAudio's per-process view (macOS 14+): who is using audio input right now.
enum AudioProcesses {
    /// Each property is a round trip to coreaudiod and a call asks every second, so a process that isn't capturing
    /// (nearly all of them) costs only the one that says so.
    static func users() -> [AudioUser] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            guard property(id, kAudioProcessPropertyIsRunningInput, UInt32(0)) == 1,
                  let pid = property(id, kAudioProcessPropertyPID, pid_t(0)) else { return nil }
            return AudioUser(pid: pid, bundleID: bundleID(id),
                             name: NSRunningApplication(processIdentifier: pid)?.localizedName ?? "", input: true)
        }
    }

    private static func property<T: FixedWidthInteger>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: T) -> T? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func bundleID(_ object: AudioObjectID) -> String {
        var address = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr, let value else { return "" }
        return value.takeRetainedValue() as String
    }
}

/// The listening pill beside the pointer. For Wispr it is also the text field Wispr pastes into, and only then can it
/// become key: with Apple, Stardive never takes focus, so no system text-input UI can attach to the pill.
@MainActor
final class CaptureWindow: CapturePanel {
    private let panel = KeyPanel(contentRect: NSRect(origin: .zero, size: PillView.size), styleMask: .borderless, backing: .buffered, defer: false)
    let pill = PillView()

    init() {
        panel.title = Replies.listeningTitle
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = pill
    }

    func show(_ listener: Listener) {
        panel.acceptsKey = false
        if panel.isKeyWindow, listener == .apple {
            StardiveLog.shared.write("voice", "capture panel was key at an Apple hold; dropping its focus")
            panel.makeFirstResponder(nil)
        }
        pill.listener = listener
        let box = BubbleLayout.frame(PillView.size, placement: .pointer, pointer: NSEvent.globalPointer,
                                     screens: NSScreen.screens.map(\.displayBounds))
        pill.restyle(ThemeNow.theme, display: NSScreen.displayID(holding: box))
        panel.setFrame(NSScreen.cocoaRect(box), display: true)
        panel.alphaValue = 1
        panel.orderFrontRegardless()
    }

    /// `NSApp.activate()` is only a request since macOS 14, and the system refuses it while the user works in another app
    /// (the user's key-down went to that app, not to Stardive), so the panel never became key and Wispr had nowhere to type.
    /// The explicit form activates regardless (tested on macOS 26: panel key, real keystrokes land in the field,
    /// and the yield-then-activate restore hands focus back).
    func focus() {
        panel.acceptsKey = true
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(pill.field)
    }

    var isKey: Bool { NSApp.isActive && panel.isKeyWindow && panel.firstResponder === pill.field }
    var text: String { pill.field.string }
    func clearText() { pill.field.string = "" }
    func conceal() { panel.alphaValue = 0 }

    func hide() {
        panel.acceptsKey = false
        panel.orderOut(nil)
        panel.alphaValue = 1
    }
}

final class KeyPanel: NSPanel {
    /// Set only while Wispr needs the field focused.
    var acceptsKey = false
    override var canBecomeKey: Bool { acceptsKey }
}

/// "Listening…" with a tiny Wispr/Apple tag, drawn like a reply bubble.
final class PillView: NSView {
    static let size = CGSize(width: 260, height: 34)

    let field = PasteField()
    private let engineTag = NSTextField(labelWithString: "")
    private let hint = NSTextField(labelWithString: "Listening…")
    var listener: Listener = .apple { didSet { engineTag.stringValue = listener.rawValue } }

    init() {
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        let height = Self.size.height
        hint.font = .systemFont(ofSize: 14, weight: .semibold)
        hint.textColor = NSColor(white: 1, alpha: 0.75)
        hint.frame = NSRect(x: 30, y: (height - 18) / 2, width: 160, height: 18)
        engineTag.font = .systemFont(ofSize: 10, weight: .bold)
        engineTag.textColor = NSColor(white: 1, alpha: 0.55)
        engineTag.alignment = .right
        engineTag.frame = NSRect(x: Self.size.width - 62, y: (height - 13) / 2, width: 50, height: 13)
        field.frame = NSRect(x: 26, y: (height - 20) / 2, width: Self.size.width - 92, height: 20)
        field.drawsBackground = false
        field.font = .systemFont(ofSize: 14, weight: .semibold)
        field.textColor = .white
        field.insertionPointColor = .clear
        field.textContainer?.maximumNumberOfLines = 1
        field.textContainer?.lineBreakMode = .byTruncatingHead
        field.onChange = { [weak self] in self?.hint.isHidden = !($0.isEmpty) }
        [hint, field, engineTag].forEach(addSubview)
        listener = .apple
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    private var theme = Theme(dark: true)
    private var display: UInt32?

    func restyle(_ theme: Theme, display: UInt32?) {
        (self.theme, self.display) = (theme, display)
        let text = theme.text.nsColor
        hint.textColor = text.withAlphaComponent(0.75)
        engineTag.textColor = text.withAlphaComponent(0.55)
        field.textColor = text
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        Pill.background(bounds, theme: theme, display: display)
        let dot = NSRect(x: 13, y: bounds.midY - 4, width: 8, height: 8)
        (listener == .wispr ? NSColor.systemGreen : NSColor.systemOrange).setFill()
        NSBezierPath(ovalIn: dot).fill()
    }
}

/// Stardive has no Edit menu, so Command-V (how Wispr pastes) is handled here, and only that fills the field.
/// No text input context and a clear caret: macOS hangs its caret-side indicators (input source, dictation) on the
/// focused field's input context, and a round system icon showed at this caret once Stardive took focus.
/// Other keys never edit it: after key-up the concealed field can still be focused, and what the user types then, or what
/// Claude types (events tagged `stardiveEventTag`), must not pass for Wispr's transcript.
final class PasteField: NSTextView {
    var onChange: (String) -> Void = { _ in }

    override var inputContext: NSTextInputContext? { nil }

    override func keyDown(with event: NSEvent) {
        guard !Self.fromStardive(event), event.keyCode == Self.escapeKey else { return }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if Self.fromStardive(event) { return true }
        // Wispr's ⌘V for an earlier hold often lands while Right ⌥ is down for the next one, or with Caps Lock on: only
        // Command matters (and no Control).
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard event.keyCode == Self.vKey || event.charactersIgnoringModifiers?.lowercased() == "v",
              flags.contains(.command), !flags.contains(.control) else { return super.performKeyEquivalent(with: event) }
        paste(nil)
        return true
    }

    private static let escapeKey: UInt16 = 53
    private static let vKey: UInt16 = 9

    private static func fromStardive(_ event: NSEvent) -> Bool {
        isStardiveEvent(userData: event.cgEvent?.getIntegerValueField(.eventSourceUserData))
    }

    override func didChangeText() {
        super.didChangeText()
        onChange(string)
    }

    override var string: String {
        didSet { onChange(string) }
    }
}

/// "On call" at the top centre of the display holding the pointer: steady while the user works, clear of the reply
/// bubbles by the pointer, with what the user is saying in small type.
@MainActor
final class CallPillWindow {
    private let window = OverlayWindow.make(frame: .zero, title: Replies.listeningTitle)
    let view = CallPillView()

    init() {
        window.contentView = view
    }

    func show(_ status: CallStatus) {
        guard status != .off else {
            window.orderOut(nil)
            return
        }
        view.status = status
        let pointer = NSEvent.globalPointer
        view.theme = ThemeNow.theme
        let screen = NSScreen.screens.first { $0.displayBounds.contains(pointer) } ?? NSScreen.screens.first
        let display = screen?.displayBounds ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let menuBar = (screen?.frame.maxY ?? 0) - (screen?.visibleFrame.maxY ?? 0)
        let box = CGRect(x: display.midX - CallPillView.size.width / 2, y: display.minY + menuBar + 8,
                         width: CallPillView.size.width, height: CallPillView.size.height)
        view.display = NSScreen.displayID(holding: box)
        window.setFrame(NSScreen.cocoaRect(box), display: true)
        window.orderFrontRegardless()
    }
}

/// The pills' capsule: the theme's surface tinted toward the display's accent, with an accent rim.
enum Pill {
    static func background(_ bounds: NSRect, theme: Theme, display: UInt32?) {
        let accent = theme.accent(for: display)
        let body = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75), xRadius: bounds.height / 2, yRadius: bounds.height / 2)
        theme.surface.mixed(with: accent, by: 0.12).nsColor.setFill()
        body.fill()
        accent.nsColor.withAlphaComponent(0.8).setStroke()
        body.lineWidth = 1.5
        body.stroke()
    }
}

final class CallPillView: NSView {
    static let size = CGSize(width: 360, height: 30)
    var status: CallStatus = .listening(partial: "") { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }

    var theme = Theme(dark: true) { didSet { needsDisplay = true } }
    var display: UInt32?

    override func draw(_ dirtyRect: NSRect) {
        Pill.background(bounds, theme: theme, display: display)
        let paused = status.pausedText != nil
        (paused ? NSColor.systemGray : NSColor.systemRed).setFill()
        NSBezierPath(ovalIn: NSRect(x: 12, y: bounds.midY - 4, width: 8, height: 8)).fill()
        let label = status.pausedText ?? "On call"
        let bold: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .bold), .foregroundColor: theme.text.nsColor]
        let labelSize = (label as NSString).size(withAttributes: bold)
        (label as NSString).draw(at: NSPoint(x: 28, y: (bounds.height - labelSize.height) / 2), withAttributes: bold)
        guard case .listening(let partial) = status, !partial.isEmpty else { return }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingHead
        let small: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .paragraphStyle: style,
                                                    .foregroundColor: theme.text.nsColor.withAlphaComponent(0.75)]
        let x = 28 + labelSize.width + 10
        (partial as NSString).draw(in: NSRect(x: x, y: (bounds.height - 14) / 2, width: bounds.width - x - 14, height: 15), withAttributes: small)
    }
}

/// Where the approval prompt is on screen (global top-left points), for the reply window to stay clear of.
@MainActor
enum PromptArea {
    static var frame: CGRect? {
        didSet { if frame != nil { onShow() } }
    }
    static var onShow: () -> Void = {}
}

/// "Stardive wants Notion to …" by the pointer, with This session / Always / No. Clickable, but never takes focus,
/// and left out of Claude's screenshots.
@MainActor
final class ConnectorPrompt {
    var onAnswer: (ConnectorScope) -> Void = { _ in }
    private let panel = NSPanel(contentRect: NSRect(origin: .zero, size: ConnectorPromptView.size),
                                styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)

    init() {
        panel.title = Replies.windowTitle
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .screenSaver
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    }

    private var shown: ConnectorPromptView?

    func show(connector: Connector, reason: String, near pointer: CGPoint, note: String? = nil, keepOnly: Bool = false) {
        let display = NSScreen.displayID(holding: CGRect(origin: pointer, size: CGSize(width: 1, height: 1)))
        let view = ConnectorPromptView(name: connector.name, reason: reason, note: note, keepOnly: keepOnly, theme: ThemeNow.theme, display: display) { [weak self] scope in
            guard !isStardiveEvent(userData: NSApp.currentEvent?.cgEvent?.getIntegerValueField(.eventSourceUserData)) else { return }
            self?.onAnswer(scope)
        }
        shown = view
        panel.contentView = NSHostingView(rootView: view)
        let box = BubbleLayout.frame(ConnectorPromptView.size, placement: .pointer, pointer: pointer, screens: NSScreen.screens.map(\.displayBounds))
        panel.setFrame(NSScreen.cocoaRect(box), display: true)
        panel.orderFrontRegardless()
        PromptArea.frame = box
    }

    func hide() {
        panel.orderOut(nil)
        shown = nil
        PromptArea.frame = nil
    }

    /// A small "…" while a separate model decides what the user's words meant.
    func thinking(_ on: Bool) {
        guard var view = shown else { return }
        view.thinking = on
        shown = view
        panel.contentView = NSHostingView(rootView: view)
    }
}

struct ConnectorPromptView: View {
    static let size = CGSize(width: 330, height: 120)
    let name: String
    let reason: String
    var note: String?
    /// The keep-it offer after a spoken "always": only Always or Not now.
    var keepOnly = false
    var thinking = false
    var theme = Theme(dark: true)
    var display: UInt32?
    var answer: (ConnectorScope) -> Void = { _ in }

    var body: some View {
        let accent = theme.accent(for: display)
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(LocalizedStringKey(note ?? "Stardive wants **\(name)** to \(reason)")).font(.system(size: 13)).foregroundStyle(Color(cgColor: theme.text.cgColor)).lineLimit(2)
                if thinking { Text("…").font(.system(size: 13, weight: .bold)).foregroundStyle(Color(cgColor: accent.cgColor)) }
            }
            HStack(spacing: 6) {
                if keepOnly {
                    Button("Always") { answer(.always) }.help("From now on; revoke it in Settings")
                    Spacer()
                    Button("Not now", role: .cancel) { answer(.no) }
                } else {
                    Button("This task") { answer(.once) }.help("Only until this task is done")
                    Button("This session") { answer(.session) }.help("Until Stardive quits, the call ends, or 4 hours idle")
                    Button("Always") { answer(.always) }.help("From now on; revoke it in Settings")
                    Spacer()
                    Button("No", role: .cancel) { answer(.no) }
                }
            }
            .controlSize(.small)
            Text(keepOnly ? "Closes by itself in a minute." : "This task: until it's done. This session: until you quit, the call ends or 4 h idle. Or say it holding \(ThemeNow.holdKey.phrase).")
                .lineLimit(2).font(.caption2).foregroundStyle(Color(cgColor: theme.text.cgColor).opacity(0.6))
        }
        .padding(12)
        .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
        .background(Color(cgColor: theme.surface.mixed(with: accent, by: 0.12).cgColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(cgColor: accent.cgColor), lineWidth: 1.5))
        .tint(Color(cgColor: accent.cgColor))
        .environment(\.colorScheme, theme.dark ? .dark : .light)
    }
}
