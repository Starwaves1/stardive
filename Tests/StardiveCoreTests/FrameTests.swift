import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import StardiveCore

struct FrameTests {
    func frame(_ level: UInt8, display: UInt32 = 1, changing cells: Int = 0, by delta: UInt8 = 0) -> FrameSignature {
        var luma = [UInt8](repeating: level, count: 256 * 160)
        for i in 0..<cells { luma[i] = level &+ delta }
        return FrameSignature(display: display, luma: luma)
    }

    func image(_ gray: CGFloat, box: CGRect? = nil) -> CGImage {
        let ctx = CGContext(data: nil, width: 1024, height: 640, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(gray: gray, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 1024, height: 640))
        if let box {
            ctx.setFillColor(CGColor(gray: 1 - gray, alpha: 1))
            ctx.fill(box)
        }
        return ctx.makeImage()!
    }

    @Test func smallFlickerIsUnchangedButAnyRealChangeCounts() {
        #expect(frame(100).matches(frame(100, changing: 30, by: 2)))
        #expect(!frame(100).matches(frame(100, changing: 1, by: 3)))
        #expect(!frame(100).matches(frame(100, display: 2)))
    }

    @Test func aCheckboxSizedChangeOnARealImageIsSeen() {
        let before = FrameSignature(image(0.9), display: 1)!
        let after = FrameSignature(image(0.9, box: CGRect(x: 500, y: 300, width: 16, height: 16)), display: 1)!
        #expect(before.matches(FrameSignature(image(0.9), display: 1)!))
        #expect(!before.matches(after))
    }

