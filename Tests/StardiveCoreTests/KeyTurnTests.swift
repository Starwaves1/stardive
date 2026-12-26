import CoreGraphics
import Foundation
import Testing
@testable import StardiveCore

extension KeyTurn.Timing {
    /// No wait runs out, however late a loaded machine looks again.
    static var patient: Self {
        var timing = Self()
        (timing.gapWait, timing.holdWait) = (.seconds(30), .seconds(60))
        (timing.switchWait, timing.backWait, timing.forceWait) = (.seconds(30), .seconds(30), .seconds(30))
        (timing.gapPoll, timing.secondLook, timing.settle) = (.milliseconds(1), .milliseconds(1), .milliseconds(1))
        return timing
    }

    /// For what never comes: these waits do run out, soon.
    static func patient(except waits: WritableKeyPath<Self, Duration>...) -> Self {
        var timing = patient
        for wait in waits { timing[keyPath: wait] = .milliseconds(5) }
        return timing
    }
}

/// The user's window gets the keyboard back after every turn, whatever happened during it.
@Suite(.deadlockLimit)
struct KeyTurnTests {
    final class System: TurnSystem, @unchecked Sendable {
        var log: [String] = []
        /// Seconds since the user last pressed something, one per look; the last one stays.
        var idles: [TimeInterval] = [1]
        /// The user presses something once this many inputs are in, and has waited this long by the next look.
        var typesAfter = Int.max
        var patience: [TimeInterval] = [0.02]
        var given = 0
        var canHold = true, canBegin = true, isAllowed = true, gift = TurnGift.landed
        /// Secure input that comes on with Claude's window.
        var isClaudesSecure = false
        var mayGive: Bool { isAllowed && !gate.isLeaving }
        var confirms: Set<String> = ["claudes", "user"]

        func idle() -> TimeInterval {
            if idles.count == stopsAt { gate.leave() }
            return idles.count > 1 ? idles.removeFirst() : idles[0]
        }
        func hold() -> Bool { if canHold { log.append("hold") }; return canHold }
        func release() { log.append("release") }
        var waited: TimeInterval? { given < typesAfter ? nil : patience.count > 1 ? patience.removeFirst() : patience[0] }
        /// Stop, arriving at the look at the user's typing with this many looks left.
        let gate = TurnGate {}
        var stopsAt = -1
        func begin() -> Bool { canBegin && !gate.isLeaving }
        func moveKeys(to side: KeyTurn.Side) { log.append("to \(side)"); isAllowed = side == .user || !isClaudesSecure }
        /// Looks at which the user's window has lost the keyboard again: a menu that was slow to open.
        var lostAt: Set<Int> = []
        var looks = 0
        func hasKeys(_ side: KeyTurn.Side) -> Bool {
            if side == .user { looks += 1; if lostAt.contains(looks) { log.append("lost"); return false } }
            return confirms.contains("\(side)")
        }
        var raisingWorks = false
        func forceKeysBack() { log.append("raise user"); if raisingWorks { confirms.insert("user") } }
        func give(_ input: TurnInput) -> TurnGift {
            if gift != .tooLate { given += 1; log.append("give") }
            return gift
        }
    }
    let system = System()
    let three: [TurnInput] = [.text("a"), .text("b"), .text("c")]

    func take(_ timing: KeyTurn.Timing = .patient, between: (Int) async throws -> Void = { _ in }) async throws -> Turn {
        try await KeyTurn.take(system, three, timing: timing, between: between)
    }

    @Test func outsideTestsItWaitsThisLong() {
        let timing = KeyTurn.Timing()
        #expect((timing.gapWait, timing.holdWait, timing.gapPoll) == (.seconds(1), .seconds(2), .milliseconds(3)))
        #expect((timing.secondLook, timing.settle, timing.poll) == (.milliseconds(8), .milliseconds(30), .milliseconds(1)))
        #expect((timing.switchWait, timing.backWait, timing.forceWait) == (.milliseconds(150), .milliseconds(150), .milliseconds(600)))
    }

    @Test func aTurnGivesEverythingThenGoesBack() async throws {
        #expect(try await take() == Turn(given: 3, end: .done))
        #expect(system.log == ["hold", "to claudes", "give", "give", "give", "to user", "release"])
    }

    @Test(arguments: [0, 1, 2]) func itGoesBackAsSoonAsHeTypesButNeverEmptyHanded(_ after: Int) async throws {
        system.typesAfter = after
        let given = max(after, 1)
        #expect(try await take() == Turn(given: given, end: .interrupted))
        let gives: [String] = Array(repeating: "give", count: given)
        let expected: [String] = ["hold", "to claudes"] + gives + ["to user", "release"]
        #expect(system.log == expected)
    }

