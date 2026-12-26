import Foundation
import Testing
@testable import StardiveCore

/// open_app and open_url answer once the window shows; an app that comes forward later still gives focus back.
@Suite(.timeLimit(.minutes(1))) struct OpeningGuardTests {
    /// Who has focus. The user is in 99, app 41 is being opened, 55 is a third app.
    final class Screen: @unchecked Sendable {
        private let lock = NSLock()
        private var state = (front: Int32(99), looks: 0, given: 0, ended: 0, wasCutShort: false)

        var front: Int32 {
            get { lock.withLock { state.front } }
            set { lock.withLock { state.front = newValue } }
        }
        var looks: Int { lock.withLock { state.looks } }
        var given: Int { lock.withLock { state.given } }
        var ended: Int { lock.withLock { state.ended } }
        var wasCutShort: Bool { lock.withLock { state.wasCutShort } }

        func look() -> Int32 { lock.withLock { state.looks += 1; return state.front } }
        func giveBack() { lock.withLock { (state.front, state.given, state.wasCutShort) = (99, state.given + 1, Task.isCancelled) } }
        func end() { lock.withLock { state.ended += 1 } }

        /// Returns once focus has been looked at `count` more times, or a watch ended.
        func looked(_ count: Int = 1) async throws {
            let (until, over) = (looks + count, ended)
            while looks < until, ended == over { try await Task.sleep(for: .milliseconds(1)) }
        }
    }

    let screen = Screen()
    let opening = OpeningGuard()

    /// `watch` is far longer than any test takes unless the test needs it to run out: a loaded machine sleeps late.
    func open(for watch: Duration = .seconds(30), poll: Duration = .milliseconds(1), _ launch: @Sendable () throws -> Void = {},
              until isShown: @Sendable (Duration) async -> Bool = { _ in true }) async throws {
        try await opening.watch(from: 99, for: watch, poll: poll, focused: { [screen] in screen.look() }, isOpened: { $0 == 41 },
                                giveBack: { [screen] in screen.giveBack() }, open: launch, until: isShown, end: { [screen] in screen.end() })
    }

    func left(_ fronts: [Int32], for watch: Duration = .seconds(600)) async throws -> Duration {
        var look = 0
        return try await FocusLoan.watchOpening(from: 99, for: watch, poll: .milliseconds(1), focused: { fronts[look] }, isOpened: { $0 == 41 },
                                                giveBack: {}, done: { _ in look += 1; return look == fronts.count })
    }

    @Test func theWatchEndsAsSoonAsTheWindowShowsAndSaysWhatIsLeft() async throws {
        #expect(FocusLoan.openingWatch == .milliseconds(800))
        let left = try await left([99, 99])
        #expect(left > .zero && left < .seconds(600))
    }

    @Test func nothingIsLeftOnceFocusWasGivenBackOrTimeIsUp() async throws {
        #expect(try await left([41, 99]) == .zero)
        #expect(try await left([99, 99], for: .zero) == .zero)
    }

    @Test func anAppThatComesForwardAfterItsWindowShowedGivesFocusBackOnce() async throws {
        try await open()
        #expect((screen.given, screen.ended) == (0, 0), "answered with the watch still on")
        try await screen.looked()
        screen.front = 41
        await opening.finish()
        #expect((screen.front, screen.given, screen.ended) == (99, 1, 1))
        screen.front = 41
        try await Task.sleep(for: .milliseconds(20))
        #expect((screen.front, screen.given) == (41, 1), "the second time is the user")
    }

    @Test func focusGivenBackBeforeTheAnswerIsNotGivenBackAgain() async throws {
        screen.front = 41
        try await open()
        #expect((screen.given, screen.ended) == (1, 1))
        screen.front = 41
        try await Task.sleep(for: .milliseconds(20))
        #expect((screen.front, screen.given) == (41, 1))
    }

    @Test func anotherAppTheUserSwitchesToKeepsFocus() async throws {
        try await open()
        screen.front = 55
        try await screen.looked(5)
        await opening.stop()
        #expect((screen.front, screen.given, screen.ended) == (55, 0, 1))
    }

    @Test func theWatchRunsOutByItself() async throws {
        try await open(for: .milliseconds(30))
        await opening.finish()
        #expect((screen.given, screen.ended) == (0, 1))
    }

    /// A focus loan right after open_app: Claude's own activation of the app must not be undone.
    @Test func aLoanStopsTheWatchBeforeItTakesFocus() async throws {
        try await open(poll: .seconds(600))
        await opening.stop()
        #expect(screen.ended == 1, "the user's keys are the user's again before the loan begins")
        let looks = screen.looks
        screen.front = 41
        try await Task.sleep(for: .milliseconds(20))
        #expect((screen.front, screen.given, screen.looks) == (41, 0, looks))
        await opening.stop()
        #expect(screen.ended == 1)
    }

    /// Else the loan would take the opened app for the one the user was in, and leave focus there.
    @Test func focusLostJustBeforeALoanGoesBackFirst() async throws {
        try await open(poll: .seconds(600))
        while screen.looks < 2 { try await Task.sleep(for: .milliseconds(1)) }
        screen.front = 41
        await opening.stop()
        #expect((screen.front, screen.given, screen.ended) == (99, 1, 1))
        #expect(!screen.wasCutShort)
    }

    @Test func aFailedOrCancelledOpeningEndsOnce() async throws {
        await #expect(throws: DesktopError.self) { try await open({ throw DesktopError("no app named X") }) }
        #expect((screen.looks, screen.ended) == (0, 1))
        let call = Task { try await open(until: { _ in false }) }
        try await screen.looked()
        call.cancel()
        await #expect(throws: CancellationError.self) { try await call.value }
        #expect(screen.ended == 2)
    }

    @Test func aSecondOpeningReplacesTheWatchOfTheFirst() async throws {
        try await open()
        try await open()
        while screen.ended < 1 { try await Task.sleep(for: .milliseconds(1)) }
        try await screen.looked(5)
        #expect(screen.ended == 1, "the second one is still on")
        await opening.stop()
        #expect((screen.given, screen.ended) == (0, 2))
    }

    /// A browser is usually on screen already, still showing the page before the link.
    @Test func aLinkShowsOnceTheBrowsersWindowChanges() {
        let before = LinkWindow(number: 7, title: "News")
        #expect(!LinkWindow.shows(before, before: before, after: .milliseconds(799)))
        #expect(LinkWindow.shows(before, before: before, after: .milliseconds(800)), "the same page again")
        #expect(LinkWindow.shows(LinkWindow(number: 7, title: "New Tab"), before: before, after: .zero))
        #expect(LinkWindow.shows(LinkWindow(number: 8, title: "News"), before: before, after: .zero))
        #expect(LinkWindow.shows(before, before: nil, after: .zero), "its first window")
        #expect(!LinkWindow.shows(nil, before: before, after: .seconds(2)))
    }
}
