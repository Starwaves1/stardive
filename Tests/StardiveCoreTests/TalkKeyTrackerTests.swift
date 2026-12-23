import Testing
@testable import StardiveCore

/// The talk key's hold follows key events only; a lost key-up is recovered by the next event that proves it. A modifier
/// talk key pressed with anything else is a shortcut, never a hold.
struct TalkKeyTrackerTests {
    let option = TalkKey.rightOption
    /// Right ⌥ held: device bit 0x40 plus the device-independent Option flag.
    let optionHeld: UInt = 0x40 | 0x80000
    /// Left ⌘ held alone, right ⌥ let go.
    let leftCommandOnly: UInt = 0x08 | 0x100000
    /// Left ⌥ held alone.
    let leftOptionOnly: UInt = 0x20 | 0x80000
    let capsLock: UInt = 0x10000
    let fn: UInt = 0x800000
    /// The A key's code: any key but Esc.
    let aKey: UInt16 = 0

    func edge(_ key: TalkKey, _ kind: TalkKey.EventKind, flags: UInt = 0) -> TalkKey.Edge {
        let code = key.modifier?.code ?? key.functionKeyCode!
        return key.edge(kind, keyCode: code, flags: flags)!
    }

    /// Right ⌥ down alone, past the grace: a live hold.
    func liveOption() -> TalkKeyTracker {
        var t = TalkKeyTracker()
        _ = t.feed(edge(option, .flagsChanged, flags: optionHeld), at: 1, flags: optionHeld, talkKey: option)
        _ = t.graceElapsed()
        return t
    }

    @Test(arguments: [TalkKey.rightOption, .rightCommand, .rightControl])
    func aModifierHoldStopsClaude250msAfterKeyDown(key: TalkKey) {
        let delay = TalkKeyTracker.stopHoldDelay(for: key, chordGrace: .milliseconds(150))
        #expect(delay == .milliseconds(100))
    }

    @Test(arguments: [TalkKey.f13, .f20]) func aFunctionKeyHoldWaitsTheWhole250ms(key: TalkKey) {
        #expect(TalkKeyTracker.stopHoldDelay(for: key, chordGrace: .milliseconds(150)) == .milliseconds(250))
    }

    @Test func aGraceLongerThanTheStopHoldLeavesNoDelay() {
        #expect(TalkKeyTracker.stopHoldDelay(for: option, chordGrace: .milliseconds(400)) == .zero)
    }

    @Test func aModifierHoldArmsThenBeginsAfterTheGraceAndEnds() {
        var t = TalkKeyTracker()
        let r1 = t.feed(edge(option, .flagsChanged, flags: optionHeld), at: 1, flags: optionHeld, talkKey: option)
        #expect(r1 == .arm)
        #expect(t.phase == .pending)
        #expect(!t.isHolding)
        let r2 = t.graceElapsed()
        #expect(r2 == .began)
        #expect(t.isHolding)
        let r3 = t.graceElapsed()
        #expect(r3 == .none)
        let r4 = t.feed(edge(option, .flagsChanged, flags: 0), at: 2, talkKey: option)
        #expect(r4 == .ended)
        #expect(t.phase == .idle)
        let r5 = t.feed(edge(option, .flagsChanged, flags: 0), at: 3, talkKey: option)
        #expect(r5 == .none)
    }

    @Test func aFunctionKeyHoldBeginsAtOnceAndEnds() {
        var t = TalkKeyTracker()
        let r6 = t.feed(edge(.f13, .keyDown), at: 1, talkKey: .f13)
        #expect(r6 == .began)
        #expect(t.isHolding)
        let r7 = t.feed(edge(.f13, .keyUp), at: 2, talkKey: .f13)
        #expect(r7 == .ended)
        #expect(!t.isHolding)
    }

