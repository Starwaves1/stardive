import CoreGraphics
import Foundation

/// Stardive's look: the system's dark or light mode, tinted by each display's wallpaper.
public struct Theme: Sendable, Equatable {
    public var dark: Bool
    /// Accent per display id, already adjusted to read on Stardive's surfaces.
    public var accents: [UInt32: RGBA]
    /// Used where no wallpaper accent is known, or when Match wallpaper is off.
    public var systemAccent: RGBA

    public init(dark: Bool, accents: [UInt32: RGBA] = [:], systemAccent: RGBA = RGBA(0.04, 0.52, 1)) {
        (self.dark, self.accents, self.systemAccent) = (dark, accents, systemAccent)
    }

    /// Solid enough to read over anything; the wallpaper only tints it.
    public var surface: RGBA { dark ? RGBA(0.10, 0.10, 0.12, 0.90) : RGBA(0.98, 0.98, 0.99, 0.94) }
    public var text: RGBA { dark ? RGBA(1, 1, 1) : RGBA(0.08, 0.08, 0.10) }

    public func accent(for display: UInt32?) -> RGBA {
        display.flatMap { accents[$0] } ?? Contrast.readable(systemAccent, on: surface)
    }

    /// A reply bubble's look on `display`: the surface mixed 12% toward the accent, accent border, mode's text color.
    public func bubbleStyle(size: Double, on display: UInt32?) -> Bubble.Style {
        let accent = accent(for: display)
        var style = Bubble.Style(size: size, color: text, background: surface.mixed(with: accent, by: 0.12))
        style.border = accent
        return style
    }
}

extension RGBA {
    public func mixed(with other: RGBA, by t: Double) -> RGBA {
        RGBA(r + (other.r - r) * t, g + (other.g - g) * t, b + (other.b - b) * t, a)
    }
}

/// WCAG contrast, and nudging a color until it reads on a background.
public enum Contrast {
    public static let minimum = 4.5

    public static func luminance(_ c: RGBA) -> Double {
        func channel(_ v: Double) -> Double { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * channel(c.r) + 0.7152 * channel(c.g) + 0.0722 * channel(c.b)
    }

    public static func ratio(_ a: RGBA, _ b: RGBA) -> Double {
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    /// `color` lightened (on dark) or darkened (on light), keeping its hue, until it reaches `minimum` against `background`.
    public static func readable(_ color: RGBA, on background: RGBA) -> RGBA {
        var c = RGBA(color.r, color.g, color.b, 1)
        let target = luminance(background) < 0.5 ? RGBA(1, 1, 1) : RGBA(0, 0, 0)
        var step = 0
        while ratio(c, RGBA(background.r, background.g, background.b)) < minimum, step < 40 {
            c = c.mixed(with: target, by: 0.08)
            step += 1
        }
        return c
    }
}

/// The wallpaper's dominant color: a hue histogram over saturated, mid-bright pixels of a ~32×20 thumbnail.
public enum WallpaperColor {
    public static let thumbnail = (width: 32, height: 20)

    /// RGB pixels (0…1) of `image` shrunk to the thumbnail.
    public static func pixels(_ image: CGImage) -> [RGBA] {
        let (w, h) = thumbnail
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return [] }
        return stride(from: 0, to: bytes.count, by: 4).map { RGBA(Double(bytes[$0]) / 255, Double(bytes[$0 + 1]) / 255, Double(bytes[$0 + 2]) / 255) }
    }

    /// The dominant saturated color, or nil for a grey or near-black/white wallpaper (then the system accent is used).
    public static func dominant(_ pixels: [RGBA]) -> RGBA? {
        let bins = 18
        var weight = [Double](repeating: 0, count: bins)
        var sums = [(Double, Double, Double)](repeating: (0, 0, 0), count: bins)
        for p in pixels {
            let (h, s, v) = hsv(p)
            guard s >= 0.25, v >= 0.2 else { continue }
            let bin = min(Int(h * Double(bins)), bins - 1)
            let w = s * v
            weight[bin] += w
            sums[bin] = (sums[bin].0 + p.r * w, sums[bin].1 + p.g * w, sums[bin].2 + p.b * w)
        }
        guard let best = weight.indices.max(by: { weight[$0] < weight[$1] }),
              weight[best] >= 0.05 * Double(max(pixels.count, 1)) else { return nil }
        let w = weight[best]
        return RGBA(sums[best].0 / w, sums[best].1 / w, sums[best].2 / w)
    }

    static func hsv(_ c: RGBA) -> (Double, Double, Double) {
        let maxC = max(c.r, c.g, c.b), minC = min(c.r, c.g, c.b), d = maxC - minC
        let s = maxC == 0 ? 0 : d / maxC
        guard d > 0 else { return (0, s, maxC) }
        var h: Double
        if maxC == c.r { h = (c.g - c.b) / d } else if maxC == c.g { h = (c.b - c.r) / d + 2 } else { h = (c.r - c.g) / d + 4 }
        h /= 6
        if h < 0 { h += 1 }
        return (h, s, maxC)
    }
}

/// A wallpaper picture as it is on disk now: its color is worked out again only when one of these changes.
public struct WallpaperFile: Hashable, Sendable {
    let path: String
    let modified: Date
    let size: Int

    /// Nil when there is no such file.
    public init?(_ url: URL) {
        path = url.resolvingSymlinksInPath().path
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let modified = attributes[.modificationDate] as? Date, let size = attributes[.size] as? Int else { return nil }
        (self.modified, self.size) = (modified, size)
    }
}

/// When to look at the wallpapers again: on a display, Space or appearance change, else every 5 minutes at most.
public enum ThemeRefresh {
    public static let interval: TimeInterval = 300

    public enum Trigger: Sendable { case displays, space, appearance, timer }

    public static func due(_ trigger: Trigger, last: Date?, now: Date) -> Bool {
        guard let last else { return true }
        return trigger != .timer || now.timeIntervalSince(last) >= interval
    }
}
