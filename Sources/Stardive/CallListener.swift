import AVFoundation
import StardiveCore
import Speech

/// Listens for the whole call with Apple's on-device recognizer, one recognition request per utterance on a
/// continuously running microphone. Audio is never saved or played.
@MainActor
final class CallListener {
    var onPartial: (String) -> Void = { _ in }
    /// What the user said, and from when to when.
    var onUtterance: (String, DateInterval) -> Void = { _, _ in }
    var onTick: () -> Void = {}
    /// The input device changed or recognition failed; the caller restarts listening.
    var onTrouble: (String) -> Void = { _ in }
    private var configObserver: NSObjectProtocol?

    private let recognizer = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private let feed = RequestBox()
    private var lease: MicEngine.Lease?
    private var task: SFSpeechRecognitionTask?
    private var segmenter = UtteranceSegmenter()
    /// When the first words of what the user is saying now came in.
    private var utteranceBegan: Date?
    private var ticker: Timer?
    private var requestStarted = Date()
    /// The current recognition request; late results from earlier ones are dropped.
    private var token = 0
    /// Each start and stop advances it, so a mic open that lands after a stop or a newer start closes at once.
    private var generation: UInt64 = 0

    var isListening: Bool { lease != nil }

    /// Throws when on-device recognition can't run, before anything touches the mic.
    func preflight() throws {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized,
              AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        else { throw SpeechCapture.Failure.notAuthorized }
        guard let recognizer, recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else { throw SpeechCapture.Failure.unavailable }
    }

    /// Opens the mic off the main thread and starts listening. Throws `CancellationError` when `stop()` or another
    /// `start` came first; the mic it opened is closed again.
    func start(silence: TimeInterval) async throws {
        stop()
        try preflight()
        let mine = generation
        segmenter = UtteranceSegmenter(silence: silence)
        let lease: MicEngine.Lease
        do {
            lease = try await MicEngine.open(tap: feed.tap)
        } catch {
            throw mine == generation ? error : CancellationError()
        }
        guard mine == generation else {
            MicEngine.close(lease)
            throw CancellationError()
        }
        self.lease = lease
        configObserver = lease.onConfigurationChange { [weak self] in self?.onTrouble("the microphone changed") }
        newRequest()
        ticker = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    /// Returns at once; the mic closes off the main thread.
    func stop() {
        generation &+= 1
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        ticker?.invalidate()
        ticker = nil
        if let lease { MicEngine.close(lease) }
        lease = nil
        task?.cancel()
        task = nil
        feed.request = nil
        segmenter.reset()
        utteranceBegan = nil
        token += 1
    }

    /// Drops what the user's saying now (it was acted on as a stop) and listens afresh.
    func discardUtterance() {
        guard lease != nil else { return }
        segmenter.reset()
        utteranceBegan = nil
        newRequest()
    }

    private func tick() {
        onTick()
        let now = Date()
        if let utterance = segmenter.finished(at: now) {
            let began = min(utteranceBegan ?? now, now)
            utteranceBegan = nil
            onPartial("")
            onUtterance(utterance, DateInterval(start: began, end: now))
            newRequest()
        } else if segmenter.partial.isEmpty, now.timeIntervalSince(requestStarted) > 50 {
            newRequest()
        }
    }

    private var failures: [Date] = []

    /// A recognizer error restarts recognition; three within 10 s restart the whole microphone path.
    private func recognitionFailed(_ reason: String) {
        failures = failures.filter { Date().timeIntervalSince($0) < 10 } + [Date()]
        if failures.count >= 3 {
            failures = []
            onTrouble("recognition kept failing: \(reason)")
        } else {
            newRequest()
        }
    }

    private func newRequest() {
        task?.cancel()
        feed.request?.endAudio()
        guard let recognizer else { return }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        feed.request = request
        requestStarted = Date()
        token += 1
        let mine = token
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let failure = error.map { "\($0.localizedDescription)" }
            let text = result?.bestTranscription.formattedString
            let ended = result?.speechRecognitionMetadata != nil
            Task { @MainActor in
                guard let self, mine == self.token else { return }
                if let failure, text == nil { return self.recognitionFailed(failure) }
                guard let text else { return }
                let now = Date()
                self.segmenter.heard(text, segmentEnded: ended, at: now)
                if self.utteranceBegan == nil, !self.segmenter.partial.isEmpty { self.utteranceBegan = now }
                self.onPartial(self.segmenter.partial)
            }
        }
    }
}

/// The microphone tap runs on an audio thread; it appends to whichever request is current.
final class RequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _request: SFSpeechAudioBufferRecognitionRequest?

    var request: SFSpeechAudioBufferRecognitionRequest? {
        get { lock.withLock { _request } }
        set { lock.withLock { _request = newValue } }
    }

    nonisolated var tap: @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void {
        { [weak self] buffer, _ in self?.request?.append(buffer) }
    }
}