    /// A slow switch while the user types would hold the user's keys too long: the user goes first, and Claude tries again.
    @Test func afterASlowSwitchHeGoesFirst() async throws {
        (system.typesAfter, system.patience) = (0, [0.12, 0.02])
        #expect(try await take() == Turn(given: 1, end: .interrupted))
        #expect(system.log == ["hold", "to claudes", "to user", "release", "hold", "to claudes", "give", "to user", "release"])
    }

    @Test func switchesThatStaySlowEndInALoan() async throws {
        (system.typesAfter, system.patience) = (0, [0.12])
        #expect(try await take() == Turn(given: 0, end: .refused))
        #expect(system.given == 0)
    }

    @Test func aSwitchNotConfirmedGivesNothing() async throws {
        system.confirms = ["user"]
        #expect(try await take(.patient(except: \.switchWait)) == Turn(given: 0, end: .refused))
        #expect(system.log == ["hold", "to claudes", "to user", "release"])
    }

    @Test func hisWindowIsRaisedWhenGoingBackIsNotConfirmedAndNoTurnFollows() async throws {
        system.confirms = ["claudes"]
        system.typesAfter = 1
        #expect(try await take(.patient(except: \.backWait, \.forceWait)) == Turn(given: 1, end: .refused))
        #expect(system.log.suffix(3) == ["to user", "raise user", "release"])
    }

    @Test func hisWindowBackAfterRaisingItLetsTurnsGoOn() async throws {
        (system.confirms, system.raisingWorks, system.typesAfter) = (["claudes"], true, 1)
        #expect(try await take(.patient(except: \.backWait)) == Turn(given: 1, end: .interrupted))
        #expect(system.log.suffix(3) == ["to user", "raise user", "release"])
    }

    @Test func hisKeysWaitOnWhenHisWindowLosesTheKeyboardAgain() async throws {
        system.lostAt = [2, 3]
        #expect(try await take().end == .done)
        #expect(system.log.suffix(4) == ["to user", "lost", "lost", "release"])
        #expect(system.looks == 4)
    }

    @Test func inputThatNeverShowsEndsTheTurn() async throws {
        system.gift = .ignored
        #expect(try await take() == Turn(given: 1, end: .ignored))
    }

    /// The user began waiting while `between` asked whether the user is talking: the next input isn't given on an answer from before.
    @Test func heIsLookedForAgainRightBeforeEachInput() async throws {
        let turn = try await take { if $0 == 1 { system.typesAfter = 0 } }
        #expect(turn == Turn(given: 1, end: .interrupted))
    }

    @Test func inputThatComesTooLateIsNotGiven() async throws {
        system.gift = .tooLate
        system.typesAfter = 1
        #expect(try await take() == Turn(given: 0, end: .refused))
        #expect(!system.log.contains("give"))
        #expect(system.log.last == "release")
    }

    /// Stop while the turn still waits for the user's pause: when the pause comes, the user's keyboard stays where it is.
    @Test func aStopWhileWaitingForHisPauseTakesNothing() async throws {
        (system.idles, system.stopsAt) = ([0.01, 0.01, 0.01, 0.01, 0.01, 1], 4)
        #expect(try await take() == Turn(given: 0, end: .refused))
        #expect(system.log.isEmpty)
        #expect(system.idles.count == 3, "it stops looking for the user's pause at once")
    }

    @Test func aPasswordFieldInClaudesWindowGetsNothing() async throws {
        system.isClaudesSecure = true
        #expect(try await take() == Turn(given: 0, end: .refused))
        #expect(system.log == ["hold", "to claudes", "to user", "release"])
    }

    @Test func aStopMidTurnGivesNothingMoreAndGoesBack() async throws {
        #expect(try await take { if $0 == 2 { system.gate.leave() } } == Turn(given: 2, end: .refused))
        #expect(system.log.suffix(2) == ["to user", "release"])
    }

    @Test func hisVoiceEndsTheTurnAndHisWindowStillGoesBack() async {
        await #expect(throws: DesktopError.self) { try await take { if $0 == 2 { throw DesktopError("the user is talking") } } }
        #expect(system.log == ["hold", "to claudes", "give", "give", "to user", "release"])
    }

    @Test func itStartsInAGapInHisTyping() async throws {
        system.idles = [0.01, 0.05, 0.3]
        _ = try await take()
        #expect(system.log.first == "hold")
        #expect(system.log.filter { $0 == "hold" }.count == 1)
    }

    /// A key that slipped by right before the hold is still on its way to the user's window.
    @Test func aKeyJustBeforeTheHoldPutsItOff() async throws {
        system.idles = [0.3, 0.001, 0.3]
        _ = try await take()
        #expect(system.log.prefix(4) == ["hold", "release", "hold", "to claudes"])
    }

    @Test func someoneWhoNeverPausesOnlyDelaysIt() async throws {
        system.idles = [0.02]
        #expect(try await take(.patient(except: \.gapWait)).end == .done)
    }

