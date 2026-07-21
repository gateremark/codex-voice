import AppKit
import CodexVoiceCore
import Combine
import Foundation

@MainActor
final class AppModel: ObservableObject {
    enum ConnectionPhase: Equatable {
        case disconnected
        case connecting
        case ready
        case failed(String)

        var label: String {
            switch self {
            case .disconnected: return "Not connected"
            case .connecting: return "Connecting"
            case .ready: return "Codex ready"
            case .failed: return "Connection failed"
            }
        }
    }

    enum NaturalVoicePhase: Equatable {
        case apple
        case needsCredential
        case ready
        case streaming
        case fallback(String)
        case failed(String)

        var label: String {
            switch self {
            case .apple:
                return "Apple on-device voice is active."
            case .needsCredential:
                return "Add an OpenAI API key to enable natural voice."
            case .ready:
                return "OpenAI natural voice is ready."
            case .streaming:
                return "Streaming OpenAI natural voice…"
            case let .fallback(reason):
                return "Apple fallback was used: \(reason)"
            case let .failed(reason):
                return "Natural voice failed: \(reason)"
            }
        }
    }

    struct TraceRow: Identifiable, Equatable {
        let id = UUID()
        let timestamp: Date
        let spokenText: String
        let sourceMethod: String
        let sourceID: String
        let outcome: String
    }

    struct ApprovalPrompt: Identifiable, Equatable {
        let id: RPCID
        let method: String
        let title: String
        let detail: String

        var supportsSimpleDecision: Bool {
            method == "item/commandExecution/requestApproval"
                || method == "item/fileChange/requestApproval"
                || method == "execCommandApproval"
                || method == "applyPatchApproval"
        }

        func decision(accept: Bool) -> String? {
            switch method {
            case "item/commandExecution/requestApproval", "item/fileChange/requestApproval":
                return accept ? "accept" : "decline"
            case "execCommandApproval", "applyPatchApproval":
                return accept ? "approved" : "denied"
            default:
                return nil
            }
        }
    }

    @Published var connectionPhase: ConnectionPhase = .disconnected
    @Published var runtimeVersion = ""
    @Published var workspacePath: String
    @Published var prompt = ""
    @Published var correction = ""
    @Published var liveTranscript = ""
    @Published var finalResponse = ""
    @Published var statusText = "Choose a workspace, then connect."
    @Published var isListening = false
    @Published var isSpeaking = false
    @Published var isWorking = false
    @Published var activeTurnID: String?
    @Published var traceRows: [TraceRow] = []
    @Published var recentEvents: [String] = []
    @Published var pendingApproval: ApprovalPrompt?
    @Published var hotKeyStatus = "⌃⌥Space push-to-talk"
    @Published var handsFreeEnabled = false
    @Published private(set) var conversationPhase: ConversationPhase = .dormant
    @Published var isVoiceSettingsPresented = false
    @Published private(set) var speechOutputProvider: SpeechOutputProvider = .apple
    @Published private(set) var openAIVoice: OpenAIVoice = .marin
    @Published private(set) var hasOpenAIAPIKey = false
    @Published private(set) var naturalVoicePhase: NaturalVoicePhase = .apple
    @Published private(set) var isTestingVoice = false
    @Published private(set) var passiveBargeInEnabled = false
    @Published private(set) var voiceProcessingState: VoiceProcessingState = .disabled

    let audio = AudioCoordinator()

    private var client: AppServerClient?
    private var thread: ThreadHandle?
    private var eventTask: Task<Void, Never>?
    private var serverRequestTask: Task<Void, Never>?
    private var activeTurn: TurnHandle?
    private var eventReducer = EventReducer()
    private var hotKey: GlobalHotKey?
    private var prepared = false
    private var wantsPushToTalk = false
    private var isStartingListening = false
    private var lastNarrationAt = Date.distantPast
    private var conversationSession = ConversationSessionReducer()
    private var conversationTimerTask: Task<Void, Never>?
    private var conversationListeningTask: Task<Void, Never>?
    private var conversationSpeechEpoch: UInt64?
    private var activeListeningEpoch: UInt64?
    private var activeListeningPurpose: ListeningPurpose?
    private var currentCaptureHasPartial = false
    private var currentCaptureIntentHandled = false
    private var deferredNarration: VoiceTraceEntry?
    private var queuedStartTurnUtterance: String?
    private var interruptWhenTurnStarts = false
    private var interruptedTurnIDs: Set<String> = []
    private var bargeInGate: BargeInGate?
    private var bargeInNarrationEpoch: UInt64?
    private let credentialStore = KeychainCredentialStore()

    private static let speechOutputProviderDefaultsKey = "speechOutputProvider"
    private static let openAIVoiceDefaultsKey = "openAIVoice"
    private static let passiveBargeInDefaultsKey = "passiveBargeInEnabled"

    var conversationStatusLabel: String {
        guard handsFreeEnabled else { return "Push-to-talk" }
        switch conversationPhase {
        case .dormant:
            return "Hands-free sleeping"
        case .engaged:
            return "Hands-free awake"
        case let .listening(purpose):
            switch purpose {
            case .initialCommand: return "Listening for a command"
            case .correction: return "Listening for corrections"
            case .followUp: return "Listening for a follow-up"
            }
        case .coolingDown:
            return "Avoiding speaker echo"
        }
    }

    var isHandsFreeAwake: Bool {
        handsFreeEnabled && conversationPhase != .dormant
    }

    var isVoiceConfigurationLocked: Bool {
        isWorking || isListening || isSpeaking || isHandsFreeAwake
    }

