import AppKit
import Carbon
import ServiceManagement
import StardiveCore

/// Glue between the keys, the microphone, the claude session and the panel.
@MainActor
final class Controller: ObservableObject {
    enum Status: Equatable {
        case ready, listening, working, waitingForYou, stopped
    }

    @Published private(set) var isListening = false
    @Published private(set) var agentStatus: Status = .ready
    /// "Waiting for you" is the lifecycle's to say, so the panel goes back to working the moment Claude acts again.
    var status: Status { Self.shown(listening: isListening, agent: agentStatus, phase: conductor.lifecycle.phase) }

    nonisolated static func shown(listening: Bool, agent: Status, phase: TaskLifecycle.Phase) -> Status {
        if listening { return .listening }
        if agent == .working, case .awaitingReply = phase { return .waitingForYou }
        return agent
    }
    @Published private(set) var conductor = Conductor() {
        didSet {
            if conductor.lifecycle.epoch != oldValue.lifecycle.epoch { drawings.clear() }
            if conductor.replies != oldValue.replies { scheduleReplyExpiry() }
        }
    }
    /// Drops a hold whose key-up never arrived, so a lost event can't leave the mic and pill on for good.
    private var holdWatchdog: Task<Void, Never>?
    private static let holdLimit: Duration = .seconds(180)
    /// Stops the running task once the talk key has been held long enough; a release or chord before then cancels it.
    private var holdStopTask: Task<Void, Never>?
    @Published private(set) var call: CallStatus = .off
    @Published private(set) var history = ChatHistory()
    @Published private(set) var missingPermissions: [Permission] = Permission.missing

    var onNeedsAttention: () -> Void = {}

    private let options: SessionOptions
    private let settingsFile = SettingsFile()
    private let live = SettingsBox()
    /// Changes apply at once where they can; model, scripts, memory and call silence on the next task or call.
    @Published var settings: StardiveSettings {
        didSet {
            // Assigning a @Published property here runs didSet again, so only assign when it changes something.
            let normalized = settings.normalized()
            guard settings == normalized else { return settings = normalized }
            guard settings != oldValue else { return }
            live.value = settings
            apply(settings)
            if settings.model != oldValue.model { warnedFastFallback = false }
            if settings.launchAtLogin != oldValue.launchAtLogin { setLaunchAtLogin(settings.launchAtLogin) }
            do { try settingsFile.save(settings) } catch { log("settings not saved: \(error)") }
        }
    }
    var onTaskStarted: () -> Void = {}
    var onOpenSettings: () -> Void = {} {
        didSet { keys.onOpenSettings = onOpenSettings }
    }
    private let voice: PushToTalk
    private let eyes: any Desktop
    private let seen = SeenFrames()
    private let listener = CallListener()
    private var callWatch: Timer?
    /// Nil until the apps already on a call when this one started are known.
    private var otherCall: OtherCallWatch?
    private var checkingOtherCall = false
    private var callSpeech = CallSpeech()
    /// Each call, so a check of the apps on the mic that lands after its call ended is dropped.
    private var calls = CallAttempts()
    /// Each opening of the call's mic, and each reconnect wait, so one that lands late is dropped.
    private var callAttempts = CallAttempts()
    private var callReconnects = CallReconnects()
    /// Memory changes show in the history once their result says whether they happened.
    private var memorySteps: [String: String] = [:]
    @Published private(set) var memoryTree: String?
    @Published private(set) var usage = UsageSummary()
    /// The user's claude.ai connectors, from `claude mcp list` (cached an hour), and those granted for this task.
    @Published private(set) var found = ConnectorDiscovery.Found(connectors: [], failed: false)
    var connectors: [Connector] { found.connectors }
    private var connectorRefresh = ConnectorRefresh()
    /// Tool names sessions have seen, for the catalog's "good for" lines (names only, kept for this run).
    private var seenTools: [String] = []
    private let resolver = ServerResolver()
    private let approvals: any ApprovalClassifier = ClaudeApprovalClassifier()
    /// claude's id for the running conversation, for --resume.
    private var sessionID: String?
    private static let archiving = DispatchQueue(label: "dev.stardive.transcripts", qos: .utility)
    /// What to send in a fresh session if a resume fails before claude starts.
    private var resumeFallback: String?
    var grants: Grants { conductor.grants }
    private var subtask: AgentSession?
    private var subtaskDone: CheckedContinuation<OverlayReply, Never>?
    private var permission: CheckedContinuation<ConnectorScope, Never>?
    private var subtaskMeter = UsageMeter()
    private var subtaskSteps = 0
    private let prompt = ConnectorPrompt()
    private var promptTimer: Timer?
    let usageLog = UsageLog()
    private var meter = UsageMeter()
    private var stepsThisTurn = 0
    /// Opus Fast's fall back to standard speed is shown once a session, not on every turn.
    private var warnedFastFallback = false
    let memory = MemoryStore()
    private var sending: Task<Void, Never>?
    private let keys = KeyWatcher()
    private let drawings: DrawingOverlay
    private var session: AgentSession?
    /// The `stardive mcp` child of `session`, pinned when the session starts.
    private var mcpPID: pid_t?
    private var generation = 0
    private var expiryTimer: Timer?
    private var replyTimer: Timer?
    private let log: (String) -> Void = { StardiveLog.shared.write("app", $0) }

