import CoreGraphics
import Foundation
import Testing
@testable import StardiveCore

struct RepliesTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    let pointer = CGPoint(x: 300, y: 200)

    @Test func readingTimeIsAQuarterSecondPerWordWithAFiveSecondFloor() {
        #expect(Replies.readingTime("") == 5)
        #expect(Replies.readingTime("Call ended.") == 5)
        #expect(Replies.readingTime(Array(repeating: "word", count: 40).joined(separator: " ")) == 10)
    }

    /// Stardive's own errors and notices are read and gone: never held like a question or a final reply.
    @Test func noticesFadeAfterReadingTimeEvenWithAQuestionMark() {
        var r = Replies()
        r.notice("display 1 not found (is Screen Recording allowed for Stardive?)", pointer: pointer, at: t0)
        let end = t0 + Replies.readingTime("display 1 not found (is Screen Recording allowed for Stardive?)")
        #expect(r.nextExpiry == end)
        r.sessionEnded()
        #expect(r.current != nil)
        r.expire(at: end)
        #expect(r.current == nil)
    }

    @Test func plainRepliesSitByThePointerWhenSaid() {
        var r = Replies()
        r.say(Bubble("Opening Safari…"), pointer: pointer, at: t0)
        #expect(r.current?.bubble.placement == .near(pointer))
        r.say(Bubble("Placed", placement: .at(CGPoint(x: 5, y: 5))), pointer: pointer, at: t0)
        #expect(r.current?.bubble.placement == .at(CGPoint(x: 5, y: 5)))
    }

    @Test func newerReplyReplacesOlderAndExpires() {
        var r = Replies()
        r.say(Bubble("Opening Safari…"), pointer: pointer, at: t0)
        r.say(Bubble("Searching for flights."), pointer: pointer, at: t0 + 1)
        #expect(r.current?.bubble.text == "Searching for flights.")
        let end = t0 + 1 + Replies.lifetime
        #expect(r.nextExpiry == end)
        r.expire(at: end - 0.01)
        #expect(r.current != nil)
        r.expire(at: end)
        #expect(r.current == nil)
    }

    /// Questions and final replies go after `lifetime` like everything else, or sooner when the user speaks.
    @Test func everyReplyGoesAfterTenSecondsOrWhenHeSpeaks() {
        var r = Replies()
        r.say(Bubble("Which iPad model or generation do you mean?"), pointer: pointer, at: t0)
        #expect(r.nextExpiry == t0 + 10)
        r.expire(at: t0 + 10)
        #expect(r.current == nil)

        r.finish("Saved as hi.", pointer: pointer, at: t0)
        #expect(r.nextExpiry == t0 + 10)
        r.userAnswered()
        #expect(r.current == nil)
        #expect(r.last == "Saved as hi.")
    }

    /// Claude's next action leaves the reply on screen `afterAction` more, never longer than it had.
    @Test func theNextActionShortensTheReply() {
        var r = Replies()
        r.say(Bubble("Opening Safari, then the bookmarks bar."), pointer: pointer, at: t0)
        r.actionStarted(at: t0 + 1)
        #expect(r.nextExpiry == t0 + 1 + Replies.afterAction)
        r.actionStarted(at: t0 + 2)
        #expect(r.nextExpiry == t0 + 1 + Replies.afterAction)
    }

    /// A long reply is shown whole; its window grows to fit it.
    @Test func longRepliesAreShownWhole() {
        var r = Replies()
        r.say(Bubble("  " + GlanceTests.caption + "  "), pointer: pointer, at: t0)
        #expect(r.current?.bubble.text == GlanceTests.caption)
        #expect(r.takeNote() == nil)
    }

    @Test func finalAnswerRepeatingTheBubbleKeepsItsPlace() {
        var r = Replies()
        let placed = Bubble("Save is here", placement: .at(CGPoint(x: 40, y: 40)), tail: CGPoint(x: 10, y: 10))
        r.say(placed, pointer: pointer, at: t0)
        r.finish("Save is here", pointer: CGPoint(x: 999, y: 999), at: t0 + 1)
        #expect(r.current == Replies.Reply(bubble: placed, stay: .until(t0 + 1 + Replies.lifetime), source: "Save is here"))

        r.finish("Saved.", pointer: CGPoint(x: 9, y: 9), at: t0)
        #expect(r.current?.bubble == Bubble("Saved.", placement: .near(CGPoint(x: 9, y: 9))))
        r.finish("", pointer: pointer, at: t0)
        #expect(r.current?.bubble.text == "Saved.")
    }

    @Test func onlyThisAppsReplyAndListeningWindowsAreLeftOutOfScreenshots() {
        #expect(Replies.isHiddenFromClaude(title: "Stardive Replies", ownerPID: 42, stardivePID: 42))
        #expect(Replies.isHiddenFromClaude(title: "Stardive Listening", ownerPID: 42, stardivePID: 42))
        #expect(Replies.isHiddenFromClaude(title: Replies.cursorTitle, ownerPID: 42, stardivePID: 42))
        #expect(!Replies.isHiddenFromClaude(title: Replies.cursorTitle, ownerPID: 7, stardivePID: 42))
        #expect(!Replies.isHiddenFromClaude(title: "Stardive Drawings", ownerPID: 42, stardivePID: 42))
        #expect(!Replies.isHiddenFromClaude(title: "Stardive Replies", ownerPID: 7, stardivePID: 42))
        #expect(!Replies.isHiddenFromClaude(title: "Stardive Replies", ownerPID: nil, stardivePID: nil))
    }
}