    var canTestNaturalVoice: Bool {
        speechOutputProvider == .openAI
            && hasOpenAIAPIKey
            && !isVoiceConfigurationLocked
            && !isTestingVoice
    }

    var passiveBargeInStatusText: String {
        guard passiveBargeInEnabled else {
            return "Natural interruption is off; the microphone button and shortcut still interrupt immediately."
        }
        guard speechOutputProvider == .openAI, hasOpenAIAPIKey else {
            return "Natural interruption requires OpenAI natural voice; Apple fallback remains half-duplex."
        }
        switch voiceProcessingState {
        case .disabled, .preparing:
            return "Echo processing will initialize the next time Hands-free starts listening."
        case .ready:
            return "Echo-processed natural interruption is ready."
        case let .unavailable(reason):
            return "Natural interruption is unavailable on this audio route: \(reason)"
        }
    }

    init() {
        workspacePath = Self.defaultWorkspacePath()

        audio.onPartialTranscript = { [weak self] text in
            self?.handlePartialVoiceTranscript(text)
        }
        audio.onFinalTranscript = { [weak self] text in
            guard let self else { return }
            self.liveTranscript = text
            self.prompt = text
            if self.handsFreeEnabled {
                self.handleHandsFreeFinalTranscript(text)
            } else {
                self.handleFinalVoiceTranscript(text)
            }
        }
        audio.onListeningChanged = { [weak self] listening in
            self?.isListening = listening
            if listening {
                self?.statusText = "Listening…"
            }
        }
        audio.onSpeakingChanged = { [weak self] speaking in
            guard let self else { return }
            self.isSpeaking = speaking
            if !speaking {
                self.isTestingVoice = false
                if self.bargeInNarrationEpoch != nil {
                    // Normal playback ended before the passive gate committed.
                    // Tear down that special monitor; the existing cooldown
                    // will open a clean follow-up/correction listener.
                    self.resetPassiveBargeInMonitor()
                    self.audio.cancelRecognition()
                }
            }
            if !speaking,
               self.handsFreeEnabled,
               let epoch = self.conversationSpeechEpoch {
                self.conversationSpeechEpoch = nil
                self.reduceConversation(.speechFinished(epoch: epoch))
            }
        }
        audio.onError = { [weak self] error in
            guard let self else { return }
            self.statusText = error.localizedDescription
            switch error {
            case .audioConfigurationChanged, .recognitionFailed:
                if self.handsFreeEnabled,
                   case .listening = self.conversationPhase,
                   let epoch = self.activeListeningEpoch {
                    self.reduceConversation(.audioCaptureInterrupted(epoch: epoch))
                }
                return
            case .noSpeechDetected:
                if self.handsFreeEnabled,
                   case .listening = self.conversationPhase,
                   let epoch = self.activeListeningEpoch {
                    self.reduceConversation(.listeningTimedOut(epoch: epoch))
                }
                return
            default:
                break
            }
            if case let .synthesisFailed(description) = error {
                self.naturalVoicePhase = .failed(description)
                self.isTestingVoice = false
            }
        }
        audio.onSpeechOutputEvent = { [weak self] event in
            guard let self else { return }
            switch event {
            case .openAIRequested:
                self.naturalVoicePhase = .streaming
            case .openAICompleted:
                self.naturalVoicePhase = .ready
            case let .appleFallback(reason):
                self.naturalVoicePhase = .fallback(reason)
            }
        }
        audio.onVoiceProcessingStateChanged = { [weak self] state in
            self?.voiceProcessingState = state
        }

        loadSpeechOutputConfiguration()
    }

    func prepare() {
        guard !prepared else { return }
        prepared = true

        let hotKey = GlobalHotKey(
            onPress: { [weak self] in self?.handleHotKeyPress() },
            onRelease: { [weak self] in self?.handleHotKeyRelease() }
        )
        self.hotKey = hotKey
        do {
            try hotKey.register()
        } catch {
            hotKeyStatus = "Global shortcut unavailable; use the on-screen button."
        }
    }

    func chooseWorkspace() {
        let panel = NSOpenPanel()
        panel.title = "Choose the workspace Codex may edit"
        panel.message = "Codex Voice will confine coding turns to this folder."
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: workspacePath)

