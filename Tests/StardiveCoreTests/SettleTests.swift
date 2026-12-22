import CoreGraphics
import Foundation
import Testing
@testable import StardiveCore

struct SettleTests {
    func cell(_ x: Int, _ y: Int) -> Int { y * DirtyCells.columns + x }

    func settle(_ s: Settler) -> Settler.Outcome {
        var t = 0.0
        while s.outcome(at: t) == .waiting { t += 0.005 }
        return s.outcome(at: t)
    }

    @Test func aStillScreenSettlesAtTheMinimum() {
        let s = Settler()
        #expect(s.outcome(at: 0.05) == .waiting)
        #expect(s.outcome(at: 0.12) == .settled(after: 0.12, ignored: 0))
    }

    @Test func settlesAHundredMillisecondsAfterTheLastRealChange() {
        var s = Settler()
        let page = DirtyCells.cells(in: [CGRect(x: 0, y: 0, width: 64, height: 40)], source: CGSize(width: 64, height: 40))
        for t in stride(from: 0.03, through: 0.6, by: 0.033) { s.frame(page, at: t) }
        #expect(s.outcome(at: 0.65) == .waiting)
        guard case .settled(let after, 0) = s.outcome(at: 0.7) else {
            Issue.record("expected settled")
            return
        }
        #expect(abs(after - 0.693) < 0.01)
    }

    @Test func givesUpAfterOneAndAHalfSeconds() {
        var s = Settler()
        for t in stride(from: 0.0, through: 1.5, by: 0.033) { s.changed(at: t) }
        #expect(s.outcome(at: 1.5) == .stillChanging(ignored: 0))
        #expect(Settler.describe(.stillChanging(ignored: 0)) == "still changing after 1.5 s")
        #expect(Settler.describe(.settled(after: 0.3204, ignored: 0)) == "settled in 320 ms")
        #expect(Settler.describe(.settled(after: 0.12, ignored: 4)) == "settled in 120 ms (ignored animation in 4 cells)")
    }

    /// A blinking caret and a spinner kept changing before the action; only the dialog the action opened counts.
    @Test func animationThatWasAlreadyRunningIsIgnored() {
        let caret: Set<Int> = [cell(10, 10)]
        let spinner: Set<Int> = [cell(50, 5), cell(51, 5)]
        var s = Settler(before: [caret, spinner, caret, spinner, caret, spinner])
        for t in stride(from: 0.0, through: 1.4, by: 0.1) { s.frame(caret.union(spinner), at: t) }
        #expect(settle(s) == .settled(after: 0.12, ignored: 3))

        var dialog = Settler(before: [caret, caret, caret])
        let opened = DirtyCells.cells(in: [CGRect(x: 20, y: 10, width: 20, height: 15)], source: CGSize(width: 64, height: 40))
        dialog.frame(opened.union(caret), at: 0.05)
        dialog.frame(opened, at: 0.25)
        guard case .settled(let after, 1) = settle(dialog) else {
            Issue.record("expected settled with the caret ignored")
            return
        }
        #expect(abs(after - 0.35) < 0.01)
    }

    @Test func tinyChangesLateOnDontHoldItUp() {
        var s = Settler()
        s.frame([cell(1, 1), cell(2, 1), cell(3, 1), cell(4, 1)], at: 0.1)
        for t in stride(from: 0.35, through: 1.4, by: 0.1) { s.frame([cell(30, 30), cell(31, 30)], at: t) }
        #expect(settle(s) == .settled(after: 0.2, ignored: 0))
    }

    @Test func changesOutsideTheFrontWindowDontCount() {
        let window = DirtyCells.cells(in: [CGRect(x: 0, y: 0, width: 32, height: 40)], source: CGSize(width: 64, height: 40))
        var s = Settler(focus: window)
        for t in stride(from: 0.0, through: 1.4, by: 0.033) { s.frame([cell(60, 20)], at: t) }
        #expect(settle(s) == .settled(after: 0.12, ignored: 0))
    }

    /// SCK's dirty rects are taken as output pixels when they fit the 64×40 frame, else as display points or pixels.
    @Test func dirtyRectsMapToCellsInAnyOfTheirUnits() {
        let display = CGSize(width: 1440, height: 900)
        let inOutput = DirtyCells.cells([CGRect(x: 32, y: 20, width: 2, height: 2)], display: display, scale: 2)
        let inPoints = DirtyCells.cells([CGRect(x: 720, y: 450, width: 45, height: 45)], display: display, scale: 2)
        let inPixels = DirtyCells.cells([CGRect(x: 1440, y: 900, width: 90, height: 90)], display: display, scale: 2)
        #expect(inOutput == [cell(32, 20), cell(33, 20), cell(32, 21), cell(33, 21)])
        #expect(inPoints == inOutput)
        #expect(inPixels == inOutput)
        #expect(DirtyCells.cells([], display: display, scale: 2).isEmpty)
    }