    /// F13–F20 aren't chord keys: other keys and modifiers during the hold leave it alone.
    @Test func aFunctionKeyHoldIgnoresKeysAndModifiers() {
        var t = TalkKeyTracker()
        _ = t.feed(.down, at: 1, flags: leftCommandOnly, talkKey: .f13)
        #expect(t.isHolding)
        let r8 = t.chordKey(aKey, hardware: true, isRepeat: false)
        #expect(r8 == .none)
        let r9 = t.otherModifierDown(hardware: true)
        #expect(r9 == .none)
        let r10 = t.flagsChanged(0, hardware: true, talkKey: .f13)
        #expect(r10 == .none)
        let r11 = t.pointerClick()
        #expect(r11 == .none)
        #expect(t.isHolding)
    }

    @Test(arguments: [0x08 | 0x100000, 0x02 | 0x20000, 0x01 | 0x40000, 0x20 | 0x80000, 0x800000] as [UInt])
    func anotherModifierAlreadyDownIsAShortcut(other: UInt) {
        var t = TalkKeyTracker()
        let r12 = t.feed(.down, at: 1, flags: optionHeld | other, talkKey: option)
        #expect(r12 == .none)
        #expect(t.phase == .chorded)
        let r13 = t.graceElapsed()
        #expect(r13 == .none)
        let r14 = t.feed(.up, at: 2, flags: other, talkKey: option)
        #expect(r14 == .none)
        #expect(t.phase == .idle)
    }

    @Test func capsLockIsNotAChord() {
        var t = TalkKeyTracker()
        let r15 = t.feed(.down, at: 1, flags: optionHeld | capsLock, talkKey: option)
        #expect(r15 == .arm)
        let r16 = t.flagsChanged(optionHeld | capsLock, hardware: true, talkKey: option)
        #expect(r16 == .none)
        let r17 = t.graceElapsed()
        #expect(r17 == .began)
    }

    @Test func otherModifierDetectionExcludesTheTalkKeysOwnBits() {
        #expect(!option.otherModifiersHeld(optionHeld))
        #expect(option.otherModifiersHeld(optionHeld | leftOptionOnly))
        #expect(option.otherModifiersHeld(optionHeld | fn))
        #expect(!option.otherModifiersHeld(optionHeld | capsLock))
        #expect(!TalkKey.rightCommand.otherModifiersHeld(0x10 | 0x100000))
        #expect(TalkKey.rightCommand.otherModifiersHeld(0x10 | 0x100000 | 0x08))
        #expect(!TalkKey.rightControl.otherModifiersHeld(0x2000 | 0x40000))
        #expect(TalkKey.rightControl.otherModifiersHeld(0x2000 | 0x40000 | optionHeld))
        #expect(!TalkKey.f13.otherModifiersHeld(leftCommandOnly))
    }

    @Test func aKeyBeforeTheGraceIsAShortcut() {
        var t = TalkKeyTracker()
        _ = t.feed(.down, at: 1, flags: optionHeld, talkKey: option)
        let r18 = t.chordKey(aKey, hardware: true, isRepeat: false)
        #expect(r18 == .cancelledPending)
        #expect(t.phase == .chorded)
        let r19 = t.graceElapsed()
        #expect(r19 == .none)
        let r20 = t.feed(.up, at: 2, talkKey: option)
        #expect(r20 == .none)
        #expect(t.phase == .idle)
    }

    @Test func aModifierBeforeTheGraceIsAShortcut() {
        var t = TalkKeyTracker()
        _ = t.feed(.down, at: 1, flags: optionHeld, talkKey: option)
        let r21 = t.flagsChanged(optionHeld | leftCommandOnly, hardware: true, talkKey: option)
        #expect(r21 == .cancelledPending)
        let r22 = t.graceElapsed()
        #expect(r22 == .none)
        let r23 = t.feed(.up, at: 2, flags: leftCommandOnly, talkKey: option)
        #expect(r23 == .none)
    }

    @Test func aClickBeforeTheGraceIsAShortcut() {
        var t = TalkKeyTracker()
        _ = t.feed(.down, at: 1, flags: optionHeld, talkKey: option)
        let r24 = t.pointerClick()
        #expect(r24 == .cancelledPending)
        let r25 = t.graceElapsed()
        #expect(r25 == .none)
        let r26 = t.feed(.up, at: 2, talkKey: option)
        #expect(r26 == .none)
    }