        guard panel.runModal() == .OK, let url = panel.url else { return }
        workspacePath = url.path
        UserDefaults.standard.set(url.path, forKey: "workspacePath")
        disconnectForWorkspaceChange()
    }

    func showVoiceSettings() {
        isVoiceSettingsPresented = true
    }

    func setSpeechOutputProvider(_ provider: SpeechOutputProvider) {
        guard !isVoiceConfigurationLocked else {
            naturalVoicePhase = .failed(
                "Finish the active voice session before changing providers."
            )
            return
        }
        speechOutputProvider = provider
        UserDefaults.standard.set(
            provider.rawValue,
            forKey: Self.speechOutputProviderDefaultsKey
        )
        applySpeechOutputConfiguration()
    }

    func setOpenAIVoice(_ voice: OpenAIVoice) {
        guard !isVoiceConfigurationLocked else {
            naturalVoicePhase = .failed(
                "Finish the active voice session before changing voices."
            )
            return
        }
        openAIVoice = voice
        UserDefaults.standard.set(
            voice.rawValue,
            forKey: Self.openAIVoiceDefaultsKey
        )
        applySpeechOutputConfiguration()
    }

    func setPassiveBargeInEnabled(_ enabled: Bool) {
        guard !isVoiceConfigurationLocked else {
            naturalVoicePhase = .failed(
                "Put Hands-free to sleep before changing natural interruption."
            )
            return
        }
        passiveBargeInEnabled = enabled
        UserDefaults.standard.set(
            enabled,
            forKey: Self.passiveBargeInDefaultsKey
        )
        resetPassiveBargeInMonitor()
        audio.configurePassiveBargeIn(enabled: enabled)
    }

    @discardableResult
    func saveOpenAIAPIKey(_ value: String) -> Bool {
        guard !isVoiceConfigurationLocked else {
            naturalVoicePhase = .failed(
                "Finish the active voice session before updating credentials."
            )
            return false
        }
        do {
            try credentialStore.saveOpenAIAPIKey(value)
            hasOpenAIAPIKey = true
            speechOutputProvider = .openAI
            UserDefaults.standard.set(
                SpeechOutputProvider.openAI.rawValue,
                forKey: Self.speechOutputProviderDefaultsKey
            )
            applySpeechOutputConfiguration()
            naturalVoicePhase = .ready
            return true
        } catch {
            naturalVoicePhase = .failed(error.localizedDescription)
            return false
        }
    }

    func forgetOpenAIAPIKey() {
        guard !isVoiceConfigurationLocked else {
            naturalVoicePhase = .failed(
                "Finish the active voice session before removing credentials."
            )
            return
        }
        do {
            try credentialStore.deleteOpenAIAPIKey()
            hasOpenAIAPIKey = false
            applySpeechOutputConfiguration()
        } catch {
            naturalVoicePhase = .failed(error.localizedDescription)
        }
    }

    func testNaturalVoice() {
        guard canTestNaturalVoice else {
            if speechOutputProvider != .openAI || !hasOpenAIAPIKey {
                naturalVoicePhase = .needsCredential
            } else {
                naturalVoicePhase = .failed(
                    "Put Hands-free to sleep and finish the active task before testing."
                )
            }
            return
        }

        isTestingVoice = true
        audio.speak(
            "Hi Mark. Natural voice is ready, and Codex remains in control of every task."
        )
    }

    private func loadSpeechOutputConfiguration() {
        if let rawProvider = UserDefaults.standard.string(
            forKey: Self.speechOutputProviderDefaultsKey
        ), let provider = SpeechOutputProvider(rawValue: rawProvider) {
            speechOutputProvider = provider
        }
        if let rawVoice = UserDefaults.standard.string(
            forKey: Self.openAIVoiceDefaultsKey
        ), let voice = OpenAIVoice(rawValue: rawVoice) {
            openAIVoice = voice
        }
        passiveBargeInEnabled = UserDefaults.standard.bool(
            forKey: Self.passiveBargeInDefaultsKey
        )
        applySpeechOutputConfiguration()
        audio.configurePassiveBargeIn(enabled: passiveBargeInEnabled)
    }

    private func applySpeechOutputConfiguration() {
        do {
            let apiKey = try credentialStore.loadOpenAIAPIKey()
            hasOpenAIAPIKey = apiKey != nil
            audio.configureSpeechOutput(
                provider: speechOutputProvider,
                apiKey: apiKey,
                voice: openAIVoice
            )

            switch speechOutputProvider {
            case .apple:
                naturalVoicePhase = .apple
            case .openAI where apiKey == nil:
                naturalVoicePhase = .needsCredential
            case .openAI:
                naturalVoicePhase = .ready
            }
        } catch {
            hasOpenAIAPIKey = false
            audio.configureSpeechOutput(
                provider: .apple,
                apiKey: nil,
                voice: openAIVoice
            )
            naturalVoicePhase = .failed(error.localizedDescription)
        }
    }

    func connect() {
        guard connectionPhase != .connecting, !isWorking else { return }
        Task {
            if client != nil {
                await resetConnection()
            }
            await connectNow()
        }
    }

    func sendCurrentPrompt() {
        send(text: prompt)
    }

    func send(text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard !isWorking else {
            statusText = "A turn is active. Use the correction field or speak a correction."
            return
        }

        isWorking = true
        if handsFreeEnabled {
            reduceConversation(.agentPhaseChanged(.working))
        }

        Task {
            do {
                try await ensureConnected()
                guard let client, let thread else { return }

                finalResponse = ""
                prompt = ""
                liveTranscript = ""
                statusText = "Sending instruction to Codex…"

                let turn = try await client.startTurn(
                    threadID: thread.id,
                    text: text,
                    configuration: TurnConfiguration(
                        cwd: workspacePath,
                        approvalPolicy: "on-request",
                        sandbox: .workspaceWrite(
                            writableRoots: [workspacePath],
                            networkAccess: false
                        )
                    )
                )
                didStartTurn(turn)

                let outcome = try await client.waitForTurnCompletion(turnID: turn.id)
                handleOutcome(outcome)
            } catch {
                isWorking = false
                activeTurn = nil
                activeTurnID = nil
                interruptWhenTurnStarts = false
                queuedStartTurnUtterance = nil
                if handsFreeEnabled {
                    reduceConversation(.agentPhaseChanged(.failed))
                }
                statusText = error.localizedDescription
            }
        }
    }

    func askCalendarToday() {
        guard !isWorking else {
            statusText = "Finish or stop the active turn before starting a Calendar request."
            return
        }
        isWorking = true
        if handsFreeEnabled {
            reduceConversation(.agentPhaseChanged(.working))
        }
        Task {
            do {
                try await ensureConnected()
                guard let client, let thread else { return }

                statusText = "Finding the existing Google Calendar connection…"
                let apps = try await client.listApps(threadID: thread.id, forceRefetch: false)
                guard let calendar = apps.first(where: {
                    $0.name.caseInsensitiveCompare("Google Calendar") == .orderedSame
                        && $0.isAccessible
                        && $0.isEnabled
                }) else {
                    throw CodexClientError.invalidState("Google Calendar is not accessible and enabled")
                }

                finalResponse = ""
                let turn = try await client.startTurn(
                    threadID: thread.id,
                    inputs: [
                        .textInput("$google-calendar What meetings do I have today? Use the connected calendar and summarize times and titles."),
                        .object([
                            "type": .string("mention"),
                            "name": .string(calendar.name),
                            "path": .string("app://\(calendar.id)")
                        ])
                    ],
                    configuration: TurnConfiguration(
                        cwd: workspacePath,
                        approvalPolicy: "on-request",
                        sandbox: .readOnly(networkAccess: false)
                    )
                )
                didStartTurn(turn)
                let outcome = try await client.waitForTurnCompletion(turnID: turn.id)
                handleOutcome(outcome)
            } catch {
                isWorking = false
                activeTurn = nil
                activeTurnID = nil
                interruptWhenTurnStarts = false
                queuedStartTurnUtterance = nil
                if handsFreeEnabled {
                    reduceConversation(.agentPhaseChanged(.failed))
                }
                statusText = error.localizedDescription
            }
        }
    }

    func steerActiveTurn() {
        let text = correction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        correction = ""
        steer(text: text)
    }

    private func steer(text: String) {
        guard let client, let activeTurn else { return }

        Task {
            do {
                try await client.steer(
                    threadID: activeTurn.threadID,
                    turnID: activeTurn.id,
                    text: text
                )
                statusText = "Correction added to the active turn."
            } catch {
                statusText = "Could not steer this turn: \(error.localizedDescription)"
            }
        }
    }

    private func handleFinalVoiceTranscript(_ text: String) {
        let normalized = text
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))

        if ["stop", "cancel", "stop codex", "hey codex stop"].contains(normalized) {
            prompt = ""
            stopActiveTask()
        } else if activeTurn != nil {
            prompt = ""
            steer(text: text)
        } else {
            send(text: text)
        }
    }

    private func handlePartialVoiceTranscript(_ text: String) {
        guard handsFreeEnabled else {
            liveTranscript = text
            return
        }

        // Initial/follow-up timeouts are no-speech timers. Once the user has
        // begun talking, AudioCoordinator's silence endpoint owns completion.
        conversationTimerTask?.cancel()
        conversationTimerTask = nil

        if let speechEpoch = bargeInNarrationEpoch,
           audio.isSpeaking,
           var gate = bargeInGate {
            let decision = gate.observe(
                transcript: text,
                speechEpoch: speechEpoch,
                at: ProcessInfo.processInfo.systemUptime
            )
            bargeInGate = gate

            switch decision {
            case .keepObserving, .ignoreEcho:
                // Passive hypotheses are quarantined until the echo gate
                // confirms human speech. They must never reach Codex.
                return

            case let .commitHumanSpeech(committedText):
                commitPassiveBargeIn(
                    transcript: text,
                    committedText: committedText,
                    speechEpoch: speechEpoch
                )
                return
            }
        }

        liveTranscript = text
        currentCaptureHasPartial = true

        guard !currentCaptureIntentHandled,
              let intent = strictVoiceIntent(in: text)
        else { return }

        currentCaptureIntentHandled = true
        prompt = ""
        reduceConversation(.userIntent(intent, turnAvailability: turnAvailability))
    }

    private func handleHandsFreeFinalTranscript(_ text: String) {
        if let speechEpoch = bargeInNarrationEpoch,
           var gate = bargeInGate {
            let exactLocalIntent = strictVoiceIntent(in: text)
            let decision = gate.finalize(
                transcript: text,
                speechEpoch: speechEpoch,
                allowingExactLocalCommand: exactLocalIntent != nil
            )
            bargeInGate = gate
            if case let .commitHumanSpeech(committedText) = decision {
                commitPassiveBargeIn(
                    transcript: text,
                    committedText: committedText,
                    speechEpoch: speechEpoch
                )
                return
            }

            // Recognition finalized before two sustained non-echo hypotheses
            // passed the gate. Exact local controls get one final-result
            // opportunity above; everything else remains quarantined.
            resetPassiveBargeInMonitor()
            currentCaptureHasPartial = false
            currentCaptureIntentHandled = false
            activeListeningEpoch = nil
            activeListeningPurpose = nil
            liveTranscript = ""
            prompt = ""
            return
        }

        let intentWasHandledFromPartial = currentCaptureIntentHandled
        currentCaptureHasPartial = false
        currentCaptureIntentHandled = false
        activeListeningEpoch = nil
        activeListeningPurpose = nil
        prompt = ""

        if !intentWasHandledFromPartial {
            let intent = strictVoiceIntent(in: text) ?? .utterance(text)
            reduceConversation(.userIntent(intent, turnAvailability: turnAvailability))
        }
        // A terminal response deferred behind this capture is now obsolete:
        // the user's newer utterance has already been routed on the same
        // thread (or as a new turn after terminal completion).
        if deferredNarration?.dialoguePhase == .finalResponse {
            deferredNarration = nil
        }
        flushDeferredNarrationAfterCapture()
    }

    private func commitPassiveBargeIn(
        transcript: String,
        committedText: String,
        speechEpoch: UInt64
    ) {
        resetPassiveBargeInMonitor()
        liveTranscript = transcript
        currentCaptureHasPartial = true
        conversationSpeechEpoch = nil
        statusText = "I heard you. Listening to the interruption…"
        reduceConversation(.bargeInCommitted(speechEpoch: speechEpoch))

        if let intent = strictVoiceIntent(in: committedText) {
            currentCaptureIntentHandled = true
            prompt = ""
            reduceConversation(
                .userIntent(intent, turnAvailability: turnAvailability)
            )
        }
    }

    private func strictVoiceIntent(in text: String) -> ConversationUserIntent? {
        let normalized = text
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))

        if ["stop", "cancel", "stop codex", "hey codex stop"].contains(normalized) {
            return .stop
        }
        if ["go to sleep", "codex go to sleep", "hey codex go to sleep"].contains(normalized) {
            return .sleep
        }
        return nil
    }

    private var turnAvailability: ConversationTurnAvailability {
        if activeTurn != nil { return .active }
        if isWorking { return .starting }
        return .idle
    }

    func stopActiveTask() {
        if handsFreeEnabled {
            reduceConversation(.userIntent(.stop, turnAvailability: turnAvailability))
            if activeTurn == nil, !isWorking {
                statusText = "Nothing is currently running."
            }
            return
        }

        audio.stopSpeaking()
        interruptActiveTurnOnce()
    }

    private func interruptActiveTurnOnce() {
        guard let client, let activeTurn else {
            statusText = "Nothing is currently running."
            return
        }
        guard interruptedTurnIDs.insert(activeTurn.id).inserted else { return }

        statusText = "Stopping after Codex confirms interruption…"
        Task {
            do {
                try await client.interrupt(
                    threadID: activeTurn.threadID,
                    turnID: activeTurn.id
                )
            } catch {
                interruptedTurnIDs.remove(activeTurn.id)
                statusText = "Stop request failed: \(error.localizedDescription)"
            }
        }
    }

    func setHandsFreeEnabled(_ enabled: Bool) {
        guard handsFreeEnabled != enabled else { return }

        if enabled {
            handsFreeEnabled = true
            wantsPushToTalk = false
            isStartingListening = false
            conversationSession = ConversationSessionReducer()
            conversationPhase = .dormant
            deferredNarration = nil
            queuedStartTurnUtterance = nil
            interruptWhenTurnStarts = false
            let currentAgentPhase: AgentPhase
            if pendingApproval != nil {
                currentAgentPhase = .awaitingApproval
            } else if isWorking {
                currentAgentPhase = .working
            } else {
                currentAgentPhase = eventReducer.state.agentPhase
            }
            reduceConversation(.agentPhaseChanged(currentAgentPhase))
            hotKeyStatus = "⌃⌥Space wakes Hands-free (no wake word yet)"
            activateHandsFree()
        } else {
            reduceConversation(.userIntent(.sleep, turnAvailability: turnAvailability))
            handsFreeEnabled = false
            deferredNarration = nil
            queuedStartTurnUtterance = nil
            interruptWhenTurnStarts = false
            hotKeyStatus = "⌃⌥Space push-to-talk"
            statusText = "Hands-free is off. Push-to-talk remains available."
        }
    }

    func toggleHandsFreeSession() {
        guard handsFreeEnabled else {
            togglePushToTalk()
            return
        }
        if conversationPhase == .dormant {
            activateHandsFree()
        } else {
            reduceConversation(.userIntent(.sleep, turnAvailability: turnAvailability))
            statusText = "Hands-free is sleeping."
        }
    }

    private func activateHandsFree() {
        guard handsFreeEnabled else { return }
        reduceConversation(.activate(requiresEchoCooldown: audio.isSpeaking))
        statusText = "Hands-free is awake. Say a command, Stop, or Go to sleep."
    }

    private func handleHotKeyPress() {
        if handsFreeEnabled {
            activateHandsFree()
        } else {
            beginPushToTalk()
        }
    }

    private func handleHotKeyRelease() {
        guard !handsFreeEnabled else { return }
        endPushToTalk()
    }

    func beginPushToTalk() {
        wantsPushToTalk = true
        guard !isStartingListening, !audio.isListening else { return }
        isStartingListening = true

        Task {
            let authorization = await audio.requestAuthorization()
            defer { isStartingListening = false }
            guard wantsPushToTalk else { return }
            guard authorization.isAuthorized else {
                statusText = "Microphone and Speech Recognition permission are required."
                return
            }
            do {
                try audio.startPushToTalk()
            } catch {
                statusText = error.localizedDescription
            }
        }
    }

    func endPushToTalk() {
        wantsPushToTalk = false
        audio.stopPushToTalk()
    }

    func togglePushToTalk() {
        if handsFreeEnabled {
            if audio.isSpeaking {
                activateHandsFree()
            } else {
                toggleHandsFreeSession()
            }
            return
        }
        if audio.isListening || wantsPushToTalk {
            endPushToTalk()
        } else {
            beginPushToTalk()
        }
    }

    private func reduceConversation(
        _ event: ConversationSessionEvent,
        narration: VoiceTraceEntry? = nil
    ) {
        guard handsFreeEnabled else { return }
        let effects = conversationSession.reduce(event)
        conversationPhase = conversationSession.state.phase
        applyConversationEffects(effects, narration: narration)
    }

    private func applyConversationEffects(
        _ effects: [ConversationSessionEffect],
        narration: VoiceTraceEntry?
    ) {
        let containsNarration = effects.contains { effect in
            if case .speakNarration = effect { return true }
            return false
        }
        let mayPreserveRecognitionForBargeIn = containsNarration
            && passiveBargeInEnabled
            && audio.canPreserveRecognitionDuringNaturalSpeech
        var preservedRecognitionForBargeIn = false

        for effect in effects {
            switch effect {
            case .cancelSessionTimer:
                conversationTimerTask?.cancel()
                conversationTimerTask = nil

            case .cancelRecognition:
                if mayPreserveRecognitionForBargeIn {
                    preservedRecognitionForBargeIn = true
                    continue
                }
                conversationListeningTask?.cancel()
                conversationListeningTask = nil
                activeListeningEpoch = nil
                activeListeningPurpose = nil
                resetPassiveBargeInMonitor()
                audio.cancelRecognition()

            case .stopSpeech:
                audio.stopSpeaking()

            case .suspendWakeMonitoring, .resumeWakeMonitoring:
                // This build has explicit toggle/hotkey activation, not a wake model.
                break

            case let .beginListening(purpose, epoch):
                beginHandsFreeListening(purpose: purpose, epoch: epoch)

            case let .adoptExistingListening(purpose, epoch):
                activeListeningEpoch = epoch
                activeListeningPurpose = purpose

            case let .scheduleListeningTimeout(purpose, epoch):
                scheduleListeningTimeout(purpose: purpose, epoch: epoch)

            case let .scheduleEchoCooldown(epoch):
                scheduleEchoCooldown(epoch: epoch)

            case let .speakNarration(epoch):
                if let narration {
                    recordAndSpeak(
                        narration,
                        epoch: epoch,
                        allowingPassiveBargeIn: preservedRecognitionForBargeIn
                    )
                }

            case .dropNarration:
                break

            case .deferNarration:
                if let narration {
                    deferNarration(narration)
                }

            case let .startTurn(text):
                send(text: text)

            case let .steerActiveTurn(text):
                steer(text: text)

            case let .queueUtteranceUntilTurnStarts(text):
                if queuedStartTurnUtterance == nil {
                    queuedStartTurnUtterance = text
                    statusText = "I heard that correction and will apply it when the turn starts."
                } else {
                    statusText = "One correction is already queued while the turn starts."
                }

            case .holdUtteranceUntilApprovalResolves:
                statusText = "Voice cannot approve requests. Use the visible Approve or Decline buttons; you can still say Stop or Go to sleep."

            case .interruptActiveTurn:
                interruptActiveTurnOnce()

            case .interruptWhenTurnStarts:
                interruptWhenTurnStarts = true
                statusText = "I will stop the task as soon as Codex returns its turn ID."
            }
        }
    }

    private func beginHandsFreeListening(
        purpose: ListeningPurpose,
        epoch: UInt64
    ) {
        conversationListeningTask?.cancel()
        activeListeningEpoch = epoch
        activeListeningPurpose = purpose
        currentCaptureHasPartial = false
        currentCaptureIntentHandled = false
        liveTranscript = ""

        conversationListeningTask = Task { [weak self] in
            guard let self else { return }
            let authorization = await self.audio.requestAuthorization()
            guard !Task.isCancelled,
                  self.handsFreeEnabled,
                  self.conversationSession.state.epoch == epoch,
                  self.conversationSession.state.phase == .listening(purpose)
            else { return }

            guard authorization.isAuthorized else {
                self.statusText = "Microphone and Speech Recognition permission are required."
                return
            }
            do {
                try self.audio.startPushToTalk()
            } catch {
                self.statusText = error.localizedDescription
            }
        }
    }

    private func scheduleListeningTimeout(
        purpose: ListeningPurpose,
        epoch: UInt64
    ) {
        guard purpose != .correction else { return }
        conversationTimerTask?.cancel()
        conversationTimerTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 60_000_000_000)
            } catch {
                return
            }
            guard let self, self.handsFreeEnabled else { return }
            self.reduceConversation(.listeningTimedOut(epoch: epoch))
        }
    }

    private func scheduleEchoCooldown(epoch: UInt64) {
        conversationTimerTask?.cancel()
        conversationTimerTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 350_000_000)
            } catch {
                return
            }
            guard let self, self.handsFreeEnabled else { return }
            self.reduceConversation(.cooldownElapsed(epoch: epoch))
            self.flushDeferredNarrationAfterCapture()
        }
    }

    private func didStartTurn(_ turn: TurnHandle) {
        activeTurn = turn
        activeTurnID = turn.id
        interruptedTurnIDs.remove(turn.id)

        if interruptWhenTurnStarts {
            interruptWhenTurnStarts = false
            queuedStartTurnUtterance = nil
            interruptActiveTurnOnce()
            return
        }

        if let queuedStartTurnUtterance {
            self.queuedStartTurnUtterance = nil
            reduceConversation(
                .userIntent(
                    .utterance(queuedStartTurnUtterance),
                    turnAvailability: .active
                )
            )
        }
    }

    func answerApproval(accept: Bool) {
        guard let approval = pendingApproval, let client else { return }
        pendingApproval = nil

        Task {
            do {
                if let decision = approval.decision(accept: accept) {
                    try await client.respondToSimpleApproval(
                        requestID: approval.id,
                        decision: decision
                    )
                } else if accept {
                    pendingApproval = approval
                    statusText = "This approval type needs a structured answer; it was not auto-approved."
                } else {
                    try await client.rejectUnsupportedServerRequest(approval.id)
                }
            } catch {
                statusText = "Approval response failed: \(error.localizedDescription)"
            }
        }
    }

    private func connectNow() async {
        connectionPhase = .connecting
        statusText = "Locating the installed Codex runtime…"

        do {
            let runtime = try CodexRuntimeLocator().locate()
            runtimeVersion = runtime.version
            guard runtime.version == CodexRuntimeLocator.pinnedVersion else {
                throw CodexClientError.invalidState(
                    "Expected \(CodexRuntimeLocator.pinnedVersion), found \(runtime.version). Regenerate the protocol schema before continuing."
                )
            }

            let client = AppServerClient(runtime: runtime)
            self.client = client
            eventReducer = EventReducer()
            startEventLoops(client: client)

            statusText = "Initializing Codex App Server…"
            _ = try await client.initialize()
            let account = try await client.readAccount()
            guard account.isAuthenticated else {
                throw CodexClientError.invalidState(
                    "Sign in to Codex or ChatGPT on this Mac, then reconnect."
                )
            }
            statusText = "Starting a workspace-scoped Codex thread…"
            thread = try await client.startThread(cwd: workspacePath)
            connectionPhase = .ready
            statusText = handsFreeEnabled
                ? "Ready. Hands-free can be woken with its button or ⌃⌥Space."
                : "Ready. Hold the microphone button or ⌃⌥Space."
        } catch {
            let failedClient = client
            client = nil
            thread = nil
            eventTask?.cancel()
            serverRequestTask?.cancel()
            eventTask = nil
            serverRequestTask = nil
            if let failedClient {
                await failedClient.stop()
            }
            connectionPhase = .failed(error.localizedDescription)
            statusText = error.localizedDescription
        }
    }

    private func ensureConnected() async throws {
        if connectionPhase == .ready, client != nil, thread != nil { return }
        await connectNow()
        guard connectionPhase == .ready else {
            throw CodexClientError.invalidState(statusText)
        }
    }

    private func startEventLoops(client: AppServerClient) {
        eventTask?.cancel()
        serverRequestTask?.cancel()

        eventTask = Task { [weak self] in
            for await event in client.events {
                guard !Task.isCancelled else { break }
                self?.handleEvent(event)
            }
        }

        serverRequestTask = Task { [weak self] in
            for await request in client.serverRequests {
                guard !Task.isCancelled else { break }
                self?.handleServerRequest(request)
            }
        }
    }

    private func handleEvent(_ event: CodexEvent) {
        recentEvents.insert(event.method, at: 0)
        if recentEvents.count > 80 {
            recentEvents.removeLast(recentEvents.count - 80)
        }

        let voiceEntries = eventReducer.reduce(event)
        if handsFreeEnabled {
            reduceConversation(.agentPhaseChanged(eventReducer.state.agentPhase))
        }

        switch event.method {
        case "turn/started":
            statusText = "Codex is working…"

        case "item/started":
            let type = event.params["item"]?["type"]?.stringValue
            if type == "commandExecution" {
                statusText = "Codex is running a command…"
            } else if type == "mcpToolCall" {
                let appName = event.params["item"]?["appContext"]?["appName"]?.stringValue
                    ?? "the connected app"
                statusText = "Codex is checking \(appName)…"
            }

        case "item/completed":
            let item = event.params["item"]
            if item?["type"]?.stringValue == "commandExecution",
               item?["status"]?.stringValue == "completed",
               item?["exitCode"]?.intValue == 0 {
                statusText = "A command completed successfully."
            } else if item?["type"]?.stringValue == "fileChange",
                      item?["status"]?.stringValue == "completed" {
                statusText = "Codex applied a file change."
            }

        case "turn/completed":
            if let status = event.params["turn"]?["status"]?.stringValue {
                statusText = "Turn \(status)."
            }

        case "serverRequest/resolved":
            if pendingApprovalMatches(event.params["requestId"]) {
                pendingApproval = nil
            }

        case "error":
            statusText = event.params["error"]?["message"]?.stringValue
                ?? "Codex reported an error."

        default:
            break
        }

        voiceEntries.forEach(speak)
    }

    private func handleServerRequest(_ request: PendingServerRequest) {
        let command = request.params["command"]?.stringValue
        let reason = request.params["reason"]?.stringValue
        let detail = [reason, command]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")

        let title: String
        switch request.method {
        case "item/commandExecution/requestApproval", "execCommandApproval":
            title = "Codex requests permission to run a command"
        case "item/fileChange/requestApproval", "applyPatchApproval":
            title = "Codex requests permission to change files"
        default:
            title = "Codex needs your input"
        }

        pendingApproval = ApprovalPrompt(
            id: request.id,
            method: request.method,
            title: title,
            detail: detail.isEmpty ? request.method : detail
        )
        if handsFreeEnabled {
            reduceConversation(.agentPhaseChanged(.awaitingApproval))
        }
    }

    private func handleOutcome(_ outcome: TurnOutcome) {
        let completedTurnID = activeTurn?.id
        isWorking = false
        activeTurn = nil
        activeTurnID = nil
        interruptWhenTurnStarts = false
        queuedStartTurnUtterance = nil
        if let completedTurnID {
            interruptedTurnIDs.remove(completedTurnID)
        }

        switch outcome.status {
        case .completed:
            let answer = outcome.finalMessage ?? "Codex completed the turn."
            finalResponse = answer
            statusText = "Codex completed the turn."

        case .interrupted:
            let answer = "I stopped the task."
            finalResponse = answer
            statusText = "Task interrupted."

        case .failed:
            let answer = outcome.errorMessage.map { "The task failed: \($0)" }
                ?? "The task failed."
            finalResponse = answer
            statusText = answer
        }
    }

    private func speak(_ entry: VoiceTraceEntry) {
        let now = Date()
        let isHighPriority = entry.dialoguePhase == .approval
            || entry.dialoguePhase == .finalResponse
        guard isHighPriority
            || (now.timeIntervalSince(lastNarrationAt) >= 1.5 && !audio.isSpeaking)
        else {
            return
        }
        lastNarrationAt = now

        guard handsFreeEnabled else {
            recordTrace(entry)
            audio.speak(entry.spokenText)
            return
        }

        let kind = narrationKind(for: entry)
        if conversationPhase == .listening(.correction),
           !currentCaptureHasPartial {
            reduceConversation(.yieldListeningForNarration(kind), narration: entry)
        } else {
            reduceConversation(.narrationRequested(kind), narration: entry)
        }
    }

    private func narrationKind(
        for entry: VoiceTraceEntry
    ) -> ConversationNarrationKind {
        switch entry.dialoguePhase {
        case .progress: return .progress
        case .approval: return .approval
        case .finalResponse: return .terminal
        case .silent: return .progress
        }
    }

    private func deferNarration(_ entry: VoiceTraceEntry) {
        if deferredNarration?.dialoguePhase == .finalResponse,
           entry.dialoguePhase != .finalResponse {
            return
        }
        deferredNarration = entry
    }

    private func flushDeferredNarrationAfterCapture() {
        guard let entry = deferredNarration else { return }
        deferredNarration = nil
        let kind = narrationKind(for: entry)

        if case .listening = conversationPhase {
            reduceConversation(.yieldListeningForNarration(kind), narration: entry)
        } else {
            reduceConversation(.narrationRequested(kind), narration: entry)
        }
    }

    private func recordAndSpeak(
        _ entry: VoiceTraceEntry,
        epoch: UInt64,
        allowingPassiveBargeIn: Bool
    ) {
        recordTrace(entry)
        // Apple recognition hypotheses are cumulative. If one utterance is
        // replacing another, preserving its request would mix old spoken echo
        // into the new gate's reference. Make that rare handoff half-duplex;
        // normal completion opens a clean listener for the new reply.
        let isReplacingActiveSpeech = audio.isSpeaking
        resetPassiveBargeInMonitor()
        let passiveMonitoringIsUseful = allowingPassiveBargeIn
            && !isReplacingActiveSpeech
            && BargeInGate.supportsPassiveMonitoring(
                spokenReference: entry.spokenText
            )
        let preservedRecognition = audio.speak(
            entry.spokenText,
            allowingPassiveBargeIn: passiveMonitoringIsUseful
        )
        if preservedRecognition {
            bargeInGate = BargeInGate(
                spokenReference: entry.spokenText,
                speechEpoch: epoch
            )
            bargeInNarrationEpoch = epoch
        } else {
            resetPassiveBargeInMonitor()
        }
        conversationSpeechEpoch = epoch
    }

    private func resetPassiveBargeInMonitor() {
        bargeInGate = nil
        bargeInNarrationEpoch = nil
    }

    private func recordTrace(_ entry: VoiceTraceEntry) {
        traceRows.insert(TraceRow(
            timestamp: entry.occurredAt,
            spokenText: entry.spokenText,
            sourceMethod: entry.sourceMethod,
            sourceID: entry.itemID ?? entry.turnID ?? entry.sourceEventID.uuidString,
            outcome: "\(entry.agentPhase.rawValue) · \(entry.dialoguePhase.rawValue)"
        ), at: 0)
        trimTrace()
    }

    private func trimTrace() {
        if traceRows.count > 80 {
            traceRows.removeLast(traceRows.count - 80)
        }
    }

    private func pendingApprovalMatches(_ value: JSONValue?) -> Bool {
        guard let pendingApproval else { return false }
        if let integer = value?.intValue {
            return pendingApproval.id == .integer(integer)
        }
        if let string = value?.stringValue {
            return pendingApproval.id == .string(string)
        }
        return false
    }

    private func disconnectForWorkspaceChange() {
        Task {
            await resetConnection()
            statusText = "Workspace changed. Connect to start a scoped thread."
        }
    }

    private func resetConnection() async {
        if handsFreeEnabled {
            reduceConversation(.userIntent(.sleep, turnAvailability: turnAvailability))
        }
        eventTask?.cancel()
        serverRequestTask?.cancel()
        eventTask = nil
        serverRequestTask = nil
        let oldClient = client
        client = nil
        thread = nil
        activeTurn = nil
        activeTurnID = nil
        eventReducer = EventReducer()
        pendingApproval = nil
        connectionPhase = .disconnected
        if let oldClient {
            await oldClient.stop()
        }
    }

    private static func defaultWorkspacePath() -> String {
        let fileManager = FileManager.default
        if let saved = UserDefaults.standard.string(forKey: "workspacePath"),
           fileManager.fileExists(atPath: saved) {
            return saved
        }

        if let explicit = ProcessInfo.processInfo.environment["CODEXVOICE_WORKSPACE"],
           fileManager.fileExists(atPath: explicit) {
            return explicit
        }

        let currentDirectory = fileManager.currentDirectoryPath
        if fileManager.fileExists(atPath: currentDirectory + "/Package.swift") {
            return currentDirectory
        }

        let projectDirectory = Bundle.main.bundleURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .path
        if Bundle.main.bundleURL.pathExtension == "app",
           fileManager.fileExists(atPath: projectDirectory + "/Package.swift") {
            return projectDirectory
        }

        return fileManager.homeDirectoryForCurrentUser.path
    }
}