    @Test func eachMessageCarriesTheScreenUnlessClaudeSawIt() {
        let seen = SeenFrames.testing
        let dell = DisplayInfo(id: 3, name: "Dell", frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080))
        let shot = Screenshot(jpeg: Data([1, 2, 3]), geometry: ScreenGeometry(display: dell.frame), signature: frame(50, display: 3))
        let first = Glimpse.attach("open safari", shot: shot, display: dell, seen: seen, newSession: true)
        #expect(first.jpeg == Data([1, 2, 3]))
        #expect(first.text == "open safari\n\n(screenshot of Dell (display 3))")
        #expect(seen.last()?.display == 3)
        let again = Glimpse.attach("no, the other one", shot: shot, display: dell, seen: seen, newSession: false)
        #expect(again.jpeg == nil)
        #expect(again.text == "no, the other one\n\n(screen unchanged: Dell (display 3))")
        let fresh = Glimpse.attach("start over", shot: shot, display: dell, seen: seen, newSession: true)
        #expect(fresh.jpeg != nil)
        #expect(Glimpse.attach("hi", shot: nil, display: nil, seen: seen, newSession: false) == ("hi", nil))
    }

    @Test func framesSeenInMemoryAreSharedByCopiesAndForgotten() {
        let seen = SeenFrames.inMemory()
        let copy = seen
        copy.remember(frame(50), display: 1)
        #expect(seen.alreadySeen(frame(50)))
        #expect(!SeenFrames.inMemory().alreadySeen(frame(50)))
        seen.forget()
        #expect(copy.last() == nil)
    }

    @Test func aMessageMidTaskShowsTheDisplayClaudeSawLast() {
        let seen = SeenFrames.testing
        let laptop = DisplayInfo(id: 1, name: "Built-in", frame: CGRect(x: 0, y: 0, width: 1440, height: 900), isMain: true)
        let odyssey = DisplayInfo(id: 3, name: "Odyssey", frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080))
        #expect(Glimpse.displayMidTask(seen: seen, in: [laptop, odyssey]) == nil)
        seen.remember(nil, display: 3)
        #expect(Glimpse.displayMidTask(seen: seen, in: [laptop, odyssey]) == odyssey)
        #expect(Glimpse.displayMidTask(seen: seen, in: [laptop]) == nil)
    }

    @Test func theImageGoesBeforeTheTextInOneUserMessage() throws {
        let line = StreamJSON.userMessage("open safari", jpeg: Data([0xFF, 0xD8]))
        let msg = try JSONDecoder().decode(JSONValue.self, from: line)
        let content = msg["message"]?["content"]?.array ?? []
        #expect(content.count == 2)
        #expect(content.first?["source"]?["media_type"] == "image/jpeg")
        #expect(content.first?["source"]?["data"] == "/9g=")
        #expect(content.last?["text"] == "open safari")
        #expect(try JSONDecoder().decode(JSONValue.self, from: StreamJSON.userMessage("hi"))["message"]?["content"] == "hi")
    }

    @Test func actionsThatChangeNothingReturnNoImageButAskedForScreenshotsDo() async {
        let desktop = RecordingDesktop()
        let seen = SeenFrames.testing
        let tools = StardiveTools(desktop: desktop, overlay: RecordingOverlay(), settle: .zero, seen: seen, log: { _ in })
        await desktop.show(frame(80))
        let first = await tools.call("click", ["x": 10, "y": 10])
        #expect(first.content.contains { $0["type"] == "image" })
        let same = await tools.call("scroll", ["x": 10, "y": 10, "direction": "down"])
        #expect(!same.content.contains { $0["type"] == "image" })
        #expect(same.content.first?["text"]?.string?.hasSuffix("Screen unchanged on Built-in Retina Display (display 1, main).") == true)
        #expect(await tools.call("screenshot", [:]).content.contains { $0["type"] == "image" })
        #expect(await tools.call("type", ["text": "5"]).content.contains { $0["type"] == "image" })
        #expect(await tools.call("key", ["combo": "tab"]).content.contains { $0["type"] == "image" })
        await desktop.show(frame(80, changing: 5, by: 60))
        #expect(await tools.call("scroll", ["x": 10, "y": 10, "direction": "down"]).content.contains { $0["type"] == "image" })
    }

    /// The review's case: one more digit in a quantity field at normal UI text size.
    @Test func oneTypedCharacterIsAChange() {
        func field(_ text: String) -> CGImage {
            let ctx = CGContext(data: nil, width: 1024, height: 640, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(CGColor(gray: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 1024, height: 640))
            let font = CTFontCreateWithName("Helvetica" as CFString, 11, nil)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1),
            ]))
            ctx.textPosition = CGPoint(x: 400, y: 300)
            CTLineDraw(line, ctx)
            return ctx.makeImage()!
        }
        let before = FrameSignature(field("Qty: 1"), display: 1)!
        #expect(before.matches(FrameSignature(field("Qty: 1"), display: 1)!))
        #expect(!before.matches(FrameSignature(field("Qty: 15"), display: 1)!))
        #expect(!before.matches(FrameSignature(field("Qty: 2"), display: 1)!))
    }

    @Test func frameCostFollowsTheImageArea() {
        #expect(FrameCost.tokens(width: 1024, height: 640) == 874)
        #expect(FrameCost.tokens(width: 1280, height: 800) == 1366)
    }
}

struct SeenFramePrivacyTests {
    @Test func onlyADisplayAndAHashAreWritten() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "stardive-seen-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let seen = SeenFrames(url: url)
        let frame = FrameSignature(display: 3, luma: [UInt8](repeating: 77, count: 256 * 160))
        seen.remember(frame, display: 3)
        let stored = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        #expect(Set(stored?.keys ?? [:].keys) == ["display", "digest"])
        #expect((stored?["digest"] as? String)?.count == 64)
        #expect(try Data(contentsOf: url).count < 200)
        #expect(seen.alreadySeen(frame))
        #expect(!seen.alreadySeen(FrameSignature(display: 3, luma: [UInt8](repeating: 90, count: 256 * 160))))
        #expect(!seen.alreadySeen(FrameSignature(display: 2, luma: frame.luma)))
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
    }
}