struct BubbleLayoutTests {
    let main = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let right = CGRect(x: 1440, y: -180, width: 1920, height: 1080)
    let size = CGSize(width: 200, height: 40)

    func near(_ p: CGPoint, _ screens: [CGRect]? = nil) -> CGRect {
        BubbleLayout.frame(size, placement: .near(p), pointer: .zero, screens: screens ?? [main, right])
    }

    @Test func sitsBelowRightOfThePointerClearOfTheCursor() {
        let p = CGPoint(x: 500, y: 300)
        #expect(near(p) == CGRect(x: 516, y: 322, width: 200, height: 40))
        #expect(BubbleLayout.frame(size, placement: .pointer, pointer: p, screens: [main]) == near(p))
    }

    @Test func flipsLeftAndUpAtTheEdges() {
        #expect(near(CGPoint(x: 1400, y: 300)) .origin == CGPoint(x: 1190, y: 322))
        #expect(near(CGPoint(x: 500, y: 880)).origin == CGPoint(x: 516, y: 830))
        #expect(near(CGPoint(x: 1435, y: 895)).origin == CGPoint(x: 1225, y: 845))
    }

    @Test func staysOnThePointersDisplay() {
        let atMainsEdge = near(CGPoint(x: 1430, y: 100))
        #expect(main.contains(atMainsEdge))
        let onRight = near(CGPoint(x: 1450, y: -170))
        #expect(onRight.origin == CGPoint(x: 1466, y: -148))
        #expect(right.contains(onRight))
        let rightsCorner = near(CGPoint(x: 3350, y: 890))
        #expect(rightsCorner.origin == CGPoint(x: 3140, y: 840))
        #expect(right.contains(rightsCorner))
    }

    @Test func neverCoversItsAnchorAnywhereOnScreen() {
        for screen in [main, right] {
            for fx in stride(from: 0.0, through: 1, by: 0.05) {
                for fy in stride(from: 0.0, through: 1, by: 0.05) {
                    let p = CGPoint(x: screen.minX + fx * (screen.width - 1), y: screen.minY + fy * (screen.height - 1))
                    let box = near(p)
                    #expect(!box.insetBy(dx: -4, dy: -4).contains(p))
                    #expect(screen.contains(box))
                }
            }
        }
    }

    @Test func placedCornerIsKeptOnScreen() {
        let at = { BubbleLayout.frame(size, placement: .at($0), pointer: .zero, screens: [main, right]) }
        #expect(at(CGPoint(x: 100, y: 100)).origin == CGPoint(x: 100, y: 100))
        #expect(at(CGPoint(x: 1400, y: 890)).origin == CGPoint(x: 1232, y: 852))
        #expect(at(CGPoint(x: -50, y: -50)).origin == CGPoint(x: 8, y: 8))
    }

    @Test func offScreenAnchorUsesTheNearestDisplay() {
        #expect(main.contains(near(CGPoint(x: 100, y: 2000))))
        #expect(right.contains(near(CGPoint(x: 5000, y: 0))))
    }

    static let promptSize = CGSize(width: 330, height: 120)

    func box(_ bubble: Bubble, clearOf prompt: CGRect?, pointer: CGPoint) -> CGRect {
        let placed = ReplyAnchor.clear(bubble, of: prompt, pointer: pointer, screens: [main, right])
        return OverlayRenderer.layout(placed, pointer: pointer, screens: [main, right]).box
    }

    @Test(arguments: [1, 12, 200]) func aReplyNeverCoversTheApprovalPrompt(words: Int) {
        let reply = Bubble(Array(repeating: "word", count: words).joined(separator: " "))
        for screen in [main, right] {
            for fx in stride(from: 0.0, through: 1, by: 0.1) {
                for fy in stride(from: 0.0, through: 1, by: 0.1) {
                    let p = CGPoint(x: screen.minX + fx * (screen.width - 1), y: screen.minY + fy * (screen.height - 1))
                    let prompt = BubbleLayout.frame(Self.promptSize, placement: .pointer, pointer: p, screens: [main, right])
                    let shown = box(reply, clearOf: prompt, pointer: p)
                    #expect(!shown.insetBy(dx: -4, dy: -4).intersects(prompt), "pointer \(p)")
                    #expect(screen.contains(shown), "pointer \(p)")
                }
            }
        }
    }

