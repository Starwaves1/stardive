extension Glimpse {
    /// The display to send with a message said while Claude is working: the one it saw last. Its next click may already
    /// be on the way in that screenshot's coordinates, and sending another display would move the click there. nil when
    /// Claude has seen none, or that display is gone.
    public static func displayMidTask(seen: SeenFrames, in displays: [DisplayInfo]) -> DisplayInfo? {
        seen.last().flatMap { last in displays.first { $0.id == last.display } }
    }
}
