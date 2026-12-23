import CoreGraphics
import Testing
@testable import StardiveCore

struct ScreenGeometryTests {
    @Test func downscalesWideDisplayTo1280() {
        let g = ScreenGeometry(display: CGRect(x: 0, y: 0, width: 1440, height: 900))
        #expect(g.imageWidth == 1280)
        #expect(g.imageHeight == 800)
        #expect(abs(g.scale - 1280.0 / 1440.0) < 1e-9)
    }

    @Test func mapsPixelsToPoints() {
        let g = ScreenGeometry(display: CGRect(x: 0, y: 0, width: 1440, height: 900))
        #expect(g.screenPoint(x: 640, y: 400) == CGPoint(x: 720, y: 450))
        #expect(g.screenPoint(x: 0, y: 0) == .zero)
    }

    @Test func keepsSmallDisplayAtNativeSize() {
        let g = ScreenGeometry(display: CGRect(x: 0, y: 0, width: 1024, height: 768))
        #expect(g.imageWidth == 1024 && g.imageHeight == 768 && g.scale == 1)
        #expect(g.screenPoint(x: 100, y: 200) == CGPoint(x: 100, y: 200))
    }

    @Test func clampsToDisplayAndHonorsOrigin() {
        let g = ScreenGeometry(display: CGRect(x: 100, y: 50, width: 2560, height: 1440))
        #expect(g.screenPoint(x: 0, y: 0) == CGPoint(x: 100, y: 50))
        let corner = g.screenPoint(x: 5000, y: 5000)
        #expect(corner.x < g.display.maxX && corner.y < g.display.maxY)
        #expect(!g.contains(x: 1280, y: 10))
        #expect(!g.contains(x: -1, y: 10))
        #expect(g.contains(x: 1279, y: 719))
    }
}

struct KeyComboTests {
    @Test func parsesShortcuts() throws {
        #expect(try KeyCombo.parse("cmd+s") == KeyCombo(keyCode: 1, flags: .maskCommand))
        #expect(try KeyCombo.parse("Cmd+Shift+T") == KeyCombo(keyCode: 17, flags: [.maskCommand, .maskShift]))
        #expect(try KeyCombo.parse("return") == KeyCombo(keyCode: 36))
        #expect(try KeyCombo.parse("esc") == KeyCombo(keyCode: 53))
        #expect(try KeyCombo.parse("f5").keyCode == 96)
        #expect(try KeyCombo.parse("ctrl + down") == KeyCombo(keyCode: 125, flags: .maskControl))
    }

    @Test func knowsReturnAndTheShortcutsThatChangeWindows() throws {
        #expect(try KeyCombo.parse("return").isReturn && KeyCombo(keyCode: 76).isReturn)
        #expect(try !KeyCombo.parse("tab").isReturn)
        for combo in ["cmd+n", "cmd+shift+n", "cmd+w", "cmd+t", "cmd+`"] { #expect(try KeyCombo.parse(combo).changesWindow) }
        for combo in ["n", "ctrl+n", "cmd+a", "cmd+c", "return"] { #expect(try !KeyCombo.parse(combo).changesWindow) }
    }

    @Test func rejectsNonsense() {
        #expect(throws: KeyCombo.ParseError.empty) { try KeyCombo.parse("") }
        #expect(throws: KeyCombo.ParseError.modifiersOnly) { try KeyCombo.parse("cmd+shift") }
        #expect(throws: KeyCombo.ParseError.unknownKey("hyper")) { try KeyCombo.parse("hyper+a") }
    }
}

struct KeyStrokeTests {
    private func strokes(_ combo: String) throws -> [String] {
        try KeyCombo.parse(combo).strokes.map { "\($0.keyCode)\($0.isDown ? "↓" : "↑")\($0.flags.rawValue >> 16)" }
    }

    /// iPhone Mirroring passes keys on one by one: a ⌘ that was only a flag on the A typed an A.
    @Test func modifiersGoDownBeforeTheKeyAndUpAfterIt() throws {
        #expect(try strokes("cmd+a") == ["55↓16", "0↓16", "0↑16", "55↑0"])
        #expect(try strokes("cmd+shift+t") == ["56↓2", "55↓18", "17↓18", "17↑18", "55↑2", "56↑0"])
    }

    @Test func aPlainKeyIsJustItself() throws {
        #expect(try strokes("return") == ["36↓0", "36↑0"])
        #expect(try KeyCombo.parse("return").strokes.allSatisfy { !$0.isModifier })
    }
}