    @Test func aReplyGoesJustAboveThePromptOrBelowItAtTheTop() {
        let reply = Bubble("Click to allow it", placement: .at(CGPoint(x: 516, y: 322)))
        let middle = CGRect(origin: CGPoint(x: 516, y: 322), size: Self.promptSize)
        let above = box(reply, clearOf: middle, pointer: .zero)
        #expect(above.maxY == middle.minY - BubbleLayout.avoidGap)
        #expect(above.minX == 516)
        let top = CGRect(origin: CGPoint(x: 516, y: 8), size: Self.promptSize)
        let below = box(Bubble("Click to allow it", placement: .at(top.origin)), clearOf: top, pointer: .zero)
        #expect(below.minY == top.maxY + BubbleLayout.avoidGap)
    }

    @Test func aReplyStaysPutWithNoPromptOrOneElsewhere() {
        let p = CGPoint(x: 500, y: 300)
        let reply = Bubble("Done", placement: .near(p))
        #expect(ReplyAnchor.clear(reply, of: nil, pointer: p, screens: [main, right]) == reply)
        let elsewhere = CGRect(origin: CGPoint(x: 1600, y: 300), size: Self.promptSize)
        #expect(ReplyAnchor.clear(reply, of: elsewhere, pointer: p, screens: [main, right]) == reply)
    }

    @Test func rendererLayoutWrapsLongTextAndCoversTheTail() {
        let long = Bubble(Array(repeating: "word", count: 60).joined(separator: " "))
        let (box, _) = OverlayRenderer.layout(long, pointer: CGPoint(x: 100, y: 100), screens: [main])
        let widest: CGFloat = 300 + 2 * 8.25 + 1
        #expect(box.width <= widest)
        #expect(box.height > 60)
        let tailed = Bubble("Here", placement: .at(CGPoint(x: 600, y: 600)), tail: CGPoint(x: 100, y: 100))
        let (tbox, bounds) = OverlayRenderer.layout(tailed, pointer: .zero, screens: [main])
        #expect(bounds.contains(CGPoint(x: 100, y: 100)))
        #expect(bounds.contains(tbox))
    }
}

struct GlanceTests {
    static let caption = """
    I cropped the screenshot to just the Sam, flower and RTX 5090 art and sent it to the "Road Trip!" chat. \
    It still says "Processing…" while it uploads. The earlier full-screen version is still in the chat above it. Want me to de…
    """
    static let captionAsking = caption.replacingOccurrences(of: "Want me to de…", with: "Want me to delete the full-screen one?")

    @Test func shortRepliesPassThrough() {
        #expect(Glance.trim("  Sent the crop ✓ Delete the full one?  ") == "Sent the crop ✓ Delete the full one?")
        let twelve = Array(repeating: "ok", count: 12).joined(separator: " ")
        #expect(!Glance.isTooLong(twelve))
        #expect(Glance.trim(twelve) == twelve)
        #expect(!Glance.isTooLong(String(repeating: "a", count: 80)))
    }

    @Test func capIsTwelveWordsOrEightyCharacters() {
        #expect(Glance.isTooLong(Array(repeating: "ok", count: 13).joined(separator: " ")))
        #expect(Glance.isTooLong(String(repeating: "a", count: 81)))
        #expect(Glance.isTooLong(Self.caption))
    }

    @Test func aLongExampleBecomesItsFirstSentenceCutToTheCap() {
        let shown = Glance.trim(Self.caption)
        #expect(shown == "I cropped the screenshot to just the Sam, flower and RTX 5090…")
        #expect(Glance.words(shown) <= Glance.maxWords)
        #expect(shown.count <= Glance.maxCharacters)
    }

    @Test func aQuestionWinsOverTheFirstSentence() {
        #expect(Glance.trim(Self.captionAsking) == "Want me to delete the full-screen one?")
    }

    @Test func firstSentenceThatFitsIsShownWhole() {
        #expect(Glance.trim("Saved it. Then I opened the folder, renamed both files, and moved them to the archive like you asked.")
                == "Saved it.")
    }

    @Test func cutDropsTrailingPunctuationAndHandlesOneHugeWord() {
        #expect(Glance.trim("a b c d e f g h i j k l, m n") == "a b c d e f g h i j k l…")
        let url = "https://example.com/" + String(repeating: "x", count: 100)
        #expect(Glance.trim(url) == String(url.prefix(79)) + "…")
    }
}