    /// The L3 comparison: a screen busy for a known time, settle vs the old fixed 400 ms plus Sonnet's usual wait.
    @Test func latencyOnKnownBusyTimes() {
        let page: Set<Int> = Set(0..<200)
        let after = [0.0, 0.2, 0.5, 0.9, 1.3].map { busy -> Double in
            var s = Settler()
            for t in stride(from: 0.0, to: busy, by: 0.033) { s.frame(page, at: t) }
            if case .settled(let at, _) = settle(s) { return at }
            return Settler.cap
        }
        #expect(after.allSatisfy { $0 < 1.5 })
        #expect(after.sorted()[2] < 0.65)
    }

    @Test func anUnavailableSignalIsSaidOutLoud() async {
        #expect(Settler.describe(.unavailable("declined")) == "waited 400 ms (screen-change signal unavailable)")
        let desktop = RecordingDesktop()
        let seen = SeenFrames.testing
        let tools = StardiveTools(desktop: desktop, overlay: RecordingOverlay(), settle: .zero, seen: seen, log: { _ in })
        await desktop.show(FrameSignature(display: 1, luma: [UInt8](repeating: 9, count: 256 * 160)))
        _ = await tools.call("click", ["x": 10, "y": 10])
        await desktop.settles(.unavailable("The user declined TCCs"))
        let out = await tools.call("scroll", ["x": 10, "y": 10, "direction": "down"])
        #expect(out.content.first?["text"]?.string?.contains("waited 400 ms (screen-change signal unavailable)") == true)
        #expect(out.content.contains { $0["type"] == "image" })
    }

    /// Dirty rects measured live (2026-12-17) came in output pixels: fractional, within the 64×40 frame.
    @Test func measuredDirtyRectsMapAsOutputPixels() {
        let cells = DirtyCells.cells([CGRect(x: 3.2, y: 10.4, width: 27.7, height: 4.85)], display: CGSize(width: 2560, height: 1440), scale: 1)
        #expect(cells.contains(3 + 10 * 64))
        #expect(cells.contains(30 + 15 * 64))
        #expect(!cells.contains(31 + 10 * 64))
        #expect(cells.count == 28 * 6)
    }

    @Test func actionsReportHowLongTheScreenTookToSettle() async {
        let desktop = RecordingDesktop()
        let tools = StardiveTools(desktop: desktop, overlay: RecordingOverlay(), settle: .zero, seen: .testing, log: { _ in })
        await desktop.settles(.settled(after: 0.31, ignored: 2))
        let out = await tools.call("click", ["x": 10, "y": 10])
        #expect(out.content.first?["text"]?.string?.hasPrefix("click left at (10, 10) = pt (11, 11) (restore), settled in 310 ms (ignored animation in 2 cells).") == true)
        await desktop.settles(.stillChanging(ignored: 0))
        let busy = await tools.call("key", ["combo": "return"])
        #expect(busy.content.first?["text"]?.string?.hasPrefix("key return, still changing after 1.5 s.") == true)
        let drawn = await tools.call("draw_text", ["x": 1, "y": 1, "text": "a"])
        #expect(drawn.content.first?["text"]?.string?.contains("settled") == false)
    }
}

struct AnimationHistoryTests {
    let t0 = Date(timeIntervalSince1970: 0)

    @Test func anActionTakesOnlyIdleFramesAndClearsThem() {
        var h = AnimationHistory()
        h.record([1, 2], at: t0)
        h.record([1], at: t0 + 1.5)
        h.record(nil, at: t0 + 1.6)
        #expect(h.actionStarted(at: t0 + 2.2) == [[1]])
        #expect(h.actionStarted(at: t0 + 2.3).isEmpty)
    }

    /// The review's case: a second "Next" right after the first mustn't treat the first's page change as animation.
    @Test func aSecondActionDoesNotInheritTheFirstsChanges() {
        var h = AnimationHistory()
        let page: Set<Int> = Set(0..<300)
        _ = h.actionStarted(at: t0)
        h.record([5], at: t0 + 0.6)
        let before = h.actionStarted(at: t0 + 0.7)
        var settler = Settler(before: before)
        settler.frame(page, at: 0.05)
        #expect(settler.outcome(at: 0.1) == .waiting)
        guard case .settled(let after, 0) = settler.outcome(at: 0.16) else {
            Issue.record("expected the new page to count")
            return
        }
        #expect(after > 0.14)
    }
}
