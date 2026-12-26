import AppKit
import StardiveCore
import ImageIO
import ScreenCaptureKit

/// Keeps `Theme` current: dark/light live, and each display's wallpaper accent on display, Space and appearance
/// changes, else at most every 5 minutes. Wallpapers are read in memory only, never saved.
@MainActor
final class ThemeWatcher: ObservableObject {
    @Published private(set) var theme = Theme(dark: NSApp.effectiveAppearance.isDark)
    var matchWallpaper = true {
        didSet { if matchWallpaper != oldValue { refresh(.appearance, force: true) } }
    }

    /// What a display's wallpaper file gave. Grey ones have no color, and are then captured from the screen once.
    private struct Sample {
        var color: RGBA?
        var captured = false
    }

    private struct SampleKey: Hashable {
        let display: CGDirectDisplayID
        let file: WallpaperFile

        @MainActor
        init?(_ display: CGDirectDisplayID) {
            guard let screen = NSScreen.screens.first(where: { $0.displayID == display }),
                  let file = NSWorkspace.shared.desktopImageURL(for: screen).flatMap(WallpaperFile.init) else { return nil }
            (self.display, self.file) = (display, file)
        }
    }

    /// Reading a wallpaper takes ~50 ms on the main thread, so each file is read once.
    private var samples: [SampleKey: Sample] = [:]
    /// Beyond this (a folder of rotating pictures) they are dropped and read again as needed.
    private static let sampleLimit = 64
    private var last: Date?
    private var observers: [NSObjectProtocol] = []
    private var timer: Timer?

    func start() {
        let center = NSWorkspace.shared.notificationCenter
        observers = [
            DistributedNotificationCenter.default().addObserver(forName: Notification.Name("AppleInterfaceThemeChangedNotification"), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.appearanceChanged() }
            },
            center.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh(.space) }
            },
            NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh(.displays) }
            },
        ]
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh(.timer) }
        }
        refresh(.displays, force: true)
    }

    /// The appearance flips a moment after the notification.
    private func appearanceChanged() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            MainActor.assumeIsolated { self?.refresh(.appearance, force: true) }
        }
    }

    func refresh(_ trigger: ThemeRefresh.Trigger, force: Bool = false) {
        guard force || ThemeRefresh.due(trigger, last: last, now: Date()) else { return }
        last = Date()
        var next = Theme(dark: NSApp.effectiveAppearance.isDark, accents: [:], systemAccent: NSColor.controlAccentColor.rgba)
        guard matchWallpaper else {
            theme = next
            return
        }
        let surface = next.surface
        for screen in NSScreen.screens {
            guard let id = screen.displayID else { continue }
            let key = SampleKey(id)
            let sample = key.flatMap { samples[$0] } ?? Self.wallpaperImage(screen).map { image in
                let read = Sample(color: WallpaperColor.dominant(WallpaperColor.pixels(image)))
                if let key { remember(read, for: key) }
                return read
            }
            if let color = sample?.color {
                next.accents[id] = Contrast.readable(color, on: surface)
            } else if sample?.captured != true {
                // Without a readable file there is nothing to tell when the picture changes, so that capture isn't kept.
                Task { await self.captureDesktop(id, surface: surface, key: sample == nil ? nil : key) }
            }
        }
        theme = next
    }

    private func remember(_ sample: Sample, for key: SampleKey) {
        if samples.count >= Self.sampleLimit, samples[key] == nil { samples.removeAll() }
        samples[key] = sample
    }

    private static func wallpaperImage(_ screen: NSScreen) -> CGImage? {
        guard let url = NSWorkspace.shared.desktopImageURL(for: screen),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 128]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// Dynamic wallpapers without a usable file: a 32×20 capture of the desktop picture alone (no windows), in memory.
    /// Its color, or that it has none, is kept for `key`; a capture that fails is tried again next time.
    private func captureDesktop(_ id: CGDirectDisplayID, surface: RGBA, key: SampleKey?) async {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
              let display = content.displays.first(where: { $0.displayID == id }) else { return }
        let wallpaper = content.windows.filter { $0.owningApplication?.bundleIdentifier == "com.apple.dock" && $0.windowLayer < 0 }
        guard !wallpaper.isEmpty else { return }
        let config = SCStreamConfiguration()
        config.width = WallpaperColor.thumbnail.width
        config.height = WallpaperColor.thumbnail.height
        config.showsCursor = false
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: display, including: wallpaper),
                                                                       configuration: config) else { return }
        let color = WallpaperColor.dominant(WallpaperColor.pixels(image))
        // Not if the user switched Space meanwhile: the capture may show another picture.
        if let key, SampleKey(id) == key { remember(Sample(color: color, captured: true), for: key) }
        guard let color else { return }
        theme.accents[id] = Contrast.readable(color, on: surface)
    }
}

extension NSAppearance {
    var isDark: Bool { bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? { deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID }

    /// The display holding most of a global top-left rect.
    static func displayID(holding box: CGRect) -> CGDirectDisplayID? {
        screens.max { $0.displayBounds.intersection(box).area < $1.displayBounds.intersection(box).area }?.displayID
    }
}

extension CGRect {
    var area: CGFloat { isNull ? 0 : width * height }
}

extension NSColor {
    var rgba: RGBA {
        let c = usingColorSpace(.sRGB) ?? self
        return RGBA(Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent), Double(c.alphaComponent))
    }
}

/// The theme Stardive's own windows draw with right now, set by the app's ThemeWatcher.
@MainActor
enum ThemeNow {
    static var theme = Theme(dark: NSApp.effectiveAppearance.isDark)
    /// The hold-to-talk key, for hints in Stardive's own windows.
    static var holdKey = TalkKey.rightOption
}

extension RGBA {
    var nsColor: NSColor { NSColor(cgColor: cgColor) ?? .white }
}
