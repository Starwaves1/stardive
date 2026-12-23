import CoreGraphics
import Foundation

public struct KeyCombo: Sendable, Equatable {
    public let keyCode: CGKeyCode
    public let flags: CGEventFlags

    public init(keyCode: CGKeyCode, flags: CGEventFlags = []) {
        self.keyCode = keyCode
        self.flags = flags
    }

    public enum ParseError: Error, Equatable, CustomStringConvertible {
        case empty
        case unknownKey(String)
        case modifiersOnly

        public var description: String {
            switch self {
            case .empty: "empty key combo"
            case .unknownKey(let k): "unknown key '\(k)'"
            case .modifiersOnly: "combo has modifiers but no key"
            }
        }
    }

    /// ⌘T or ⌘L: in a browser, the next typing is meant for the address bar.
    var opensAddressBar: Bool {
        flags == .maskCommand && [Self.keyCodes["t"], Self.keyCodes["l"]].contains(keyCode)
    }

    /// ⌘N, ⌘T, ⌘W, ⌘O, ⌘` or ⌘, (⇧ and ⌥ versions too): another window of the app usually takes focus a moment later, and
    /// the app may come forward with it.
    public var changesWindow: Bool {
        flags.contains(.maskCommand) && ["n", "t", "w", "o", "`", ","].contains { Self.keyCodes[$0] == keyCode }
    }

    /// Finder's Go to Folder, which brings Finder forward. Elsewhere it is usually Find Previous.
    public static let goToFolder = KeyCombo(keyCode: keyCodes["g"]!, flags: [.maskCommand, .maskShift])

    /// One key going down or up, with the modifiers held once it has.
    public struct Stroke: Sendable, Equatable {
        public let keyCode: CGKeyCode
        public let isDown: Bool
        public let flags: CGEventFlags
        public let isModifier: Bool
    }

    /// The combo as fingers press it: each modifier down, the key down and up, the modifiers up in reverse.
    public var strokes: [Stroke] {
        var held: CGEventFlags = []
        var down: [Stroke] = [], up: [Stroke] = []
        for (flag, code) in Self.modifierKeys where flags.contains(flag) {
            up.insert(Stroke(keyCode: code, isDown: false, flags: held, isModifier: true), at: 0)
            held.insert(flag)
            down.append(Stroke(keyCode: code, isDown: true, flags: held, isModifier: true))
        }
        return down + [true, false].map { Stroke(keyCode: keyCode, isDown: $0, flags: flags, isModifier: false) } + up
    }

    /// Left-hand keys: the right ⌥, ⌘ and ⌃ can be the user's talk key.
    private static let modifierKeys: [(CGEventFlags, CGKeyCode)] = [
        (.maskSecondaryFn, 63), (.maskControl, 59), (.maskAlternate, 58), (.maskShift, 56), (.maskCommand, 55),
    ]

    /// Return or the keypad's enter: may navigate or open something, which makes some apps come forward by themselves.
    public var isReturn: Bool { [36, 76].contains(keyCode) }

    /// Parses combos like "cmd+s", "cmd+shift+t", "return", "esc", "f5", "left".
    public static func parse(_ text: String) throws(ParseError) -> KeyCombo {
        let parts = text.lowercased()
            .split(separator: "+")
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !parts.isEmpty else { throw .empty }
        var flags: CGEventFlags = []
        var key: CGKeyCode?
        for part in parts {
            if let modifier = modifiers[part] {
                flags.insert(modifier)
            } else if let code = keyCodes[part] {
                guard key == nil else { throw .unknownKey(text) }
                key = code
            } else {
                throw .unknownKey(part)
            }
        }
        guard let key else { throw .modifiersOnly }
        return KeyCombo(keyCode: key, flags: flags)
    }

    static let modifiers: [String: CGEventFlags] = [
        "cmd": .maskCommand, "command": .maskCommand, "⌘": .maskCommand,
        "shift": .maskShift, "⇧": .maskShift,
        "opt": .maskAlternate, "option": .maskAlternate, "alt": .maskAlternate, "⌥": .maskAlternate,
        "ctrl": .maskControl, "control": .maskControl, "⌃": .maskControl,
        "fn": .maskSecondaryFn,
    ]

    static let keyCodes: [String: CGKeyCode] = {
        var map: [String: CGKeyCode] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
            "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
            "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26,
            "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
            "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44,
            "n": 45, "m": 46, ".": 47, "`": 50,
            "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51,
            "escape": 53, "esc": 53, "forwarddelete": 117,
            "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
            "left": 123, "right": 124, "down": 125, "up": 126,
        ]
        let fKeys: [CGKeyCode] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
        for (i, code) in fKeys.enumerated() { map["f\(i + 1)"] = code }
        return map
    }()
}
