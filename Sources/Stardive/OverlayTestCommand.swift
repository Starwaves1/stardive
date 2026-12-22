import AppKit
import SwiftUI
import StardiveCore

/// `stardive overlay-test DIR [--size WxH] [--backdrop PNG] [--pointer X,Y]`: the app's overlay half with no windows on screen.
/// Writes DIR/pointer-reply.png and DIR/pointer-reply-corner.png (plain replies beside the pointer, then beside one
/// in the bottom-right corner), DIR/listening-*.png (the push-to-talk pill) and DIR/call-*.png (the call pill), then listens on DIR/overlay.sock and writes DIR/NN-draw|clear|say.png after every request:
/// backdrop, drawings, the current reply and a cursor at the pointer.
@MainActor
enum OverlayTestCommand {
    static func run(_ args: [String]) -> Never {
        guard let dir = args.first else {
            print("usage: Stardive overlay-test DIR [--size WxH] [--backdrop PNG] [--pointer X,Y]")
            exit(2)
        }
        let out = URL(fileURLWithPath: dir)
        let size = pair(value(args, "--size"), "x").map { CGSize(width: $0.x, height: $0.y) } ?? CGDisplayBounds(CGMainDisplayID()).size
        let pointer = pair(value(args, "--pointer"), ",") ?? CGPoint(x: size.width / 2, y: size.height / 2)
        let backdrop = value(args, "--backdrop").flatMap { NSImage(contentsOfFile: $0)?.cgImage(forProposedRect: nil, context: nil, hints: nil) }
        let canvas = Canvas(size: size, backdrop: backdrop)

        NSApplication.shared.setActivationPolicy(.prohibited)
        let corner = CGPoint(x: size.width - 20, y: size.height - 20)
        for (name, p) in [("pointer-reply", pointer), ("pointer-reply-corner", corner)] {
            var replies = Replies()
            replies.say(Bubble("Opening Safari, then the bookmarks bar."), pointer: p, at: Date())
            canvas.write(drawings: [], reply: replies.current, pointer: p, to: out.appending(path: "\(name).png"))
        }
        let pills: [(String, Listener, String)] = [
            ("listening-wispr", .wispr, ""), ("listening-apple", .apple, ""),
            ("listening-wispr-pasted", .wispr, "open Safari and look up flights to Denver"),
        ]
        for (name, listener, text) in pills {
            let pill = PillView()
            pill.listener = listener
            pill.field.string = text
            let box = BubbleLayout.frame(PillView.size, placement: .pointer, pointer: pointer, screens: [CGRect(origin: .zero, size: size)])
            canvas.write(drawings: [], reply: nil, pointer: pointer, view: (pill, box), to: out.appending(path: "\(name).png"))
        }
        writePanels(to: out)
        writeSettings(to: out)
        writeRequests(to: out)
        writeCursor(to: out)
        writeThemes(to: out)
        let calls: [(String, CallStatus)] = [
            ("call-on", .listening(partial: "")), ("call-partial", .listening(partial: "move spotify to the other monitor and make it")),
            ("call-paused", .paused),
        ]
        for (name, status) in calls {
            let pill = CallPillView(frame: NSRect(origin: .zero, size: CallPillView.size))
            pill.status = status
            let box = CGRect(x: (size.width - CallPillView.size.width) / 2, y: 25 + 8, width: CallPillView.size.width, height: CallPillView.size.height)
            canvas.write(drawings: [], reply: nil, pointer: pointer, view: (pill, box), to: out.appending(path: "\(name).png"))
        }

        let state = State(canvas: canvas, pointer: pointer, out: out)
        let server: OverlayServer
        do {
            server = try OverlayServer(path: out.appending(path: "overlay.sock").path) { request, _ in
                await MainActor.run { state.apply(request) }
            }
        } catch {
            print("\(error)")
            exit(1)
        }

        print("listening on \(out.appending(path: "overlay.sock").path)")
        fflush(stdout)
        withExtendedLifetime(server) { NSApplication.shared.run() }
        exit(0)
    }

    @MainActor
    final class State {
        let canvas: Canvas
        let pointer: CGPoint
        let out: URL
        var board = DrawingBoard()
        var replies = Replies()
        var step = 0

        init(canvas: Canvas, pointer: CGPoint, out: URL) {
            (self.canvas, self.pointer, self.out) = (canvas, pointer, out)
        }

        func apply(_ request: OverlayRequest) -> OverlayReply {
            let hooks = OverlayHooks(say: { self.replies.say($0, pointer: self.pointer, at: Date()) }, inputPaused: { false }, saidHost: { _ in false }, isLive: { true })
            let reply = board.apply(request, hooks)
            let kind: String
            switch request {
            case .draw: kind = "draw"
            case .clear: kind = "clear"
            case .say: kind = "say"
            case .inputGate, .saidHost, .step, .requestConnector, .requestClaudeCode, .endCall, .cursorMove, .cursorHide: return reply
            }
            step += 1
            canvas.write(drawings: board.drawings, reply: replies.current, pointer: pointer,
                         to: out.appending(path: String(format: "%02d-%@.png", step, kind)))
            return reply
        }
    }