    /// A click while dictating is the user's business: the hold goes on.
    @Test func aClickDuringTheHoldKeepsIt() {
        var t = liveOption()
        let r27 = t.pointerClick()
        #expect(r27 == .none)
        #expect(t.isHolding)
    }

    /// A tap shorter than the grace is nothing: no hold, no "Didn't catch that."
    @Test func aQuickTapIsNothing() {
        var t = TalkKeyTracker()
        _ = t.feed(.down, at: 1, flags: optionHeld, talkKey: option)
        let r28 = t.feed(.up, at: 1.05, talkKey: option)
        #expect(r28 == .none)
        #expect(t.phase == .idle)
        let r29 = t.graceElapsed()
        #expect(r29 == .none)
    }

    @Test func aKeyDuringTheHoldDropsIt() {
        var t = liveOption()
        let r30 = t.chordKey(aKey, hardware: true, isRepeat: false)
        #expect(r30 == .cancelledLive)
        #expect(t.phase == .chorded)
        let r31 = t.feed(.up, at: 2, talkKey: option)
        #expect(r31 == .none)
        #expect(t.phase == .idle)
    }

    @Test func aModifierDuringTheHoldDropsIt() {
        var t = liveOption()
        let r32 = t.flagsChanged(optionHeld | leftCommandOnly, hardware: true, talkKey: option)
        #expect(r32 == .cancelledLive)
        let r33 = t.otherModifierDown(hardware: true)
        #expect(r33 == .none)
        let r34 = t.feed(.up, at: 2, flags: leftCommandOnly, talkKey: option)
        #expect(r34 == .none)
    }

    /// Wispr's synthetic ⌘V (pasting an earlier hold's words) is not the user's hand: it never makes a chord.
    @Test func syntheticKeysAndModifiersNeverMakeAChord() {
        var pending = TalkKeyTracker()
        _ = pending.feed(.down, at: 1, flags: optionHeld, talkKey: option)
        let r35 = pending.chordKey(aKey, hardware: false, isRepeat: false)
        #expect(r35 == .none)
        let r36 = pending.otherModifierDown(hardware: false)
        #expect(r36 == .none)
        let r37 = pending.flagsChanged(optionHeld | 0x100000, hardware: false, talkKey: option)
        #expect(r37 == .none)
        let r38 = pending.graceElapsed()
        #expect(r38 == .began)

        var live = liveOption()
        let r39 = live.chordKey(aKey, hardware: false, isRepeat: false)
        #expect(r39 == .none)
        let r40 = live.flagsChanged(0x100000, hardware: false, talkKey: option)
        #expect(r40 == .none)
        let r41 = live.flagsChanged(0, hardware: false, talkKey: option)
        #expect(r41 == .none)
        #expect(live.isHolding)
    }

    /// Esc is never a chord: Esc Esc cancels a live hold through the panel, which swallows Wispr's paste.
    @Test func escapeNeverMakesAChord() {
        var live = liveOption()
        #expect(live.chordKey(TalkKeyTracker.escape, hardware: true, isRepeat: false) == .none)
        #expect(live.isHolding)
        #expect(live.feed(.up, at: 2, talkKey: option) == .ended)

        var pending = TalkKeyTracker()
        _ = pending.feed(.down, at: 1, flags: optionHeld, talkKey: option)
        #expect(pending.chordKey(TalkKeyTracker.escape, hardware: true, isRepeat: false) == .none)
        #expect(pending.graceElapsed() == .began)
    }

    @Test func aRepeatingKeyIsNotANewChord() {
        var t = liveOption()
        let r42 = t.chordKey(aKey, hardware: true, isRepeat: true)
        #expect(r42 == .none)
        #expect(t.isHolding)
    }

    @Test func aDownWhileHoldingEndsTheLostHoldThenBegins() {
        var t = TalkKeyTracker()
        _ = t.feed(.down, at: 1, talkKey: .f13)
        let r43 = t.feed(.down, at: 5, talkKey: .f13)
        #expect(r43 == .restarted)
        #expect(t.isHolding)
        let r44 = t.feed(.up, at: 6, talkKey: .f13)
        #expect(r44 == .ended)

        var m = liveOption()
        let r45 = m.feed(.down, at: 5, flags: optionHeld, talkKey: option)
        #expect(r45 == .restarted)
        #expect(m.isHolding)
    }

