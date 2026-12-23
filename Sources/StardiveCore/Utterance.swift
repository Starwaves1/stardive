import Foundation

/// What a short utterance means on its own, decided locally without asking Claude.
public enum Utterance {
    /// Around "stop": politeness, the words people say before it ("no, stop it", "wait, stop"), and Stardive's name, which
    /// dictation may split ("Hey Star Dive, stop").
    static let stopFillers: Set<String> = ["it", "please", "now", "no", "oh", "wait", "hey", "ok", "okay", "just", "that",
                                            "stardive", "star", "dive"]
    static let answerWords: Set<String> = ["the", "one", "that", "this", "first", "second", "third", "fourth", "last", "other",
                                           "top", "bottom", "left", "right", "both", "neither", "none", "two", "three", "four",
                                           "1", "2", "3", "4", "yes", "no", "yeah", "nope", "ok", "okay", "sure", "please"]

    /// Lowercased words without punctuation; "don't" → "dont", "never mind" → "never", "mind".
    static func words(_ text: String) -> [String] {
        text.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "'", with: "")
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    /// The whole utterance is a stop: "stop", "stop it", "oh stop", "please stop", "stop stop stop stop stop". Only the
    /// word stop counts: on-device recognition turns noise into "No" or "Oh", and a misheard wait or cancel shouldn't kill
    /// a task. Up to four words around it; repeating stop is never too long.
    public static func isStop(_ text: String) -> Bool {
        let words = words(text)
        guard words.contains("stop"), words.count(where: { $0 != "stop" }) <= 4 else { return false }
        return words.allSatisfy { $0 == "stop" || stopFillers.contains($0) }
    }

    /// Just "no" ("no", "nope", "no no"), which answers a question rather than stopping when one is waiting.
    public static func isNo(_ text: String) -> Bool {
        let words = words(text)
        return (1...3).contains(words.count) && words.allSatisfy { ["no", "nope", "nah"].contains($0) }
    }

    /// Only makes sense as an answer to a question: "yes", "the second one", "that one".
    public static func isBareAnswer(_ text: String) -> Bool {
        let words = words(text)
        return (1...4).contains(words.count) && words.allSatisfy(answerWords.contains)
    }
}
