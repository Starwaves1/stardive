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
        for (i, t) in stride(from: 0.0, through: 1.5, by: 0.033).enumerated() { s.frame(Set((i * 5)..<(i * 5 + 5)), at: t) }
        #expect(s.outcome(at: 1.5) == .stillChanging(ignored: 0))
        #expect(Settler.describe(.stillChanging(ignored: 0)) == "still changing after 1.5 s")
        #expect(Settler.describe(.settled(after: 0.3204, ignored: 0)) == "settled in 320 ms")
        #expect(Settler.describe(.settled(after: 0.12, ignored: 4)) == "settled in 120 ms (ignored animation in 4 cells)")
    }

    /// The log line of a settle that gave up says where on the grid it was held up, and leaves out the action's own first change.
    @Test func aCappedSettleSaysWhatHeldItUp() {
        let video = DirtyCells.cells(in: [CGRect(x: 40, y: 10, width: 4, height: 3)], source: CGSize(width: 64, height: 40))
        let caret: Set<Int> = [cell(5, 5)]
        var s = Settler(before: [caret, caret, caret], focus: Set(0..<2560).subtracting([cell(63, 39)]))
        s.frame(Set(0..<200), at: 0.05)
        for t in stride(from: 0.1, to: 1.5, by: 0.05) { s.frame(video, at: t) }
        s.frame(caret, at: 1.46)
        s.frame([cell(63, 39)], at: 1.47)
        #expect(s.outcome(at: 1.5) == .stillChanging(ignored: 1))
        #expect(s.capReport == "settle hit the 1.5 s cap: 29 of 31 frames counted; 12 cells changing after 0.75 s in columns 40-43, "
            + "rows 10-12 of 64x40; watching 2559 cells; ignored 1")
        #expect(Settler().capReport.contains("0 cells changing after 0.75 s; watching the whole display"))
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

/// What each cell's pixels say, whatever part of the screen the stream calls dirty.
struct DirtyCellsTests {
    static let bytesPerRow = DirtyCells.columns * DirtyCells.pixels * 4
    let blank = [UInt8](repeating: 200, count: bytesPerRow * DirtyCells.rows * DirtyCells.pixels)

    func changed(_ edit: (inout [UInt8]) -> Void) -> Set<Int> {
        var new = blank
        edit(&new)
        return blank.withUnsafeBytes { old in new.withUnsafeBytes { DirtyCells.changed(from: old, to: $0, bytesPerRow: Self.bytesPerRow) } }
    }

    @Test func onlyCellsWhosePixelsMovedCount() {
        #expect(changed { _ in }.isEmpty)
        // One pixel in the last row and column of cell (10, 5), one in the last cell.
        #expect(changed { $0[(5 * 8 + 7) * Self.bytesPerRow + (10 * 8 + 7) * 4] = 60; $0[$0.count - 4] = 0 } == [5 * 64 + 10, 2559])
    }

    @Test func faintNoiseDoesntCount() {
        #expect(changed { for i in $0.indices { $0[i] += 3 } }.isEmpty)
        #expect(changed { $0[0] += 8 } == [0])
    }

    /// Measured on the user's 1080x1920 display: the stream draws it 22.5 cells wide, starting at 20.75.
    @Test func aPortraitDisplayFillsOnlyTheMiddleOfTheGrid() {
        let portrait = CGSize(width: 1080, height: 1920)
        let all = DirtyCells.cells(in: [CGRect(origin: .zero, size: portrait)], source: portrait)
        #expect(Set(all.map { $0 % 64 }) == Set(20...43))
        #expect(Set(all.map { $0 / 64 }) == Set(0...39))
        #expect(DirtyCells.cell(at: .zero, source: portrait) == 20)
        #expect(DirtyCells.cell(at: CGPoint(x: 540, y: 960), source: portrait) == 20 * 64 + 32)
        #expect(DirtyCells.cell(at: CGPoint(x: 1079, y: 1919), source: portrait) == 39 * 64 + 43)
        #expect(DirtyCells.cell(at: CGPoint(x: 1080, y: 0), source: portrait) == nil)
    }
}

struct AnimationHistoryTests {
    let t0 = Date(timeIntervalSince1970: 0)

