import AVFoundation

/// The microphone, opened and closed off the main thread. Starting an `AVAudioEngine` can block for seconds while a
/// Bluetooth headset switches to its call profile, so every engine call runs on one serial queue: a close always runs
/// after its open, and an open after any close queued before it, without the main thread waiting on either.
enum MicEngine {
    private static let queue = DispatchQueue(label: "dev.stardive.app.mic", qos: .userInitiated)

    /// One open microphone. Its engine is touched only on the mic queue.
    final class Lease: @unchecked Sendable {
        fileprivate let engine: AVAudioEngine

        fileprivate init(_ engine: AVAudioEngine) {
            self.engine = engine
        }

        /// Calls `action` on the main thread when the input device or its format changes. Observe only once `open`
        /// has returned: a headset switching profile while the engine starts posts the same notification.
        func onConfigurationChange(_ action: @escaping @MainActor () -> Void) -> NSObjectProtocol {
            NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { _ in
                MainActor.assumeIsolated { action() }
            }
        }
    }

    /// Starts the microphone with `tap` receiving its buffers on the audio thread.
    static func open(tap: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void) async throws -> Lease {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                let engine = AVAudioEngine()
                let input = engine.inputNode
                input.installTap(onBus: 0, bufferSize: 1024, format: input.outputFormat(forBus: 0), block: tap)
                engine.prepare()
                do {
                    try engine.start()
                    continuation.resume(returning: Lease(engine))
                } catch {
                    input.removeTap(onBus: 0)
                    engine.reset()
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Stops the microphone. Returns at once; the engine stops on the mic queue.
    static func close(_ lease: Lease) {
        queue.async {
            lease.engine.inputNode.removeTap(onBus: 0)
            lease.engine.stop()
            lease.engine.reset()
        }
    }
}
