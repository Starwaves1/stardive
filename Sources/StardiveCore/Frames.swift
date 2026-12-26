import CoreGraphics
import CryptoKit
import Foundation
import os

/// A 256×160 grayscale thumbnail of a screenshot: fine enough to see one typed character change at UI text sizes.
public struct FrameSignature: Sendable, Equatable {
    public static let size = (width: 256, height: 160)
    /// A cell changing by more than this many gray levels counts as a change.
    static let tolerance = 2

    public var display: UInt32
    public var luma: [UInt8]

    public init(display: UInt32, luma: [UInt8]) {
        self.display = display
        self.luma = luma
    }

    public init?(_ image: CGImage, display: UInt32) {
        let (w, h) = Self.size
        var pixels = [UInt8](repeating: 0, count: w * h)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        self.init(display: display, luma: pixels)
    }

    /// A hash of the thumbnail at 4-level steps: the only thing written to disk, so no picture of the user's screen is kept.
    public var digest: String {
        SHA256.hash(data: Data(luma.map { $0 / 4 })).map { String(format: "%02x", $0) }.joined()
    }

    public func matches(_ other: FrameSignature) -> Bool {
        display == other.display && luma.count == other.luma.count
            && zip(luma, other.luma).allSatisfy { abs(Int($0) - Int($1)) <= Self.tolerance }
    }
}

/// The last frame Claude was shown, shared by the app (frames sent with the user's messages) and `stardive mcp` (tool results):
/// its display and a hash of its thumbnail.
public struct SeenFrames: Sendable {
    public struct Seen: Codable, Sendable, Equatable {
        public var display: UInt32
        public var digest: String?
    }

    private enum Store: Sendable {
        case file(URL)
        case memory(OSAllocatedUnfairLock<Seen?>)
    }

    private let store: Store

    public init(url: URL = StardiveLog.directory.appending(path: "seen-frame.json")) {
        store = .file(url)
    }

    private init(store: Store) { self.store = store }

    /// Kept in this process only, with nothing on disk. Copies share it, as copies of the file-backed one share their file.
    public static func inMemory() -> SeenFrames { SeenFrames(store: .memory(OSAllocatedUnfairLock(initialState: nil))) }

    public func last() -> Seen? {
        switch store {
        case .file(let url): (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Seen.self, from: $0) }
        case .memory(let seen): seen.withLock { $0 }
        }
    }

    /// Records what Claude was shown last; its display is the one Claude's coordinates refer to.
    public func remember(_ frame: FrameSignature?, display: UInt32) {
        let now = Seen(display: display, digest: frame?.digest)
        switch store {
        case .file(let url):
            guard let data = try? JSONEncoder().encode(now) else { return forget() }
            try? data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        case .memory(let seen): seen.withLock { $0 = now }
        }
    }

    public func forget() {
        switch store {
        case .file(let url): try? FileManager.default.removeItem(at: url)
        case .memory(let seen): seen.withLock { $0 = nil }
        }
    }

    /// True when Claude already saw this screen.
    public func alreadySeen(_ frame: FrameSignature?) -> Bool {
        guard let frame, let last = last() else { return false }
        return last.display == frame.display && last.digest == frame.digest
    }
}

/// What a frame costs Claude, by Anthropic's published estimate for images (width × height / 750 tokens).
public enum FrameCost {
    public static func tokens(width: Int, height: Int) -> Int { (width * height + 749) / 750 }
}

/// The screen that goes with each message the user sends: attached unless Claude already saw it this session.
public enum Glimpse {
    /// `display` names the screen in the message, so Claude knows which display its coordinates will mean.
    public static func attach(_ text: String, shot: Screenshot?, display: DisplayInfo?, seen: SeenFrames,
                              newSession: Bool) -> (text: String, jpeg: Data?) {
        if newSession { seen.forget() }
        guard let shot, let display else { return (text, nil) }
        let name = "\(display.name) (display \(display.id))"
        if seen.alreadySeen(shot.signature) { return ("\(text)\n\n(screen unchanged: \(name))", nil) }
        seen.remember(shot.signature, display: display.id)
        return ("\(text)\n\n(screenshot of \(name))", shot.jpeg)
    }
}