    init(options: SessionOptions, drawings: DrawingOverlay) {
        self.options = options
        self.drawings = drawings
        let (loaded, warning) = SettingsFile().load()
        settings = loaded
        live.value = loaded
        if let warning { StardiveLog.shared.write("app", warning) }
        eyes = options.fakeFixture.flatMap { try? FakeDesktop(path: URL(fileURLWithPath: $0), actionLog: nil) } ?? LiveDesktop(stardivePID: getpid())
        let apple = SpeechCapture()
        voice = PushToTalk(wispr: WisprApp(), panel: CaptureWindow(), focus: AppFocus(), apple: apple,
                           engine: { [live] in live.value.voiceEngine }, log: { StardiveLog.shared.write("voice", $0) })
        apple.onOpenError = { [weak self] _ in
            guard let self else { return }
            keys.resetTalk()
            dropHold("the microphone didn't start")
            notify("Couldn't start the microphone.")
        }
        drawings.onSay = { [weak self] in self?.say($0) }
        drawings.inputPaused = { [weak self] in (self?.voice.gatesInput ?? false) || (self?.callSpeech.speaking ?? false) }
        drawings.saidHost = { [weak self] in self?.conductor.named(host: $0) ?? false }
        drawings.isLive = { [weak self] in self?.session != nil }
        drawings.holdReason = { [weak self] in self?.conductor.inputHold() }
        drawings.trusts = { [weak self] sender in
            guard let self else { return false }
            if mcpPID == nil { pinMCPServer() }
            return mcpPID == sender
        }
        drawings.onStep = { [weak self] in self?.history.step($0, at: Date()) }
        drawings.requestConnector = { [weak self] name, reason in self?.requestConnector(name, reason: reason) ?? "Stardive is shutting down" }
        drawings.endCall = { [weak self] reason in self?.claudeEndsCall(reason) ?? "Stardive is shutting down" }
        drawings.claudeCode = { [weak self] task, reason, cwd in
            await self?.claudeCode(task: task, reason: reason, cwd: cwd) ?? OverlayReply(error: "Stardive is shutting down")
        }
        prompt.onAnswer = { [weak self] scope in
            guard let self else { return }
            switch conductor.click(scope) {
            case .request(let request, let scope): decide(scope, request)
            case .keep(let connector): keepAlways(connector)
            case .dismissKeep: closePrompt()
            case .none: break
            }
        }
        keys.onTalkBegan = { [weak self] in self?.talkBegan() }
        keys.onTalkEnded = { [weak self] in self?.talkEnded() }
        keys.onTalkCancelled = { [weak self] in self?.abandonHold() }
        keys.onCallToggle = { [weak self] in self?.toggleCall(from: "hotkey") }
        listener.onPartial = { [weak self] partial in
            guard let self, case .listening = call else { return }
            call = .listening(partial: partial)
            if !partial.isEmpty { callReconnects.healthy() }
            if callSpeech.partial(partial, at: Date()) { stopFromCall() }
        }
        listener.onTrouble = { [weak self] reason in self?.reconnectCall(reason) }
        listener.onTick = { [weak self] in
            guard let self, callSpeech.due(at: Date()) else { return }
            stopFromCall()
        }
        listener.onUtterance = { [weak self] text, spoken in
            self?.callSpeech.resolved()
            self?.log("call heard \(text.count) characters")
            self?.hear(text, spoken: spoken)
        }
        keys.onDoubleEscape = { [weak self] in
            guard let self else { return }
            switch conductor.escapeTwice(listening: isListening || voice.gatesInput) {
            case .stop: stop()
            case .clearScreen: drawings.clear()
            }
        }
    }