    @MainActor
    struct Canvas {
        let size: CGSize
        let backdrop: CGImage?

        func write(drawings: [Drawing], reply: Replies.Reply?, pointer: CGPoint, view: (NSView, CGRect)? = nil, to url: URL) {
            guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return }
            if let backdrop { ctx.draw(backdrop, in: CGRect(origin: .zero, size: size)) }
            ctx.translateBy(x: 0, y: size.height)
            ctx.scaleBy(x: 1, y: -1)
            OverlayRenderer.draw(drawings, in: ctx, origin: .zero)
            if let bubble = reply?.bubble {
                let (box, _) = OverlayRenderer.layout(bubble, pointer: pointer, screens: [CGRect(origin: .zero, size: size)])
                OverlayRenderer.draw(bubble, box: box, in: ctx, origin: .zero)
            }
            if let (view, box) = view, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                if let image = rep.cgImage {
                    ctx.saveGState()
                    ctx.translateBy(x: box.minX, y: box.maxY)
                    ctx.scaleBy(x: 1, y: -1)
                    ctx.draw(image, in: CGRect(origin: .zero, size: box.size))
                    ctx.restoreGState()
                }
            }
            cursor(at: pointer, ctx)
            guard let image = ctx.makeImage(), let png = try? OverlayRenderer.png(image) else { return }
            try? png.write(to: url)
        }

        private func cursor(at p: CGPoint, _ ctx: CGContext) {
            let outline: [(CGFloat, CGFloat)] = [(0, 0), (0, 17), (4, 13), (7, 20), (10, 19), (7, 12), (12, 12)]
            ctx.beginPath()
            ctx.addLines(between: outline.map { CGPoint(x: p.x + $0.0, y: p.y + $0.1) })
            ctx.closePath()
            ctx.setFillColor(.white)
            ctx.setStrokeColor(.black)
            ctx.setLineWidth(1)
            ctx.drawPath(using: .fillStroke)
        }
    }

    /// The panel with a sample conversation, and empty, as DIR/panel-chat.png and DIR/panel-empty.png.
    private static func writePanels(to out: URL) {
        let t0 = Date()
        var history = ChatHistory()
        history.userSaid("Move Spotify to the other monitor and make it full screen", at: t0)
        for step in ["listed displays", "moved Spotify to DELL U2720Q", "full screen Spotify"] { history.step(step, at: t0 + 2) }
        history.stardiveSaid("Done ✓ Spotify is full screen on the Dell.", at: t0 + 4)
        history.userSaid("Now play my Discover Weekly", at: t0 + 30)
        for step in ["clicked", "typed 15 chars", "pressed return", "double-clicked"] { history.step(step, at: t0 + 32) }
        history.stardiveSaid("Playing Discover Weekly.", at: t0 + 35)
        history.newConversation(at: t0 + 900)
        history.userSaid("What's on my calendar tomorrow?", at: t0 + 900)
        history.step("opened Calendar", at: t0 + 901)
        history.stardiveSaid("Two things: dentist at 9:30 and Sam's call at 2. Want me to circle them?", at: t0 + 905)
        for (name, sample) in [("panel-chat", history), ("panel-empty", ChatHistory())] {
            let panel = ChatPanel(status: name == "panel-chat" ? .waitingForYou : .ready, onCall: false, history: sample, missing: [], scrolls: false)
                .background(Color(nsColor: .windowBackgroundColor))
            let renderer = ImageRenderer(content: panel)
            renderer.scale = 2
            guard let image = renderer.cgImage, let png = try? OverlayRenderer.png(image) else { continue }
            try? png.write(to: out.appending(path: "\(name).png"))
        }
    }

    /// Synthetic wallpapers (never the user's desktop) for the theme renders.
    static func wallpaper(_ kind: String, _ size: CGSize) -> CGImage? {
        let (w, h) = (Int(size.width), Int(size.height))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        switch kind {
        case "teal":
            ctx.setFillColor(CGColor(srgbRed: 0.05, green: 0.45, blue: 0.48, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        case "sunset":
            let colors = [CGColor(srgbRed: 0.98, green: 0.55, blue: 0.2, alpha: 1), CGColor(srgbRed: 0.45, green: 0.15, blue: 0.5, alpha: 1)] as CFArray
            let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors, locations: [0, 1])!
            ctx.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: h), options: [])
        default:
            var rng = SystemRandomNumberGenerator()
            for y in stride(from: 0, to: h, by: 8) {
                for x in stride(from: 0, to: w, by: 8) {
                    let g = Double.random(in: 0.2...0.6, using: &rng)
                    let leafy = x > w / 3 && y < h / 2
                    ctx.setFillColor(leafy ? CGColor(srgbRed: g * 0.5, green: g + 0.25, blue: g * 0.4, alpha: 1) : CGColor(gray: g, alpha: 1))
                    ctx.fill(CGRect(x: x, y: y, width: 8, height: 8))
                }
            }
        }
        return ctx.makeImage()
    }

    /// DIR/theme-<light|dark>-<wallpaper>.png: a reply bubble and the panel, themed from a synthetic wallpaper.
    private static func writeThemes(to out: URL) {
        let size = CGSize(width: 1100, height: 640)
        let pointer = CGPoint(x: 200, y: 180)
        for kind in ["teal", "sunset", "photo"] {
            guard let image = wallpaper(kind, size) else { continue }
            for dark in [false, true] {
                var theme = Theme(dark: dark)
                if let color = WallpaperColor.dominant(WallpaperColor.pixels(image)) { theme.accents[1] = Contrast.readable(color, on: theme.surface) }
                var bubble = Bubble("Sent the crop ✓ Delete the full one?")
                bubble.placement = .near(pointer)
                bubble.style = theme.bubbleStyle(size: 15, on: 1)
                var history = ChatHistory()
                history.userSaid("Move Spotify to the other monitor", at: Date())
                history.step("moved Spotify to DELL U2720Q", at: Date())
                history.stardiveSaid("Done ✓ Spotify is on the Dell.", at: Date())
                let accent = Color(cgColor: theme.accent(for: 1).cgColor)
                let panel = ChatPanel(status: .waitingForYou, onCall: false, history: history, missing: [], accent: accent, scrolls: false)
                    .background(Color(cgColor: theme.surface.cgColor), in: RoundedRectangle(cornerRadius: 16))
                    .environment(\.colorScheme, dark ? .dark : .light)
                let renderer = ImageRenderer(content: panel)
                guard let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                else { continue }
                ctx.draw(image, in: CGRect(origin: .zero, size: size))
                if let panelImage = renderer.cgImage {
                    ctx.draw(panelImage, in: CGRect(x: size.width - ChatPanel.size.width - 40, y: 60, width: ChatPanel.size.width, height: ChatPanel.size.height))
                }
                ctx.translateBy(x: 0, y: size.height)
                ctx.scaleBy(x: 1, y: -1)
                let (box, _) = OverlayRenderer.layout(bubble, pointer: pointer, screens: [CGRect(origin: .zero, size: size)])
                OverlayRenderer.draw(bubble, box: box, in: ctx, origin: .zero)
                guard let result = ctx.makeImage(), let png = try? OverlayRenderer.png(result) else { continue }
                try? png.write(to: out.appending(path: "theme-\(dark ? "dark" : "light")-\(kind).png"))
            }
        }
    }

    /// The request bubble as DIR/request-claude-code.png and DIR/request-keep.png, drawn by AppKit offscreen.
    private static func writeRequests(to out: URL) {
        let views = [
            ("request-claude-code", ConnectorPromptView(name: "Claude Code", reason: "tidy notes.md",
                                                        note: "Stardive wants **Claude Code** in ~/Documents to tidy notes.md")),
            ("request-keep", ConnectorPromptView(name: "Notion", reason: "keep it", note: "**Notion** is allowed this session. Click Always to keep it.", keepOnly: true)),
        ]
        for (name, view) in views {
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: ConnectorPromptView.size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
            host.cacheDisplay(in: host.bounds, to: rep)
            guard let image = rep.cgImage, let png = try? OverlayRenderer.png(image) else { continue }
            try? png.write(to: out.appending(path: "\(name).png"))
        }
    }

    /// Claude's pointer, resting and mid-ripple, over a light and a dark backdrop as DIR/cursor-*.png.
    private static func writeCursor(to out: URL) {
        for (name, gray, rippling) in [("light", 0.95, false), ("dark", 0.12, true)] {
            let view = AgentCursorView(frame: NSRect(origin: .zero, size: AgentCursorView.size))
            if rippling { (view.ripple, view.now) = (0, AgentCursorView.rippleDuration * 0.4) }
            let backdrop = NSView(frame: view.frame)
            backdrop.wantsLayer = true
            backdrop.layer?.backgroundColor = CGColor(gray: gray, alpha: 1)
            backdrop.addSubview(view)
            guard let rep = backdrop.bitmapImageRepForCachingDisplay(in: backdrop.bounds) else { continue }
            backdrop.cacheDisplay(in: backdrop.bounds, to: rep)
            guard let image = rep.cgImage, let png = try? OverlayRenderer.png(image) else { continue }
            try? png.write(to: out.appending(path: "cursor-\(name).png"))
        }
    }

    /// The Settings window's content as DIR/settings.png, drawn by AppKit offscreen so native controls appear.
    private static func writeSettings(to out: URL) {
        let host = NSHostingView(rootView: SettingsForm(settings: .constant(StardiveSettings()), missing: []))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: SettingsForm.size), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let image = rep.cgImage, let png = try? OverlayRenderer.png(image) else { return }
        try? png.write(to: out.appending(path: "settings.png"))
    }

    private static func pair(_ text: String?, _ separator: Character) -> CGPoint? {
        let parts = text?.split(separator: separator).compactMap { Double($0) } ?? []
        return parts.count == 2 ? CGPoint(x: parts[0], y: parts[1]) : nil
    }

    private static func value(_ args: [String], _ flag: String) -> String? {
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }
}
