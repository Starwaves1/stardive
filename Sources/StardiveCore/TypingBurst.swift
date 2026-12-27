/// Splits text into what is posted between pauses: an app gets a burst of single-character key events, then a moment to take them in.
public enum TypingBurst {
    public enum Step: Sendable, Equatable {
        /// At most `limit` characters, none of them a line break. A pause follows, so a return can't overtake it.
        case burst(String)
        /// A press of the return key. "\r\n" is one `Character`, so one press.
        case newline
    }

    /// Characters in a burst. Equal to the chunk `QuietInput` types between looks at the user's voice, so each chunk pauses once.
    public static let limit = 12
    /// How long an app gets after each burst.
    public static let pause: Duration = .milliseconds(8)

    public static func split(_ text: String, limit: Int = limit) -> [Step] {
        var steps: [Step] = [], burst = ""
        func flush() {
            if !burst.isEmpty { steps.append(.burst(burst)) }
            burst = ""
        }
        for character in text {
            if character.isNewline {
                flush()
                steps.append(.newline)
            } else {
                burst.append(character)
                if burst.count == limit { flush() }
            }
        }
        flush()
        return steps
    }
}
