import CoreGraphics
import Foundation
import Testing
@testable import StardiveCore

struct ThemeTests {
    func image(_ draw: (CGContext) -> Void) -> CGImage {
        let ctx = CGContext(data: nil, width: 320, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        draw(ctx)
        return ctx.makeImage()!
    }

    func hue(_ c: RGBA) -> Double { WallpaperColor.hsv(c).0 * 360 }

    @Test func aSolidWallpaperGivesItsColor() throws {
        let teal = image { $0.setFillColor(CGColor(srgbRed: 0.05, green: 0.45, blue: 0.48, alpha: 1)); $0.fill(CGRect(x: 0, y: 0, width: 320, height: 200)) }
        let c = try #require(WallpaperColor.dominant(WallpaperColor.pixels(teal)))
        #expect(abs(c.r - 0.05) < 0.02 && abs(c.g - 0.45) < 0.02 && abs(c.b - 0.48) < 0.02)
    }

    @Test func aGradientGivesItsStrongestHue() throws {
        let sunset = image { ctx in
            let colors = [CGColor(srgbRed: 0.98, green: 0.55, blue: 0.2, alpha: 1), CGColor(srgbRed: 0.95, green: 0.45, blue: 0.15, alpha: 1)] as CFArray
            ctx.drawLinearGradient(CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors, locations: [0, 1])!,
                                   start: .zero, end: CGPoint(x: 0, y: 200), options: [])
        }
        let c = try #require(WallpaperColor.dominant(WallpaperColor.pixels(sunset)))
        #expect((15...35).contains(hue(c)))
    }

    @Test func aPhotoLikeNoiseFindsItsColorfulPartAndGreyIsNone() throws {
        var rng = SystemRandomNumberGenerator()
        let photo = image { ctx in
            for y in stride(from: 0, to: 200, by: 5) {
                for x in stride(from: 0, to: 320, by: 5) {
                    let g = Double.random(in: 0.2...0.7, using: &rng)
                    ctx.setFillColor(x > 200 ? CGColor(srgbRed: g * 0.3, green: g, blue: g * 0.9, alpha: 1) : CGColor(gray: g, alpha: 1))
                    ctx.fill(CGRect(x: x, y: y, width: 5, height: 5))
                }
            }
        }
        let c = try #require(WallpaperColor.dominant(WallpaperColor.pixels(photo)))
        #expect((160...200).contains(hue(c)))
        let grey = image { $0.setFillColor(CGColor(gray: 0.5, alpha: 1)); $0.fill(CGRect(x: 0, y: 0, width: 320, height: 200)) }
        #expect(WallpaperColor.dominant(WallpaperColor.pixels(grey)) == nil)
    }

    @Test func accentsReadOnBothSurfaces() {
        for dark in [true, false] {
            let surface = Theme(dark: dark).surface
            for color in [RGBA(1, 0.9, 0.1), RGBA(0.05, 0.1, 0.4), RGBA(0.5, 0.5, 0.5), RGBA(0.05, 0.45, 0.48), RGBA(1, 1, 1), RGBA(0, 0, 0)] {
                let accent = Contrast.readable(color, on: surface)
                #expect(Contrast.ratio(accent, RGBA(surface.r, surface.g, surface.b)) >= 4.5, "\(color) dark=\(dark)")
            }
            let theme = Theme(dark: dark)
            #expect(Contrast.ratio(theme.text, RGBA(theme.surface.r, theme.surface.g, theme.surface.b)) >= 4.5)
        }
        #expect(abs(Contrast.ratio(RGBA(1, 1, 1), RGBA(0, 0, 0)) - 21) < 0.01)
    }

    @Test func eachDisplayTintsItsOwnBubbles() {
        let theme = Theme(dark: true, accents: [1: RGBA(0.2, 0.8, 0.3), 2: RGBA(0.9, 0.4, 0.2)], systemAccent: RGBA(0.04, 0.52, 1))
        #expect(theme.bubbleStyle(size: 15, on: 1).border == RGBA(0.2, 0.8, 0.3))
        #expect(theme.bubbleStyle(size: 15, on: 2).border == RGBA(0.9, 0.4, 0.2))
        #expect(theme.bubbleStyle(size: 18, on: 3).border == Contrast.readable(RGBA(0.04, 0.52, 1), on: theme.surface))
        #expect(theme.bubbleStyle(size: 18, on: 1).size == 18)
        #expect(theme.bubbleStyle(size: 15, on: 1).color == RGBA(1, 1, 1))
        #expect(Theme(dark: false).bubbleStyle(size: 15, on: nil).color == RGBA(0.08, 0.08, 0.10))
        #expect(Bubble("x").style.isPlain)
        #expect(!Bubble("x", style: Bubble.Style(color: .red)).style.isPlain)
    }

    @Test func aWallpaperIsTheSameUntilItsFileChanges() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "stardive-wallpaper-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(WallpaperFile(url) == nil)
        let write = { (text: String, modified: TimeInterval) in
            try Data(text.utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: modified)], ofItemAtPath: url.path)
        }
        try write("teal", 1000)
        let first = try #require(WallpaperFile(url))
        #expect(WallpaperFile(url) == first)
        try write("grey", 2000)
        #expect(WallpaperFile(url) != first, "same name and size, saved later")
        try write("sunset", 1000)
        #expect(WallpaperFile(url) != first, "same name and date, another size")
        try write("teal", 1000)
        #expect(WallpaperFile(url) == first)
        let link = url.appendingPathExtension("link")
        defer { try? FileManager.default.removeItem(at: link) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        #expect(WallpaperFile(link) == first)
    }

    @Test func recomputeOnChangesOrAtMostEveryFiveMinutes() {
        let t0 = Date(timeIntervalSince1970: 0)
        #expect(ThemeRefresh.due(.timer, last: nil, now: t0))
        for trigger in [ThemeRefresh.Trigger.displays, .space, .appearance] { #expect(ThemeRefresh.due(trigger, last: t0, now: t0 + 1)) }
        #expect(!ThemeRefresh.due(.timer, last: t0, now: t0 + 299))
        #expect(ThemeRefresh.due(.timer, last: t0, now: t0 + 300))
    }

    @Test func matchWallpaperIsASettingThatDefaultsOn() throws {
        #expect(StardiveSettings().matchWallpaper)
        let dir = FileManager.default.temporaryDirectory.appending(path: "stardive-settings-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = SettingsFile(url: dir.appending(path: "settings.json"))
        var s = StardiveSettings()
        s.matchWallpaper = false
        try file.save(s)
        #expect(!file.load(legacy: dir.appending(path: "none")).settings.matchWallpaper)
    }
}
