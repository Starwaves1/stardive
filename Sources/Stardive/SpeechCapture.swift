import AVFoundation
import StardiveCore
import Speech

/// On-device speech-to-text for one push-to-talk hold. Audio never leaves the Mac and is never saved or played.
@MainActor
final class SpeechCapture {
    enum Failure: Error, CustomStringConvertible {
        case unavailable
        case notAuthorized

        var description: String {
            switch self {
            case .unavailable: "On-device speech recognition isn't available. Turn on Dictation in System Settings › Keyboard so the language model downloads."
            case .notAuthorized: "Stardive needs Microphone and Speech Recognition access."
            }
        }
    }

    /// The mic didn't open while the hold is still held. Never called for a hold already let go, cancelled or superseded.
    var onOpenError: ((Error) -> Void)?

    private let recognizer = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var lease: MicEngine.Lease?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var transcript = Transcript()
    /// The stopped hold still waiting for the recognizer's final text.
    private var stopping: Stopping?
    /// Each hold, cancel and early release advances it, so a previous hold's mic open, late callbacks and fallback
    /// timer can't touch this one.
    private var generation: UInt64 = 0

    /// Starts recognition at once; the mic opens off the main thread and feeds it once it's up.
    /// A hold still finishing resolves now with what it heard so far: its words lead this hold's message.
    func start() throws {
        end(resolving: transcript.text)
        guard SFSpeechRecognizer.authorizationStatus() == .authorized,
              AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        else { throw Failure.notAuthorized }
        guard let recognizer, recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else { throw Failure.unavailable }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        let feed = RequestBox()
        feed.request = request

        transcript = Transcript()
        generation &+= 1
        let mine = generation
        self.request = request
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let segmentEnded = result?.speechRecognitionMetadata != nil
            let failed = error != nil
            Task { @MainActor in self?.receive(text, segmentEnded: segmentEnded, isFinal: isFinal || failed, generation: mine) }
        }
        Task { [weak self] in
            do {
                let lease = try await MicEngine.open(tap: feed.tap)
                guard let self, self.generation == mine else { return MicEngine.close(lease) }
                self.lease = lease
            } catch {
                guard let self, self.generation == mine else { return }
                StardiveLog.shared.write("voice", "microphone didn't start: \(error)")
                self.generation &+= 1
                self.task?.cancel()
                self.task = nil
                self.request = nil
                self.resolve()
                self.onOpenError?(error)
            }
        }
    }

    /// Stops listening now, so a hold started right after can't be stopped by it; the task resolves to the final text,
    /// or to what was heard so far once a newer hold supersedes it or 2 s pass.
    func stop() -> Task<String, Never> {
        guard request != nil else { return Self.done(transcript.text) }
        guard let lease else {
            // Released before the mic opened (a headset still switching): nothing more is coming, and the open closes
            // itself when it lands.
            let text = transcript.text
            end(resolving: text)
            return Self.done(text)
        }
        self.lease = nil
        MicEngine.close(lease)
        request?.endAudio()
        let stopping = Stopping()
        self.stopping = stopping
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            if let self, self.stopping === stopping { self.resolve() }
        }
        return Task { await stopping.text() }
    }

    func cancel() {
        end(resolving: "")
    }

    /// Ends the current recognition; a stopped hold still waiting resolves with `text`.
    private func end(resolving text: String) {
        generation &+= 1
        if let lease { MicEngine.close(lease) }
        lease = nil
        task?.cancel()
        task = nil
        request = nil
        stopping?.resolve(text)
        stopping = nil
    }

    private static func done(_ text: String) -> Task<String, Never> {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return Task { text }
    }

    private func receive(_ text: String?, segmentEnded: Bool, isFinal: Bool, generation mine: UInt64) {
        guard mine == generation else { return }
        if let text { transcript.receive(text, segmentEnded: segmentEnded) }
        if isFinal { resolve() }
    }

    private func resolve() {
        guard let stopping else { return }
        stopping.resolve(transcript.text)
        self.stopping = nil
        task = nil
        request = nil
    }
}

/// One stopped hold's final text, delivered once.
@MainActor
private final class Stopping {
    private var result: String?
    private var waiting: CheckedContinuation<String, Never>?

    func resolve(_ text: String) {
        guard result == nil else { return }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        result = text
        waiting?.resume(returning: text)
        waiting = nil
    }

    func text() async -> String {
        if let result { return result }
        return await withCheckedContinuation { waiting = $0 }
    }
}