    @Test func someoneWhoseKeysAreAlwaysOnTheirWayKeepsThem() async throws {
        system.idles = [0.01]
        #expect(try await take(.patient(except: \.gapWait, \.holdWait)) == Turn(given: 0, end: .refused))
        #expect(system.log.isEmpty)
    }

    @Test func noTurnWhenHisKeysCantBeHeldOrHisAppHasAMenuOpen() async throws {
        system.canHold = false
        #expect(try await take() == Turn(given: 0, end: .refused))
        #expect(system.log.isEmpty)
        (system.canHold, system.canBegin) = (true, false)
        #expect(try await take() == Turn(given: 0, end: .refused))
        #expect(system.log.isEmpty)
    }
}

/// Stop never ends this process while Claude's window has the user's keyboard.
struct TurnGateTests {
    final class Exits: @unchecked Sendable { var count = 0 }
    let exits = Exits()

    @Test func withNoTurnItEndsAtOnce() {
        let gate = TurnGate { [exits] in exits.count += 1 }
        gate.leave()
        #expect(exits.count == 1)
        #expect(!gate.begin())
    }

    @Test func theRunningTurnFinishesFirstAndNoneFollows() {
        let gate = TurnGate { [exits] in exits.count += 1 }
        #expect(gate.begin())
        gate.leave()
        #expect(exits.count == 0)
        #expect(gate.isLeaving)
        #expect(!gate.begin())
        gate.end()
        #expect(exits.count == 1)
    }

    @Test func turnsThatEndBeforeAStopEndNothing() {
        let gate = TurnGate { [exits] in exits.count += 1 }
        #expect(gate.begin())
        gate.end()
        #expect(exits.count == 0)
        #expect(gate.begin())
    }
}

/// While Claude's menu is open the user's letters go to the user's app, and anything else the user does closes it.
struct KeyRerouteTests {
    @Test(arguments: [
        (CGEventType.keyDown, 0, [], .toHisApp), (.keyUp, 0, .maskShift, .toHisApp), (.keyDown, 36, .maskAlternate, .toHisApp),
        (.keyDown, 1, .maskCommand, .closesMenu), (.keyDown, 0, .maskControl, .closesMenu), (.keyDown, 53, [], .closesMenu),
        (.leftMouseDown, 0, [], .closesMenu), (.rightMouseDown, 0, [], .closesMenu),
        (.flagsChanged, 61, .maskAlternate, .pass), (.keyUp, 53, [], .pass), (.keyUp, 1, .maskCommand, .pass), (.leftMouseUp, 0, [], .pass),
    ] as [(CGEventType, CGKeyCode, CGEventFlags, KeyReroute)])
    func eachEventHasOneRoute(_ type: CGEventType, _ key: CGKeyCode, _ flags: CGEventFlags, _ route: KeyReroute) {
        #expect(KeyReroute(type, keyCode: key, flags: flags) == route)
    }

    /// A shortcut before Claude's menu has appeared leaves the reroute on: the menu would take the user's letters. A click always ends it.
    /// So does a shortcut while an app is only being opened: no menu is on its way there.
    @Test(arguments: [
        (false, 41, false, .never), (false, 41, true, .onceHis), (true, 41, false, .always), (true, 41, true, .always),
        (false, 0, false, .always), (true, 0, false, .always),
    ] as [(Bool, Int32, Bool, KeyReroute.Ending)])
    func whatEndsIt(_ isClick: Bool, _ claudes: Int32, _ claudesAppHasKeyboard: Bool, _ ending: KeyReroute.Ending) {
        #expect(KeyReroute.ending(isClick: isClick, claudes: claudes, claudesAppHasKeyboard: claudesAppHasKeyboard) == ending)
    }

    /// ⌘Space to Spotlight: neither app has the keyboard any more. No answer says nothing.
    @Test(arguments: [(99, false), (41, false), (7, true), (nil, false)] as [(Int32?, Bool)])
    func aShortcutThatTookHimElsewhereEndsIt(_ focused: Int32?, _ isElsewhere: Bool) {
        #expect(KeyReroute.isElsewhere(focused, theirs: 99, claudes: 41) == isElsewhere)
    }

    /// The user may have gone to Claude's app himself: with no menu open, its being in front keeps the user's letters away for a second at most.
    @Test func claudesAppInFrontKeepsItOnlyForAMoment() {
        #expect(KeyReroute.goesOn(menuOpen: true, claudesAppHasKeyboard: true, sinceClosed: .seconds(60)))
        #expect(KeyReroute.goesOn(menuOpen: false, claudesAppHasKeyboard: true, sinceClosed: .milliseconds(500)))
        #expect(!KeyReroute.goesOn(menuOpen: false, claudesAppHasKeyboard: true, sinceClosed: .seconds(1)))
        #expect(!KeyReroute.goesOn(menuOpen: false, claudesAppHasKeyboard: false, sinceClosed: .zero))
    }
}
