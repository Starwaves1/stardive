import Testing
@testable import StardiveCore

/// Typed text is posted in bursts with one pause after each, and every line break is a press of return.
struct TypingBurstTests {
    /// The text the steps type, with each return as "\n".
    func typed(_ steps: [TypingBurst.Step]) -> String {
        steps.map { if case .burst(let text) = $0 { text } else { "\n" } }.joined()
    }

    func pauses(_ steps: [TypingBurst.Step]) -> Int {
        steps.count { $0 != .newline }
    }

    @Test func noTextIsNothingToType() {
        #expect(TypingBurst.split("") == [])
    }

    @Test func textUpToTheLimitIsOneBurst() {
        #expect(TypingBurst.split("a") == [.burst("a")])
        #expect(TypingBurst.split("abc", limit: 4) == [.burst("abc")])
        #expect(TypingBurst.split("abcd", limit: 4) == [.burst("abcd")])
    }

    @Test func longerTextIsSplitInOrder() {
        #expect(TypingBurst.split("abcde", limit: 4) == [.burst("abcd"), .burst("e")])
        #expect(TypingBurst.split("abcdefgh", limit: 4) == [.burst("abcd"), .burst("efgh")])
    }

    /// As one `Character`, "\r\n" equals neither "\r" nor "\n": it was once typed as a literal character.
    @Test(arguments: ["\n", "\r", "\r\n"]) func aLineBreakIsOneReturnAfterTheTextBeforeIt(_ lineBreak: String) {
        #expect(TypingBurst.split(lineBreak) == [.newline])
        #expect(TypingBurst.split("ab\(lineBreak)cd") == [.burst("ab"), .newline, .burst("cd")])
        #expect(TypingBurst.split("ab\(lineBreak)") == [.burst("ab"), .newline])
        #expect(TypingBurst.split("\(lineBreak)ab") == [.newline, .burst("ab")])
        #expect(TypingBurst.split("ab\(lineBreak)\(lineBreak)cd") == [.burst("ab"), .newline, .newline, .burst("cd")])
    }

    @Test func aLineBreakStartsTheCountAgain() {
        #expect(TypingBurst.split("abcd\nefghi", limit: 4) == [.burst("abcd"), .newline, .burst("efgh"), .burst("i")])
        #expect(TypingBurst.split("abc\ndef", limit: 4) == [.burst("abc"), .newline, .burst("def")])
    }

    /// A tab is typed, as it always was.
    @Test func otherWhitespaceIsText() {
        #expect(TypingBurst.split("a\tb c") == [.burst("a\tb c")])
    }

    /// The limit counts what the user sees as characters, and never cuts one in two.
    @Test func emojiAndAccentsStayWhole() {
        let family = "👨‍👩‍👧‍👦", flag = "🇱🇰", thumb = "👍🏽", accented = "e\u{301}"
        #expect(TypingBurst.split(family + flag + thumb + accented, limit: 2) == [.burst(family + flag), .burst(thumb + accented)])
    }

    @Test(arguments: [1, 11, 12, 13, 120, 1000]) func onePauseABurstInsteadOfOneACharacter(_ count: Int) {
        let text = String(repeating: "x", count: count)
        let steps = TypingBurst.split(text)
        #expect(pauses(steps) == (count + TypingBurst.limit - 1) / TypingBurst.limit)
        #expect(typed(steps) == text)
    }

    /// What `type` sends in chunks pauses no more often than the same text in one piece.
    @Test func eachChunkOfTypingPausesOnce() {
        let text = String(repeating: "héllo 👋 ", count: 40)
        let chunks = QuietInput.chunks(text)
        #expect(chunks.allSatisfy { TypingBurst.split($0) == [.burst($0)] })
        #expect(chunks.count == TypingBurst.split(text).count)
    }

    @Test func nothingIsLostOrReordered() {
        let text = "let x = 1\r\n\tif x > 0 { print(\"añb👍🏽\") }\n\nthe end of a much longer line than one burst\r"
        #expect(typed(TypingBurst.split(text)) == text.replacing("\r\n", with: "\n").replacing("\r", with: "\n"))
    }
}