    /// The lost hold's words still go; the new press, made with ⌘ down, is a shortcut.
    @Test func aChordedDownWhileHoldingEndsTheLostHold() {
        var t = liveOption()
        let r46 = t.feed(.down, at: 5, flags: optionHeld | leftCommandOnly, talkKey: option)
        #expect(r46 == .ended)
        #expect(t.phase == .chorded)
        let r47 = t.feed(.up, at: 6, talkKey: option)
        #expect(r47 == .none)
    }

    @Test func theSameDownTwiceFiresOnce() {
        var t = TalkKeyTracker()
        let r48 = t.feed(.down, at: 1, talkKey: .f13)
        #expect(r48 == .began)
        let r49 = t.feed(.down, at: 1, talkKey: .f13)
        #expect(r49 == .none)
        #expect(t.isHolding)
        var m = TalkKeyTracker()
        let r50 = m.feed(.down, at: 1, flags: optionHeld, talkKey: option)
        #expect(r50 == .arm)
        let r51 = m.feed(.down, at: 1, flags: optionHeld, talkKey: option)
        #expect(r51 == .none)
        #expect(m.phase == .pending)
    }

    @Test func aHardwareModifierChangeWithTheBitClearEndsTheHold() {
        var t = liveOption()
        let r52 = t.flagsChanged(leftCommandOnly, hardware: true, talkKey: option)
        #expect(r52 == .ended)
        #expect(!t.isHolding)
        let r53 = t.flagsChanged(0, hardware: true, talkKey: option)
        #expect(r53 == .none)
    }

    /// A missed key-up after a chord or a short tap recovers to idle without ending anything.
    @Test func aMissedUpAfterAChordOrTapRecoversQuietly() {
        var chorded = liveOption()
        _ = chorded.chordKey(aKey, hardware: true, isRepeat: false)
        let r54 = chorded.flagsChanged(leftCommandOnly, hardware: true, talkKey: option)
        #expect(r54 == .none)
        #expect(chorded.phase == .idle)
        let r55 = chorded.feed(.down, at: 9, flags: optionHeld, talkKey: option)
        #expect(r55 == .arm)

        var pending = TalkKeyTracker()
        _ = pending.feed(.down, at: 1, flags: optionHeld, talkKey: option)
        let r56 = pending.flagsChanged(0, hardware: true, talkKey: option)
        #expect(r56 == .none)
        #expect(pending.phase == .idle)
        let r57 = pending.graceElapsed()
        #expect(r57 == .none)
    }

    @Test func aHardwareModifierChangeWithOnlyTheTalkKeyKeepsTheHold() {
        var t = liveOption()
        let r58 = t.flagsChanged(optionHeld, hardware: true, talkKey: option)
        #expect(r58 == .none)
        #expect(t.isHolding)
    }

    @Test func resetSaysWhetherAHoldWasRunning() {
        var t = TalkKeyTracker()
        let r59 = t.reset()
        #expect(!r59)
        _ = t.feed(.down, at: 1, talkKey: .f13)
        let r60 = t.reset()
        #expect(r60)
        #expect(!t.isHolding)
        let r61 = t.feed(.up, at: 2, talkKey: .f13)
        #expect(r61 == .none)
        let r62 = t.feed(.down, at: 1, talkKey: .f13)
        #expect(r62 == .began)
    }

    @Test func resetForgetsAPendingOrChordedPress() {
        var pending = TalkKeyTracker()
        _ = pending.feed(.down, at: 1, flags: optionHeld, talkKey: option)
        let r63 = pending.reset()
        #expect(!r63)
        #expect(pending.phase == .idle)
        let r64 = pending.graceElapsed()
        #expect(r64 == .none)

        var chorded = TalkKeyTracker()
        _ = chorded.feed(.down, at: 1, flags: optionHeld | leftCommandOnly, talkKey: option)
        let r65 = chorded.reset()
        #expect(!r65)
        #expect(chorded.phase == .idle)
    }
}
