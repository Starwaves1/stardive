import CoreGraphics
import StardiveCore
import Foundation
import ImageIO
import Vision

/// `stardive act TOOL [JSON | words…]`: one of Stardive's screen tools from a script, printing JSON. Runs the same StardiveTools
/// as the MCP server, plus `pixel x y` and `find_text TEXT` for cheap checks in loops. Steps show in Stardive's history.
enum ActCommand {
    static func run(_ argv: [String]) async -> Never {
        MCPCommand.leaveWhenTerminated()
        guard let tool = argv.first else { fail("usage: stardive act TOOL [JSON | ARGS…]") }
        let env = ProcessInfo.processInfo.environment
        do {
            let args = try ActKit.arguments(tool, Array(argv.dropFirst()))
            let desktop: any Desktop = try env["STARDIVE_FAKE"].map {
                try FakeDesktop(path: URL(fileURLWithPath: $0), actionLog: env["STARDIVE_ACTIONS"].map(URL.init(fileURLWithPath:)),
                                stateFile: env["STARDIVE_FAKE_STATE"].map(URL.init(fileURLWithPath:)))
            } ?? LiveDesktop(stardivePID: env["STARDIVE_OWNER"].flatMap { pid_t($0) })
            let overlay = SocketOverlay(path: env["STARDIVE_OVERLAY"] ?? OverlaySocket.defaultPath)
            try FileManager.default.createDirectory(at: ActKit.scratch, withIntermediateDirectories: true)
            let seen = SeenFrames(url: ActKit.scratch.appending(path: "seen.json"))
            let tools = StardiveTools(desktop: desktop, overlay: overlay, seen: seen,
                                  memory: nil, log: { _ in })
            switch tool {
            case "screenshot": print(json(try await screenshot(desktop, seen)))
            case "pixel": print(json(try await pixel(desktop, seen, args)))
            case "find_text": print(json(try await findText(desktop, seen, args)))
            default:
                let out = await tools.call(tool, args)
                // An app just opened may still come forward, and this process is what gives focus back.
                await LiveDesktop.opening.finish()
                let text = out.content.first?["text"]?.string ?? ""
                guard !out.isError else { fail(text.replacingOccurrences(of: "Error: ", with: "")) }
                if let step = StepSummary.describe(tool, args), !["wait", "looked"].contains(step) { _ = try? overlay.send(.step(step)) }
                print(json(["ok": .bool(true), "result": .string(text)]))
            }
            exit(0)
        } catch {
            fail("\(error)")
        }
    }

    /// The default display, recorded in `seen`: a click after it means coordinates read from this screenshot.
    private static func shot(_ desktop: any Desktop, _ seen: SeenFrames) async throws -> (Screenshot, CGImage) {
        let display = try await desktop.defaultDisplay().id
        let shot = try await desktop.screenshot(display: display)
        guard let source = CGImageSourceCreateWithData(shot.jpeg as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { throw DesktopError("cannot decode the screenshot") }
        seen.remember(shot.signature, display: display)
        return (shot, image)
    }

    private static func screenshot(_ desktop: any Desktop, _ seen: SeenFrames) async throws -> [String: JSONValue] {
        let (shot, _) = try await shot(desktop, seen)
        let file = ActKit.scratch.appending(path: "shot-\(Int(Date().timeIntervalSince1970 * 1000)).jpg")
        try shot.jpeg.write(to: file)
        let g = shot.geometry
        return ["ok": .bool(true), "path": .string(file.path), "width": .number(Double(g.imageWidth)), "height": .number(Double(g.imageHeight)),
                "points_per_pixel": .number(1 / g.scale)]
    }

    private static func pixel(_ desktop: any Desktop, _ seen: SeenFrames, _ args: [String: JSONValue]) async throws -> [String: JSONValue] {
        guard let x = args["x"]?.double, let y = args["y"]?.double else { throw DesktopError("pixel takes x y") }
        let (_, image) = try await shot(desktop, seen)
        guard x >= 0, y >= 0, Int(x) < image.width, Int(y) < image.height else { throw DesktopError("(\(Int(x)), \(Int(y))) is outside the screenshot") }
        var rgba = [UInt8](repeating: 0, count: 4)
        let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            ctx.draw(image, in: CGRect(x: -x, y: -(Double(image.height) - y - 1), width: Double(image.width), height: Double(image.height)))
            return true
        }
        guard drawn else { throw DesktopError("cannot read the pixel") }
        return ["ok": .bool(true), "rgb": .array(rgba.prefix(3).map { .number(Double($0)) })]
    }

    private static func findText(_ desktop: any Desktop, _ seen: SeenFrames, _ args: [String: JSONValue]) async throws -> [String: JSONValue] {
        guard let query = args["text"]?.string?.lowercased(), !query.isEmpty else { throw DesktopError("find_text takes text") }
        let (_, image) = try await shot(desktop, seen)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        try VNImageRequestHandler(cgImage: image).perform([request])
        let (w, h) = (Double(image.width), Double(image.height))
        let boxes: [JSONValue] = (request.results ?? []).compactMap { observation in
            guard let text = observation.topCandidates(1).first?.string, text.lowercased().contains(query) else { return nil }
            let b = observation.boundingBox
            let (x, y, bw, bh) = (b.minX * w, (1 - b.maxY) * h, b.width * w, b.height * h)
            return .object(["text": .string(text), "x": .number(x.rounded()), "y": .number(y.rounded()), "w": .number(bw.rounded()),
                            "h": .number(bh.rounded()), "cx": .number((x + bw / 2).rounded()), "cy": .number((y + bh / 2).rounded())])
        }
        return ["ok": .bool(true), "boxes": .array(boxes)]
    }

    private static func json(_ object: [String: JSONValue]) -> String {
        String(decoding: JSONValue.object(object).lineData.dropLast(), as: UTF8.self)
    }

    private static func fail(_ message: String) -> Never {
        print(json(["ok": .bool(false), "error": .string(message)]))
        exit(1)
    }
}
