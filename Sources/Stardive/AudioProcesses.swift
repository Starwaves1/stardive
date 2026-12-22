import StardiveCore

extension AudioProcesses {
    /// `users()` off the main thread: CoreAudio's process list can stall while a Bluetooth headset switches profile.
    static func usersOffMain() async -> [AudioUser] {
        await Task.detached(priority: .userInitiated) { users() }.value
    }
}
