import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Plays back a fixture: screenshots come from a frame sequence, actions are recorded, never executed.
/// A frame advances when an action matches its `advance_on`:
/// "open_app TextEdit", "type", "key cmd+s", "click x1 y1 x2 y2" (rect in screen points);
/// alternatives are separated by "|".
public actor FakeDesktop: Desktop {
    struct Scenario: Decodable {
        struct Frame: Decodable {
            let image: String
            let advance_on: String?
        }
        let width: Double
        let height: Double
        let frames: [Frame]
    }

    private let directory: URL
    private let scenario: Scenario
    private let geometryValue: ScreenGeometry
    private let actionLog: URL?
    /// Shared with other processes playing the same fixture (`stardive act` runs one process per action).
    private let stateFile: URL?
    private var index: Int {
        get { stateFile.flatMap { try? String(contentsOf: $0, encoding: .utf8) }.flatMap { Int($0) } ?? localIndex }
        set {
            localIndex = newValue
            if let stateFile { try? String(newValue).write(to: stateFile, atomically: false, encoding: .utf8) }
        }
    }
    private var localIndex = 0
    /// Each image as already encoded, by file name: the fixture and the size and quality it's encoded at never change.
    private var encoded: [String: Screenshot] = [:]

    /// `path` is a fixture directory holding scenario.json, or a scenario file whose images sit beside it.
    public init(path: URL, actionLog: URL?, stateFile: URL? = nil) throws {
        self.stateFile = stateFile
        let file = path.hasDirectoryPath || path.pathExtension.isEmpty ? path.appending(path: "scenario.json") : path
        directory = file.deletingLastPathComponent()
        scenario = try JSONDecoder().decode(Scenario.self, from: Data(contentsOf: file))
        geometryValue = ScreenGeometry(display: CGRect(x: 0, y: 0, width: scenario.width, height: scenario.height), maxImageWidth: Screenshot.maxWidth)
        self.actionLog = actionLog
    }

    public var frameIndex: Int { index }

    private var display: DisplayInfo {
        DisplayInfo(id: 1, name: "Fixture", frame: geometryValue.display, isMain: true)
    }

    public func displays() -> [DisplayInfo] { [display] }
    public func defaultDisplay() -> DisplayInfo { display }
    public func geometry(display: UInt32) -> ScreenGeometry { geometryValue }
    public func settle(display: UInt32) -> Settler.Outcome { .settled(after: Settler.minimum, ignored: 0) }

    public func windows(app: String?) throws -> [WindowInfo] { throw DesktopError("the fixture has no window list") }

    public func change(window app: String, title: String?, _ change: WindowChange) throws -> WindowInfo {
        throw DesktopError("the fixture has no windows to change")
    }

    public func screenshot(display: UInt32) throws -> Screenshot {
        let name = scenario.frames[index].image
        let shot = try encoded[name] ?? encode(name)
        encoded[name] = shot
        record(["action": "screenshot", "frame": .string(name)])
        return shot
    }

    private func encode(_ name: String) throws -> Screenshot {
        let url = directory.appending(path: name)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { throw DesktopError("cannot read fixture \(url.lastPathComponent)") }
        return Screenshot(jpeg: try ImageEncoding.jpeg(image, width: geometryValue.imageWidth, height: geometryValue.imageHeight, quality: Screenshot.quality),
                          geometry: geometryValue, signature: FrameSignature(image, display: 1))
    }

    public func click(at point: CGPoint, button: MouseButton, count: Int) {
        record(["action": "click", "x": .number(point.x), "y": .number(point.y), "button": .string(button.rawValue), "count": .number(Double(count))])
        advance { spec in
            guard spec.first == "click" else { return false }
            guard spec.count == 5 else { return true }
            let r = spec.dropFirst().compactMap(Double.init)
            return r.count == 4 && point.x >= r[0] && point.y >= r[1] && point.x <= r[2] && point.y <= r[3]
        }
    }

    public func type(_ text: String) {
        record(["action": "type", "text": .string(text)])
        advance { $0.first == "type" }
    }

    public func key(_ combo: KeyCombo) {
        record(["action": "key", "keyCode": .number(Double(combo.keyCode)), "flags": .number(Double(combo.flags.rawValue))])
        advance { spec in
            spec.first == "key" && spec.count == 2 && (try? KeyCombo.parse(spec[1])) == combo
        }
    }

    public func scroll(at point: CGPoint, dx: Int, dy: Int) {
        record(["action": "scroll", "x": .number(point.x), "y": .number(point.y), "dy": .number(Double(dy))])
        advance { $0.first == "scroll" }
    }

    public func drag(from start: CGPoint, to end: CGPoint) {
        record(["action": "drag", "x": .number(start.x), "y": .number(start.y), "toX": .number(end.x), "toY": .number(end.y)])
        advance { $0.first == "drag" }
    }

    public func openApp(_ name: String) {
        record(["action": "open_app", "name": .string(name)])
        advance { spec in
            spec.first == "open_app" && (spec.count == 1 || spec.dropFirst().joined(separator: " ").lowercased() == name.lowercased())
        }
    }

    public func openURL(_ url: URL) {
        record(["action": "open_url", "url": .string(url.absoluteString)])
        advance { $0.first == "open_url" }
    }

    private func advance(when matches: ([String]) -> Bool) {
        guard index + 1 < scenario.frames.count, let advanceOn = scenario.frames[index].advance_on else { return }
        let alternatives = advanceOn.split(separator: "|").map { $0.split(separator: " ").map(String.init) }
        if alternatives.contains(where: matches) { index += 1 }
    }

    private func record(_ fields: [String: JSONValue]) {
        guard let actionLog else { return }
        var entry = fields
        entry["t"] = .number(Date().timeIntervalSince1970)
        entry["frameBefore"] = .number(Double(index))
        let line = JSONValue.object(entry).lineData
        if let handle = try? FileHandle(forWritingTo: actionLog) {
            handle.seekToEndOfFile()
            handle.write(line)
            try? handle.close()
        } else {
            try? line.write(to: actionLog)
        }
    }
}

public enum ImageEncoding {
    public static func jpeg(_ image: CGImage, width: Int, height: Int, quality: Double = 0.8) throws -> Data {
        var scaled = image
        if image.width != width || image.height != height {
            guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { throw DesktopError("cannot allocate image") }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let out = ctx.makeImage() else { throw DesktopError("cannot scale image") }
            scaled = out
        }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw DesktopError("cannot encode jpeg")
        }
        CGImageDestinationAddImage(dest, scaled, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw DesktopError("cannot encode jpeg") }
        return data as Data
    }
}