    func start() {
        RunFiles().sweep()
        archiveTranscripts()
        apply(settings)
        refreshUsage()
        refreshConnectors()
        keys.start()
        drawings.listen()
        expiryTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.expireQuietSession() }
        }
        log("launched fake=\(options.fakeFixture != nil)")
    }

    func refreshPermissions() {
        missingPermissions = Permission.missing
    }

    func stop() {
        dropHold()
        stopTask(because: "the user stopped the task.")
        log("stop")
    }

    /// Ends the task and everything it runs, leaving a hold alone.
    private func stopTask(because reason: String) {
        closeSession(because: reason)
        agentStatus = .stopped
        conductor.stopped(pointer: NSEvent.globalPointer, at: Date())
    }

    private func apply(_ settings: StardiveSettings) {
        if keys.talkKey != settings.talkKey {
            // The old key's up would never be seen as the new key's: a hold on it now would never end.
            if keys.resetTalk() || isListening { dropHold("talk key changed") }
            keys.talkKey = settings.talkKey
        }
        ThemeNow.holdKey = settings.talkKey
        keys.callHotkey = settings.callHotkey
        conductor.requireWakeWord = settings.callWakeWord
        conductor.replies.settings = settings.replyStyle
    }

    private func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            log("launch at login: \(error)")
        }
    }

    func openMemoryFolder() {
        try? memory.prepare()
        NSWorkspace.shared.open(memory.root)
    }

    /// Lists the connectors again if the list is old. A task that starts meanwhile goes ahead with the list there is.
    func refreshConnectors() {
        guard connectorRefresh.begin(at: Date()) else { return }
        Task {
            let fresh = await Task.detached { [resolver] in
                resolver.addingLocalServers(to: ConnectorDiscovery.load { try ConnectorDiscovery.claudeList() })
            }.value
            connectorRefresh.finish(fresh, at: Date())
            if !fresh.failed || connectors.isEmpty { found = fresh }
            if fresh.failed { log("connectors not refreshed; keeping \(connectors.count) until they're next needed") }
        }
    }

    func revoke(_ id: String) {
        conductor.grants.revoke(id)
        settings.connectorsAlways.removeAll { $0 == id }
    }

    private func allowed(_ id: String) -> Bool { grants.allows(id, always: settings.connectorsAlways) }

    private func ask(_ connector: Connector, reason: String, note: String? = nil) {
        conductor.ask(for: connector, reason: reason, at: Date())
        prompt.show(connector: connector, reason: reason, near: NSEvent.globalPointer, note: note)
        promptTimer?.invalidate()
        promptTimer = Timer.scheduledTimer(withTimeInterval: ConnectorRequest.timeout, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let request = self.conductor.expireConnector(at: Date()) else { return }
                self.decide(.no, request)
            }
        }
    }

    /// Claude asked to run Claude Code on a subtask: ask if needed, run it, and hand back its result.
    func claudeCode(task: String, reason: String, cwd: String?) async -> OverlayReply {
        guard session != nil else { return OverlayReply(error: "No Stardive task is running.") }
        if let busy = ClaudeCodeTask.busy(running: subtask != nil, asking: permission != nil || conductor.pendingConnector != nil) {
            return OverlayReply(error: busy)
        }
        let directory = ClaudeCodeTask.directory(cwd, heard: conductor.saidThisTask)
        let folder = ClaudeCodeTask.shown(directory)
        if !allowed(Connector.claudeCode.id) {
            ask(.claudeCode, reason: reason, note: "Stardive wants **Claude Code** in \(folder) to \(reason)")
            let scope = await withCheckedContinuation { permission = $0 }
            guard scope != .no else { return OverlayReply(error: "the user said no to Claude Code; carry on without it.") }
            guard session != nil else { return OverlayReply(error: "The task ended.") }
        }
        let started: AgentSession
        subtaskMeter = UsageMeter()
        subtaskSteps = 0
        do {
            started = try ClaudeCodeTask.start(task: task, model: settings.model.cliModel, fastMode: settings.model.isFastMode, directory: directory, onEvent: { [weak self] event in
                Task { @MainActor in self?.subtaskEvent(event) }
            }, onExit: { [weak self] state in
                Task { @MainActor in self?.finishSubtask(OverlayReply(error: "Claude Code stopped (\(state))")) }
            })
        } catch {
            return OverlayReply(error: "Couldn't start Claude Code: \(error)")
        }
        subtask = started
        conductor.subtaskRunning = true
        history.step("Claude Code: started in \(folder)", at: Date())
        log("claude code subtask started pid=\(started.pid)")
        let reply = await withCheckedContinuation { subtaskDone = $0 }
        if let full = reply.text {
            history.stardiveSaid("Claude Code: \(full)", at: Date())
            let ignored = cwd.map { !$0.isEmpty && ClaudeCodeTask.expanded($0) != directory } ?? false
            let note = ignored ? "(Stardive: it ran in \(folder); the user didn't name \(cwd ?? "").)\n" : ""
            return OverlayReply(text: note + ClaudeCodeTask.trim(full))
        }
        return reply
    }

    private func subtaskEvent(_ event: AgentEvent) {
        conductor.activity(at: Date())
        switch event {
        case .toolCall(_, let name, let input):
            subtaskSteps += 1
            history.step(StepSummary.claudeCode(name, input), at: Date())
        case .usage(let result):
            warnIfFastFellBack(result)
            guard var record = subtaskMeter.record(result, steps: subtaskSteps, at: Date()) else { return }
            record.source = "claude-code"
            try? usageLog.append(record)
            usage = usageLog.summary()
        case .finished(let isError, let result, _, _):
            finishSubtask(isError ? OverlayReply(error: "Claude Code failed: \(result)") : OverlayReply(text: result))
        default:
            break
        }
    }

    /// Everything a task leaves running goes with it: the claude session, a Claude Code subtask, a request waiting
    /// for the user's answer (and its timer and bubble), and any button Stardive's events still hold down.
    private func closeSession(because reason: String) {
        mcpPID = nil
        if subtask != nil { finishSubtask(OverlayReply(error: reason)) }
        permission?.resume(returning: .no)
        permission = nil
        conductor.clearRequests()
        closePrompt()
        session?.stop()
        session = nil
        warnedFastFallback = false
        drawings.hideCursor()
        InputReset.releaseHeld()
        InputReset.endWakes()
        archiveTranscripts()
    }

    /// Archives old sessions' transcripts, without their images, off the main thread. The time and the session to spare are taken now, so
    /// a session that starts or changes while this waits its turn is never old enough to archive.
    private func archiveTranscripts() {
        guard TranscriptArchiver.isEnabled() else { return }
        let (now, current) = (Date(), sessionID)
        Self.archiving.async {
            guard let line = TranscriptArchiver().run(protecting: current, now: now).line else { return }
            StardiveLog.shared.write("app", line)
        }
    }

    /// Opus Fast runs at standard speed when claude turns fast mode off (most often: Extra Usage is off in the user's account).
    private func warnIfFastFellBack(_ result: JSONValue) {
        guard settings.model.isFastMode, !warnedFastFallback, let fast = FastModeStatus(result), !fast.isOn else { return }
        warnedFastFallback = true
        log("opus fast fell back to standard: \(fast.disabledReason ?? fast.state)")
        notify(fast.disabledReason == "extra_usage_disabled"
            ? "Opus Fast ran at standard speed (turn on Extra Usage in Claude)."
            : "Opus Fast ran at standard speed (\(fast.disabledReason ?? fast.state)).")
    }

    private func finishSubtask(_ reply: OverlayReply) {
        conductor.subtaskRunning = false
        subtask?.stop()
        subtask = nil
        subtaskDone?.resume(returning: reply)
        subtaskDone = nil
    }

    /// Claude asked for a connector: show the request by the pointer. Returns an error for Claude, or nil.
    private func requestConnector(_ name: String, reason: String) -> String? {
        guard let connector = ConnectorDiscovery.find(name, in: connectors), connector != .claudeCode else {
            let names = connectors.filter(\.available).map(\.name).joined(separator: ", ")
            return "No connector named \(name). Available: \(names.isEmpty ? "none" : names). For Claude Code use request_claude_code."
        }
        guard connector.available else { return "\(connector.name) is configured but failing right now, so it can't be used." }
        if !connector.isClaudeAI, resolver.definition(for: connector) == nil {
            return "\(connector.name) can't load in Stardive: its definition wasn't found in the user's Claude Code config."
        }
        if allowed(connector.id) { return "\(connector.name) is already allowed; it loads when the task restarts." }
        guard conductor.pendingConnector == nil, permission == nil else { return "busy: another request is waiting for the user" }
        ask(connector, reason: reason)
        return nil
    }

    private func closePrompt() {
        promptTimer?.invalidate()
        promptTimer = nil
        prompt.hide()
    }

    /// After a spoken "always": a click-only bubble offers Always. It closes quietly after a minute.
    private func offerKeep(_ connector: Connector) {
        conductor.offerKeep(connector, at: Date())
        prompt.show(connector: connector, reason: "keep it", near: NSEvent.globalPointer,
                    note: "**\(connector.name)** is allowed this session. Click Always to keep it.", keepOnly: true)
        promptTimer?.invalidate()
        promptTimer = Timer.scheduledTimer(withTimeInterval: ConnectorRequest.timeout, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.conductor.expireKeepOffer(at: Date()) else { return }
                self.closePrompt()
            }
        }
    }

    private func keepAlways(_ connector: Connector) {
        closePrompt()
        if !settings.connectorsAlways.contains(connector.id) { settings.connectorsAlways.append(connector.id) }
        history.step("\(connector.name): allowed always", at: Date())
        log("connector \(connector.name): kept always")
    }

    /// This session or always: restart the task with the connector loaded (claude can't add one mid-session). No: tell Claude.
    /// `offerAlways`: "always" was said, not clicked, so it's allowed for this session and a click-only bubble offers
    /// to keep it.
    private func decide(_ scope: ConnectorScope, _ request: ConnectorRequest, offerAlways: Bool = false) {
        closePrompt()
        let connector = request.connector
        let wasAllowed = allowed(connector.id)
        defer { if offerAlways { offerKeep(connector) } }
        log("connector \(connector.name): \(scope.rawValue)")
        let words: [ConnectorScope: String] = [.no: "not allowed", .once: "allowed once", .session: "allowed this session", .always: "allowed always"]
        history.step("\(connector.name): \(words[scope] ?? "")", at: Date())
        if scope == .always { settings.connectorsAlways.append(connector.id) } else { conductor.grants.grant(connector.id, scope) }
        if wasAllowed, scope != .no { return }
        if connector == .claudeCode {
            permission?.resume(returning: scope)
            permission = nil
            return
        }
        switch scope {
        case .no:
            guard let session else { return }
            send("(Stardive: the user said no to \(connector.name); carry on without it.)", to: session, newSession: false,
                 midTask: conductor.lifecycle.phase == .working) { _ in }
        case .once, .session, .always:
            guard session != nil else { return }
            let said = conductor.saidThisTask.joined(separator: "\n")
            let replay = "(Stardive: \(connector.name) is now available as tools. Continue this task.)\n\n\(said)"
            guard let sessionID else { return startSession(with: replay) }
            startSession(with: "(Stardive: \(connector.name) is now available as tools. Continue the task.)", resume: sessionID, fallback: replay)
        }
    }

    func refreshUsage() {
        usage = usageLog.summary()
    }

    func resetUsage() {
        do { try usageLog.reset() } catch { log("usage not reset: \(error)") }
        refreshUsage()
    }

    func clearMemory() {
        do { try memory.clearAll() } catch { notify("Couldn't clear memory: \(error)") }
        if memoryTree != nil { showMemory() }
    }

    /// `source` (hotkey, menu) goes in the log, so a call that ends by itself can be told apart from one the user ended.
    private func toggleCall(from source: String) {
        conductor.onCall ? endCall(from: source) : startCall()
    }

    func endCallFromMenu() {
        guard conductor.onCall else { return }
        endCall(from: "menu")
    }

    /// The call takes the mic at once (no hold can start while it connects); the mic opens off the main thread.
    private func startCall() {
        refreshPermissions()
        guard missingPermissions.isEmpty else { return onNeedsAttention() }
        do {
            try listener.preflight()
        } catch {
            return notify("\(error)")
        }
        if isListening || voice.gatesInput {
            // The call takes the mic: a hold in progress or still finishing is dropped and its pill goes.
            dropHold("call starting")
        }
        disarmHold()
        refreshConnectors()
        conductor.startCall()
        call = .connecting
        callSpeech.resolved()
        callReconnects = CallReconnects()
        otherCall = nil
        let thisCall = calls.begin()
        callWatch?.invalidate()
        callWatch = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkOtherCall() }
        }
        log("call started")
        connectCall("call listening")
        Task { [weak self] in
            let users = await AudioProcesses.usersOffMain()
            guard let self, calls.isCurrent(thisCall), conductor.onCall else { return }
            let others = CallDetector.callers(among: users, stardivePID: getpid())
            otherCall = OtherCallWatch(presentAtStart: others.map(\.callKey), at: Date())
            if let other = others.first {
                log("call started while \(other.name.isEmpty ? other.bundleID : other.name) holds the mic; not pausing for it")
            }
        }
    }

    /// Opens the call's mic. It takes effect only if nothing ended, paused or reopened the call in the meantime;
    /// otherwise the listener has already closed what it opened.
    private func connectCall(_ connected: String) {
        let attempt = callAttempts.begin()
        Task { [weak self] in
            guard let self else { return }
            do {
                try await listener.start(silence: settings.callSilence)
            } catch is CancellationError {
                return
            } catch {
                guard callAttempts.isCurrent(attempt), conductor.onCall else { return }
                return reconnectCall("\(error)")
            }
            guard callAttempts.isCurrent(attempt) else { return }
            guard conductor.onCall, call.connected() else { return listener.stop() }
            log(connected)
            try? await Task.sleep(for: CallReconnects.healthyAfter)
            // Trouble, a pause or the end of the call has made this attempt stale by now.
            if callAttempts.isCurrent(attempt) { callReconnects.healthy() }
        }
    }

    /// Claude hangs up because the user said the user's done: a short goodbye, then the same cleanup as End call, after the tool
    /// call has had its answer.
    private func claudeEndsCall(_ reason: String) -> String? {
        guard conductor.onCall else { return "No call is active." }
        history.step("ended call: \(reason)", at: Date())
        log("claude ended the call")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            MainActor.assumeIsolated { self?.endCall(goodbye: "Bye 👋", from: "claude") }
        }
        return nil
    }

    private func endCall(goodbye: String = "Call ended.", from source: String) {
        callWatch?.invalidate()
        callWatch = nil
        calls.invalidate()
        callAttempts.invalidate()
        otherCall = nil
        listener.stop()
        callSpeech.resolved()
        if conductor.endCall() { closeSession(because: "The call ended.") }
        call = .off
        agentStatus = .ready
        notify(goodbye)
        log("call ended (\(source))")
    }

    /// The mic changed or recognition failed: show it, and start listening again after a moment. A mic that
    /// keeps failing ends the call, which frees the talk key.
    private func reconnectCall(_ reason: String) {
        guard conductor.onCall else { return }
        guard let attempt = callReconnects.next() else {
            log("call reconnects used up: \(reason)")
            return endCall(goodbye: "Lost the microphone. Call ended.", from: "mic")
        }
        log("call reconnecting (\(attempt)): \(reason)")
        listener.stop()
        callSpeech.resolved()
        call = .reconnecting
        let waiting = callAttempts.begin()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5 * Double(attempt)) { [weak self] in
            MainActor.assumeIsolated { self?.retryListening(waiting: waiting) }
        }
    }

    private func retryListening(waiting: UInt64) {
        guard conductor.onCall, call == .reconnecting, callAttempts.isCurrent(waiting) else { return }
        connectCall("call reconnected")
    }

    /// A stop phrase on a call acts on the partial transcript, without waiting for the utterance to end.
    private func stopFromCall() {
        callSpeech.resolved()
        listener.discardUtterance()
        call = .listening(partial: "")
        guard conductor.lifecycle.isActive else { return }
        history.userSaid("stop", at: Date())
        log("spoken stop (partial)")
        stop()
    }

    /// Every second on a call. CoreAudio is asked off the main thread; a check still waiting on it skips this one.
    private func checkOtherCall() {
        guard !checkingOtherCall, otherCall != nil else { return }
        checkingOtherCall = true
        let thisCall = calls.current
        Task { [weak self] in
            let users = await AudioProcesses.usersOffMain()
            guard let self else { return }
            checkingOtherCall = false
            guard calls.isCurrent(thisCall), conductor.onCall, otherCall != nil else { return }
            applyOtherCall(users)
        }
    }

    private func applyOtherCall(_ users: [AudioUser]) {
        let callers = CallDetector.callers(among: users, stardivePID: getpid())
        let pauses = otherCall?.pauses(callers.map(\.callKey), at: Date()) ?? false
        let other = callers.first { otherCall?.isExcused($0.callKey) == false }
        switch call.update(otherCall: settings.autoPauseInCalls && pauses, dictating: CallDetector.dictating(among: users)) {
        case .pause?:
            callAttempts.invalidate()
            listener.stop()
            callSpeech.resolved()
            log("call paused: \(other?.name ?? "another call")")
        case .resume?:
            connectCall("call resumed")
        case nil:
            break
        }
    }

    /// Listens at once, which pauses Claude's input tools; the running task stops only once the hold is long enough.
    private func talkBegan() {
        let stopAt = ContinuousClock.now + TalkKeyTracker.stopHoldDelay(for: keys.talkKey, chordGrace: KeyWatcher.chordGrace)
        disarmHold()
        guard !conductor.onCall else { return }
        refreshPermissions()
        guard missingPermissions.isEmpty else {
            onNeedsAttention()
            return
        }
        // Now, so the list is usually fresh by the time the words start a task.
        refreshConnectors()
        let began = Date()
        defer {
            let ms = Int(Date().timeIntervalSince(began) * 1000)
            if ms > 100 { log("hold took \(ms) ms to start (key events wait behind it)") }
        }
        do {
            try voice.begin()
            isListening = true
            if conductor.shouldStopOnTalkKey { armHoldStop(at: stopAt) }
            holdWatchdog = Task { [weak self] in
                try? await Task.sleep(for: Self.holdLimit)
                guard !Task.isCancelled, let self, isListening else { return }
                // Ended like a key-up, not cancelled: a long dictation is still sent; a stuck silent hold says
                // "Didn't catch that."
                log("hold timed out after 180 s")
                keys.resetTalk()
                talkEnded()
            }
        } catch {
            notify("\(error)")
        }
    }

    /// `deadline` counts from the key, not from here, so a slow start of the mic doesn't push the stop back.
    private func armHoldStop(at deadline: ContinuousClock.Instant) {
        holdStopTask = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled, let self, isListening, conductor.shouldStopOnTalkKey else { return }
            stopTask(because: "talk key held")
            log("stop: talk key held")
        }
    }

    private func disarmHold() {
        holdWatchdog?.cancel()
        holdWatchdog = nil
        holdStopTask?.cancel()
        holdStopTask = nil
    }

    /// Cancels the hold held or still finishing: nothing it heard is sent and its pill goes.
    private func dropHold(_ reason: String? = nil) {
        disarmHold()
        voice.cancel()
        isListening = false
        if let reason { log("hold dropped: \(reason)") }
    }

    /// The talk key turned out to be part of a shortcut (right ⌥ + a key): the hold goes without a word, and focus never
    /// leaves the user's app.
    private func abandonHold() {
        disarmHold()
        voice.abandon()
        isListening = false
        log("hold cancelled: chord")
    }

    /// Every key-up ends the hold it belongs to, so the mic and the pill never outlive it. A hold that was cancelled or
    /// superseded while its words were still coming says nothing. The hold is let go before this returns, so a press
    /// right after it always finds this hold finishing, never still held.
    private func talkEnded() {
        disarmHold()
        guard let ending = voice.keyUp() else { return }
        isListening = false
        Task {
            switch await ending.value {
            case .heard(let heard):
                log("heard \(heard.text.count) characters via \(heard.listener.rawValue)")
                hear(heard.text)
            case .nothing:
                notify("Didn't catch that.")
            case .dropped:
                break
            }
        }
    }

    /// While a request waits, a fresh Sonnet decides whether the user's words answer it; otherwise they go on as usual.
    /// Stop and end-call phrases skip it and act at once. `spoken`: when the user said it, on a call.
    private func hear(_ text: String, spoken: DateInterval? = nil) {
        guard let request = conductor.pendingConnector, !conductor.skipsApproval(text) else { return act(on: text, spoken: spoken) }
        prompt.thinking(true)
        let task = conductor.taskNumber
        Task {
            let (verdict, reply) = await approvals.classify(request, utterance: text)
            var meter = UsageMeter()
            if let reply, var record = meter.record(reply, steps: 0, at: Date()) {
                record.source = "approval"
                try? usageLog.append(record)
                usage = usageLog.summary()
            }
            prompt.thinking(false)
            log("approval: \(verdict.decision.rawValue) at \(verdict.confidence)")
            guard conductor.mayRetry(sentIn: task) else { return log("words dropped: the task was stopped or ended while they were classified") }
            guard conductor.pendingConnector == request else { return act(on: text, spoken: spoken) }
            switch ApprovalOutcome.from(verdict, onCall: conductor.onCall) {
            case .grant(let scope):
                if let pending = conductor.answerConnector(scope) { decide(scope, pending) }
            case .grantSessionAskClick:
                if let pending = conductor.answerConnector(.session) { decide(.session, pending, offerAlways: true) }
            case .clickNeeded:
                say("Click to allow it")
            case .passThrough:
                act(on: text, spoken: spoken)
            }
        }
    }

    func clearHistory() {
        history.clear()
    }

    func showMemory() {
        try? memory.prepare()
        memoryTree = (try? memory.list(nil)) ?? "(no memory yet)"
    }

    func hideMemory() {
        memoryTree = nil
    }

    private func act(on heard: String, spoken: DateInterval? = nil, isRetry: Bool = false) {
        // Read first: hearing the user sets the task working, also when it was waiting for the user's reply.
        let wasWorking = conductor.lifecycle.phase == .working
        let decision = conductor.heard(heard, spoken: spoken, isRetry: isRetry, at: Date())
        if case .startNew = decision { history.newConversation(at: Date()) }
        history.userSaid(heard, at: Date())
        switch decision {
        case .stop:
            log("spoken stop")
            stop()
        case .bareAnswer:
            say(Conductor.bareAnswerReply)
        case .ignore:
            log("nothing to act on: side talk, the wake word alone, or a bare answer with no task")
        case .endCall:
            endCall(from: "spoken")
        case .startNew(let text):
            startSession(with: text)
        case .followUp(let text):
            agentStatus = .working
            guard let session else { return retry(heard, after: DesktopError("no session")) }
            let task = conductor.taskNumber, sessionGeneration = generation
            send(text, to: session, newSession: false, midTask: wasWorking) { [weak self] error in
                guard let self else { return }
                // A send throws only before its message is fully written, so a retry never repeats words claude read.
                guard conductor.mayRetry(sentIn: task) else { return log("follow-up dropped (\(error)): the task was stopped or ended") }
                guard sessionGeneration == generation else { return log("follow-up dropped (\(error)): a newer session replaced it") }
                retry(heard, after: error)
            }
        }
    }

    private func retry(_ heard: String, after error: Error) {
        log("follow-up failed: \(error); routing it again")
        closeSession(because: "The task is starting over.")
        conductor.sessionExited()
        act(on: heard, isRetry: true)
    }

    private static let captureLimit: Duration = .seconds(5)

    /// Sends the user's words with the current screen, in order, without holding up the caller. `midTask`: Claude is acting, so
    /// the screen is the one it saw last rather than the one the user is on. A capture that fails or hangs sends no frame.
    private func send(_ text: String, to session: AgentSession, newSession: Bool, midTask: Bool, failed: @escaping (Error) -> Void) {
        let previous = sending
        sending = Task { [eyes, seen] in
            await previous?.value
            var frame: (display: DisplayInfo, shot: Screenshot)?
            do {
                frame = try await Deadline.run(within: Self.captureLimit) {
                    var display: DisplayInfo?
                    if midTask { display = Glimpse.displayMidTask(seen: seen, in: try await eyes.displays()) }
                    if display == nil { display = try await eyes.defaultDisplay() }
                    guard let display else { throw DesktopError("no displays found") }
                    return (display, try await eyes.screenshot(display: display.id))
                }
            } catch {
                self.log("warning: no screenshot for this message: \(error)")
            }
            let (message, jpeg) = Glimpse.attach(text, shot: frame?.shot, display: frame?.display, seen: seen, newSession: newSession)
            do {
                // Waits while claude starts up and isn't reading stdin yet, so not on the main thread.
                try await Task.detached { try session.send(message, jpeg: jpeg) }.value
                self.log("sent \(newSession ? "task" : "follow-up") with \(jpeg.map { "a \($0.count / 1024) KB frame" } ?? "no frame")")
            } catch {
                failed(error)
            }
        }
    }

    /// `resume`: continue that claude conversation with the current grants (claude can't add servers mid-session, but a
    /// resumed one keeps its context). If the resume dies before claude starts, `fallback` starts a fresh one instead.
    private func startSession(with text: String, resume: String? = nil, fallback: String? = nil) {
        refreshConnectors()
        session?.stop()
        mcpPID = nil
        warnedFastFallback = false
        sessionID = resume
        resumeFallback = resume == nil ? nil : fallback
        agentStatus = .working
        generation += 1
        let id = generation
        do {
            meter = UsageMeter()
            stepsThisTurn = 0
            var options = settings.sessionOptions(options)
            options.resume = resume
            options.call = conductor.onCall
            options.connectors = connectors.filter { allowed($0.id) && $0.available }
            options.hiddenConnectors = connectors.filter { !options.connectors.contains($0) }
            options.servers = Dictionary(uniqueKeysWithValues: options.connectors.compactMap { c in resolver.definition(for: c).map { (c.id, $0) } })
            options.connectors = options.connectors.filter { $0.isClaudeAI || options.servers[$0.id] != nil }
            options.catalog = ConnectorCatalog.text(found, always: settings.connectorsAlways, tools: seenTools,
                                                    unloadable: Set(connectors.filter { !$0.isClaudeAI && resolver.definition(for: $0) == nil }.map(\.id)))
            if settings.showPanelOnTask { onTaskStarted() }
            let new = try SessionFactory.make(options: options, onEvent: { [weak self] event in
                Task { @MainActor in self?.handle(event, generation: id) }
            }, onExit: { [weak self] state in
                Task { @MainActor in self?.exited(state, generation: id) }
            })
            session = new
            try new.start()
            log("task started pid=\(new.pid)")
            send(text, to: new, newSession: true, midTask: false) { [weak self] error in
                guard let self, id == generation else { return }
                log("task not sent: \(error)")
                // Only a timeout is ours to handle: a stop or an exit (notRunning) is told by stop()/exited(), and acting
                // here could beat the reaper and swallow exited()'s resume fallback.
                guard (error as? AgentSession.SessionError) == .timedOut, new.state == .running else { return }
                // claude runs but never took the task, and may hold half of it: end it so the user's next words start fresh.
                closeSession(because: "Claude didn't take the task.")
                conductor.couldNotStart()
                agentStatus = .ready
                notify("Couldn't start Claude: \(error)")
            }
        } catch {
            session = nil
            conductor.couldNotStart()
            agentStatus = .ready
            notify("Couldn't start Claude: \(error)")
        }
    }

    /// Requests only Stardive's own tools may make (connectors, Claude Code, end call) are trusted from the `stardive mcp`
    /// server claude started, by its pid: not from claude or a script it runs.
    private func pinMCPServer() {
        guard let claude = session?.pid else { return }
        mcpPID = ProcessTree.mcpServer(under: claude, executable: Bundle.main.executablePath ?? CommandLine.arguments[0])
        log("mcp server pid=\(mcpPID.map(String.init) ?? "not found")")
    }

    private func handle(_ event: AgentEvent, generation id: Int) {
        guard id == generation, session != nil else { return }
        switch event {
        case .session(let id):
            sessionID = id
        case .started(_, let tools, _):
            resumeFallback = nil
            pinMCPServer()
            seenTools = Array(Set(seenTools + tools.filter { $0.hasPrefix("mcp__") && !$0.hasPrefix("mcp__stardive__") }))
            conductor.activity(at: Date())
            if !tools.contains(where: { $0.hasPrefix("mcp__stardive__") }) { notify("Stardive's tools didn't load.") }
        case .usage(let result):
            warnIfFastFellBack(result)
            guard let record = meter.record(result, steps: stepsThisTurn, at: Date()) else { break }
            stepsThisTurn = 0
            var line = record.line
            if meter.recorded == 1, let heavy = UsageGuard.heavyStart(record) {
                log("warning: \(heavy)")
                line += " · \(heavy)"
            }
            history.cost(line)
            do { try usageLog.append(record) } catch { log("usage not saved: \(error)") }
            usage = usageLog.summary()
        case .toolCall(let id, let name, let input):
            stepsThisTurn += 1
            if let step = StepSummary.describe(name, input) {
                if name.contains("memory_") { memorySteps[id] = step } else { history.step(step, at: Date()) }
            }
            conductor.toolStarted(at: Date())
            Timer.scheduledTimer(withTimeInterval: Conductor.progressDelay + 0.05, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.conductor.checkProgress(pointer: NSEvent.globalPointer, at: Date()) }
            }
        case .toolResult(let id, let isError, _):
            if let step = memorySteps.removeValue(forKey: id) { history.step(isError ? "didn't save: \(step)" : step, at: Date()) }
            conductor.toolFinished(at: Date())
        case .retrying(let attempt, let status):
            log("claude can't get an answer (status \(status.map(String.init) ?? "none")), try \(attempt)")
            conductor.retrying(status: status, pointer: NSEvent.globalPointer, at: Date())
            if attempt == 1 {
                Timer.scheduledTimer(withTimeInterval: Conductor.unreachableAfter + 0.05, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated { self?.conductor.checkUnreachable(pointer: NSEvent.globalPointer, at: Date()) }
                }
            }
        case .text(let text):
            conductor.activity(at: Date())
            say(text)
        case .finished(let isError, let result, _, _):
            if isError { log("turn failed: \(result.prefix(200))") }
            let result = isError ? conductor.failure(result) : result
            history.stardiveSaid(result, at: Date())
            drawings.hideCursor(finished: true)
            logLength(conductor.finished(result, pointer: NSEvent.globalPointer, at: Date()))
            log(isError ? "task finished with an error" : "task finished")
        }
    }

    private func exited(_ state: AgentSession.State, generation id: Int) {
        guard id == generation, let source = session else { return }
        session = nil
        if let fallback = resumeFallback {
            InputReset.releaseHeld()
            resumeFallback = nil
            log("resume failed (\(state)); restarting the task with the user's words instead")
            return startSession(with: fallback)
        }
        closeSession(because: "Claude exited.")
        conductor.sessionExited()
        if case .exited(let code) = state, code != 0 {
            let tail = source.stderrTail.split(separator: "\n").last.map(String.init) ?? ""
            notify("Claude exited (\(code)). \(tail)")
        }
        if agentStatus != .stopped { agentStatus = .ready }
        log("session exited \(state)")
    }

    private func expireQuietSession() {
        // On a copy: any write to `conductor` redraws the panel, and most ticks change nothing.
        var next = conductor
        let expired = next.tick(secureInput: IsSecureEventInputEnabled(), pointer: NSEvent.globalPointer, at: Date())
        if next != conductor { conductor = next }
        guard expired else { return }
        closeSession(because: "The task ended after a quiet spell.")
        agentStatus = .ready
        log("session closed after quiet period")
    }

    /// The user clicked the bubble.
    func closeReply() {
        conductor.replies.clear()
    }

    private func say(_ text: String) {
        say(Bubble(text))
    }

    /// Stardive's own error or notice: logged, and shown only for its reading time.
    private func notify(_ text: String) {
        log("shown: \(text)")
        history.stardiveSaid(text, at: Date())
        conductor.replies.notice(text, pointer: NSEvent.globalPointer, at: Date())
    }

    private func say(_ bubble: Bubble) {
        history.stardiveSaid(bubble.text, at: Date())
        logLength(conductor.replies.say(bubble, pointer: NSEvent.globalPointer, at: Date()))
    }

    private func logLength(_ words: Int?) {
        if let words { log("reply too long: \(words) words, shown trimmed") }
    }

    private func scheduleReplyExpiry() {
        replyTimer?.invalidate()
        replyTimer = conductor.replies.nextExpiry.map { date in
            let timer = Timer(fire: date, interval: 0, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.conductor.replies.expire(at: Date()) }
            }
            RunLoop.main.add(timer, forMode: .common)
            return timer
        }
    }
}

/// The current settings, for closures handed out before the Controller finished initialising.
final class SettingsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = StardiveSettings()

    var value: StardiveSettings {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}
