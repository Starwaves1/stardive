import AppKit
import StardiveCore

/// Right Option = push-to-talk; Esc twice within `doubleTapWindow` = stop. A modifier talk key held with a key, another
/// modifier or a click is the user's app's shortcut: the hold begins only after `chordGrace` alone, and a chord after that
/// drops it (`onTalkCancelled`). Only the user's own keyboard makes a chord, never Wispr's synthetic ⌘V.
/// The user's mouse and other keys never interrupt Claude: stopping is only ever Esc Esc, holding the talk key, a spoken stop, or
/// Stop. Events Stardive posted for the agent carry `stardiveEventTag` and are ignored.
/// A missed talk-key up is caught by the next down edge or the next hardware modifier change, never by a key-state poll.
@MainActor
final class KeyWatcher {
    static let escape = TalkKeyTracker.escape

    var talkKey = TalkKey.rightOption
    var onOpenSettings: () -> Void = {}
    var onTalkBegan: () -> Void = {}
    var onTalkEnded: () -> Void = {}
    /// A chord took over a live hold: drop it, sending nothing.
    var onTalkCancelled: () -> Void = {}
    var onDoubleEscape: () -> Void = {}
    var onCallToggle: () -> Void = {}
    var callHotkey: CallHotkey = .rightCommand
    private var callTaps = DoubleTap()

    private let doubleTapWindow: TimeInterval = 0.6
    /// How long a modifier talk key must be down alone before it is a hold.
    static let chordGrace: Duration = .milliseconds(150)
    private var grace: Task<Void, Never>?
    private var monitors: [Any] = []
    private var talk = TalkKeyTracker()
    private var lastEscape: TimeInterval = 0

    func start() {
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown, .keyUp]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }) {
            monitors.append(global)
        }
        // A click between the call hotkey's taps makes them not a double tap. Pointer motion isn't watched at all.
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let mouse = NSEvent.addGlobalMonitorForEvents(matching: clicks, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.click(event) }
        }) {
            monitors.append(mouse)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
            return event
        }) {
            monitors.append(local)
        }
    }

    /// Forgets a hold the key events lost track of, without calling `onTalkEnded`. True when one was running.
    @discardableResult
    func resetTalk() -> Bool {
        grace?.cancel()
        grace = nil
        return talk.reset()
    }

    private func callEvent(_ event: NSEvent) -> DoubleTap.Event {
        guard event.type == .flagsChanged, let (code, mask) = callHotkey.key, event.keyCode == code else { return .other }
        return event.modifierFlags.rawValue & mask != 0 ? .down(event.timestamp) : .up(event.timestamp)
    }

    private func click(_ event: NSEvent) {
        guard event.cgEvent?.getIntegerValueField(.eventSourceUserData) != stardiveEventTag else { return }
        _ = callTaps.feed(.other)
        talkAction(talk.pointerClick())
    }

    private func handle(_ event: NSEvent) {
        if event.cgEvent?.getIntegerValueField(.eventSourceUserData) == stardiveEventTag { return }
        if callTaps.feed(callEvent(event)) { onCallToggle() }
        if event.type == .keyDown, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers == ",", NSApp.keyWindow != nil {
            onOpenSettings()
        }
        let kind: TalkKey.EventKind? = switch event.type {
        case .flagsChanged: .flagsChanged
        case .keyDown where !event.isARepeat: .keyDown
        case .keyUp: .keyUp
        default: nil
        }
        if let kind, let edge = talkKey.edge(kind, keyCode: event.keyCode, flags: event.modifierFlags.rawValue) {
            talkAction(talk.feed(edge, at: event.timestamp, flags: event.modifierFlags.rawValue, talkKey: talkKey))
            return
        }
        switch event.type {
        case .flagsChanged:
            talkAction(talk.flagsChanged(event.modifierFlags.rawValue, hardware: Self.isHardware(event), talkKey: talkKey))
        case .keyDown:
            talkAction(talk.chordKey(event.keyCode, hardware: Self.isHardware(event), isRepeat: event.isARepeat))
        default:
            break
        }
        switch event.type {
        case .keyDown where event.keyCode == Self.escape && !event.isARepeat:
            if event.timestamp - lastEscape < doubleTapWindow {
                lastEscape = 0
                onDoubleEscape()
            } else {
                lastEscape = event.timestamp
            }
        default:
            break
        }
    }

    private func talkAction(_ action: TalkKeyTracker.Action) {
        if talk.phase != .pending {
            grace?.cancel()
            grace = nil
        }
        switch action {
        case .none: break
        case .arm:
            grace?.cancel()
            grace = Task { [weak self] in
                try? await Task.sleep(for: Self.chordGrace)
                guard !Task.isCancelled, let self else { return }
                talkAction(talk.graceElapsed())
            }
        case .cancelledPending:
            StardiveLog.shared.write("keys", "talk key pressed with another key: a shortcut, not a hold")
        case .cancelledLive: onTalkCancelled()
        case .began: onTalkBegan()
        case .ended: onTalkEnded()
        case .restarted:
            StardiveLog.shared.write("keys", "talk key down while held: its key-up was missed; ending that hold first")
            // `onTalkEnded` lets go of the hold before it returns, so the new hold begins as after a quick re-press.
            onTalkEnded()
            onTalkBegan()
        }
    }

    /// Posted by the keyboard itself, not by an app: only such an event's flags tell what is physically held. An app
    /// (Wispr's ⌘V) can post through the HID state too, but then the event carries its process ID.
    private static func isHardware(_ event: NSEvent) -> Bool {
        guard let cg = event.cgEvent else { return false }
        return cg.getIntegerValueField(.eventSourceStateID) == Int64(CGEventSourceStateID.hidSystemState.rawValue)
            && cg.getIntegerValueField(.eventSourceUnixProcessID) == 0
    }
}