    /// A drag moves the page for seconds before its settle starts: its own motion must not pass for animation.
    @Test func whatAnActionChangesWhileItRunsIsNotAnimation() {
        var h = AnimationHistory()
        for i in 0..<4 { h.record([1], at: t0 + Double(i) * 0.1) }
        h.freeze(at: t0 + 0.4)
        for i in 5..<40 { h.record([1, 2, 3], at: t0 + Double(i) * 0.1) }
        #expect(h.recent(at: t0 + 4) == [[1], [1], [1], [1]])
        #expect(h.actionStarted(at: t0 + 4) == [[1], [1], [1], [1]])
        #expect(!h.isFrozen)
        h.record([9], at: t0 + 4.1)
        #expect(h.recent(at: t0 + 4.2) == [[9]])
    }

    /// Claude clicks a field without settling, and types: the field's fade must not pass for animation and hide the text.
    @Test func whatASkippedSettleLeftMovingIsNotAnimation() {
        let caret: Set<Int> = [90], field: Set<Int> = [10, 11, 12]
        var h = AnimationHistory()
        for i in 0..<3 { h.record(caret, at: t0 + Double(i) * 0.1) }
        h.record(field, at: t0 + 0.35)
        h.skippedSettle(since: t0 + 0.3, at: t0 + 0.4)
        for i in 0..<8 { h.record(field, at: t0 + 0.41 + Double(i) * 0.03) }
        #expect(h.recent(at: t0 + 0.7) == [caret, caret, caret])
        var probe = BackgroundProbe(before: h.recent(at: t0 + 0.7))
        probe.frame(caret)
        #expect(!probe.landed)
        probe.frame([11])
        #expect(probe.landed)
        // Even when the settle stream only started, or restarted, meanwhile.
        h.clear()
        h.record(field, at: t0 + 0.8)
        #expect(h.recent(at: t0 + 0.9).isEmpty)
    }

    /// What moves once a settle would have ended is animation again, and right after a settle that did run.
    @Test func animationIsLearnedAgainAfterASkippedSettle() {
        var h = AnimationHistory()
        h.skippedSettle(since: t0, at: t0 + 0.1)
        h.record([1], at: t0 + 1.5)
        h.record([2], at: t0 + 1.7)
        #expect(h.recent(at: t0 + 1.8) == [[2]])
        h.skippedSettle(since: t0 + 2, at: t0 + 2.1)
        _ = h.actionStarted(at: t0 + 2.2)
        h.record([3], at: t0 + 2.4)
        #expect(h.recent(at: t0 + 2.5) == [[3]])
    }

    /// A page that painted for a while and then stood still is not animation: the clicks after it still land on it.
    @Test func aSlowPageThatStoppedDoesntBlindTheNextActions() {
        let page: Set<Int> = Set(0..<200)
        var h = AnimationHistory()
        var slow = Settler()
        for t in stride(from: 0.0, through: 1.2, by: 0.033) { slow.frame(page, at: t) }
        h.settled(slow, slow.outcome(at: 1.35), at: t0)
        for n in 1...3 {
            let start = t0 + Double(n) * 0.4
            var probe = BackgroundProbe(before: h.recent(at: start))
            probe.frame(page)
            #expect(probe.landed)
            var next = Settler(before: h.actionStarted(at: start))
            next.frame(page, at: 0.05)
            h.settled(next, next.outcome(at: 0.2), at: start + 0.2)
        }
    }

    /// A video still playing when one action's settle gives up is known as animation to an action right after it.
    @Test func whatNeverStoppedMovingCarriesOver() {
        var first = Settler()
        for t in stride(from: 0.0, through: 1.5, by: 0.05) { first.frame([7, 8, 9, 10], at: t) }
        first.frame([50, 51, 52, 53], at: 0.1)
        #expect(first.moving == [7, 8, 9, 10])
        var h = AnimationHistory()
        #expect(first.outcome(at: 1.5) == .stillChanging(ignored: 0))
        h.settled(first, first.outcome(at: 1.5), at: t0)
        var probe = BackgroundProbe(before: h.recent(at: t0 + 0.05))
        probe.frame([7, 8, 9, 10])
        #expect(!probe.landed)
        probe.frame([20])
        #expect(probe.landed)
    }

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
