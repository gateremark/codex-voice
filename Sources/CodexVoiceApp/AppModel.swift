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

    enum ConversationContinuity: Equatable {
        case unavailable
        case new
        case resumed

        var label: String {
            switch self {
            case .unavailable: return "Not connected"
            case .new: return "New conversation"
            case .resumed: return "Resumed conversation"
            }
        }
    }

    enum ActivityTone: Equatable {
        case neutral
        case success
        case warning
        case failure
    }

    struct WorkActivity: Equatable {
        let title: String
        let detail: String
        let workingDirectory: String
        let tone: ActivityTone
        let occurredAt: Date
    }

    struct WorkMilestone: Identifiable, Equatable {
        let id = UUID()
        let title: String
        let tone: ActivityTone
        let occurredAt: Date
    }

    struct ConversationMessage: Identifiable, Equatable {
        enum Role: Equatable {
            case user
            case codex
        }

        let id = UUID()
        let role: Role
        let text: String
        let occurredAt: Date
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
    @Published private(set) var isWakePhraseMonitoring = false
    @Published private(set) var conversationPhase: ConversationPhase = .dormant
    @Published var isVoiceSettingsPresented = false
    @Published private(set) var speechOutputProvider: SpeechOutputProvider = .apple
    @Published private(set) var openAIVoice: OpenAIVoice = .marin
    @Published private(set) var hasOpenAIAPIKey = false
    @Published private(set) var naturalVoicePhase: NaturalVoicePhase = .apple
    @Published private(set) var isTestingVoice = false
    @Published private(set) var passiveBargeInEnabled = false
    @Published private(set) var voiceProcessingState: VoiceProcessingState = .disabled
    @Published private(set) var workingAmbienceEnabled = false
    @Published private(set) var workingAmbienceGain = WorkingAudioPolicy.defaultGain
    @Published private(set) var currentThreadID: String?
    @Published private(set) var currentSessionID: String?
    @Published private(set) var conversationContinuity: ConversationContinuity = .unavailable
    @Published private(set) var isConversationTransitioning = false
    @Published private(set) var turnsThisLaunch = 0
    @Published private(set) var turnStartedAt: Date?
    @Published private(set) var effectiveWorkingPath: String
    @Published private(set) var workActivity: WorkActivity?
    @Published private(set) var workMilestones: [WorkMilestone] = []
    @Published private(set) var conversationMessages: [ConversationMessage] = []
    @Published private(set) var lastCommandFailure: String?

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
    private var commandCaptureRecoveryTask: Task<Void, Never>?
    private var commandCaptureFailureCount = 0
    private var wakeMonitorStartTask: Task<Void, Never>?
    private var wakeMonitorRestartTask: Task<Void, Never>?
    private var wakeMonitorRenewalTask: Task<Void, Never>?
    private var wakeMonitorFailureCount = 0
    private var wakeAcknowledgementPending = false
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
    private static let handsFreeEnabledDefaultsKey = "handsFreeEnabled"
    private static let workingAmbienceEnabledDefaultsKey = "workingAmbienceEnabled"
    private static let workingAmbienceGainDefaultsKey = "workingAmbienceGain"
    private static let workspaceThreadRegistryDefaultsKey = "workspaceThreadRegistry.v1"

    var conversationStatusLabel: String {
        guard handsFreeEnabled else { return "Push-to-talk" }
        switch conversationPhase {
        case .dormant:
            return isWakePhraseMonitoring ? "Waiting for “Hey Codex”" : "Wake phrase preparing"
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

    var shortThreadID: String {
        guard let currentThreadID else { return "—" }
        return String(currentThreadID.suffix(8))
    }

    var shortTurnID: String {
        guard let activeTurnID else { return "—" }
        return String(activeTurnID.suffix(8))
    }

    var workspaceDisplayName: String {
        URL(fileURLWithPath: workspacePath).lastPathComponent
    }

    var effectiveWorkingDisplayName: String {
        URL(fileURLWithPath: effectiveWorkingPath).lastPathComponent
    }

    var canAdoptEffectiveWorkingDirectory: Bool {
        !isWorking
            && !isConversationTransitioning
            && effectiveWorkingPath != workspacePath
            && Self.isDirectory(effectiveWorkingPath)
            && Self.isPath(effectiveWorkingPath, inside: workspacePath)
    }

    init() {
        let initialWorkspacePath = Self.defaultWorkspacePath()
        workspacePath = initialWorkspacePath
        effectiveWorkingPath = initialWorkspacePath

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
        audio.onWakePhraseResult = { [weak self] match in
            self?.handleWakePhraseResult(match)
        }
        audio.onWakeMonitoringChanged = { [weak self] monitoring in
            guard let self else { return }
            self.isWakePhraseMonitoring = monitoring
            if monitoring {
                self.statusText = "Wake phrase armed. Say “Hey Codex” followed by a command."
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
            if !speaking, self.wakeAcknowledgementPending {
                self.wakeAcknowledgementPending = false
                // Natural-voice playback and command recognition share the
                // same AVAudioEngine. Give the output graph a brief, explicit
                // cooldown before installing the microphone tap; otherwise
                // some routes publish a configuration change immediately
                // after "I'm listening" and tear down the new capture.
                self.activateHandsFree(requiresEchoCooldown: true)
                return
            }
            if !speaking, self.handsFreeEnabled {
                self.resumeWakePhraseMonitoring()
            }
        }
        audio.onError = { [weak self] error in
            guard let self else { return }
            if self.handsFreeEnabled,
               !self.audio.isListening,
               self.canPhysicallyMonitorWakePhrase,
               Self.isRecoverableWakeMonitorError(error) {
                self.statusText = "Wake phrase listener is restarting…"
                self.scheduleWakePhraseRecovery()
                return
            }
            self.statusText = error.localizedDescription
            switch error {
            case .audioConfigurationChanged, .recognitionFailed:
                if self.handsFreeEnabled,
                   case .listening = self.conversationPhase,
                   let epoch = self.activeListeningEpoch {
                    self.scheduleCommandCaptureRecovery(epoch: epoch)
                }
                return
            case .noSpeechDetected:
                if self.handsFreeEnabled,
                   case .listening = self.conversationPhase,
                   let epoch = self.activeListeningEpoch {
                    // An empty Apple Speech final is a capture-level event,
                    // not proof that the user's full command window expired.
                    // The actual 60-second timer is the only source of the
                    // listeningTimedOut event.
                    self.scheduleCommandCaptureRecovery(epoch: epoch)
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
        loadWorkingAmbienceConfiguration()
        loadHandsFreeConfiguration()
        resetActivityForWorkspace()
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

        if handsFreeEnabled {
            hotKeyStatus = "Say “Hey Codex” or press ⌃⌥Space"
            resumeWakePhraseMonitoring()
        }
    }

    func chooseWorkspace() {
        guard !isWorking, !isConversationTransitioning else {
            statusText = "Stop or finish the active task before changing the sandbox root."
            return
        }
        let panel = NSOpenPanel()
        panel.title = "Choose the workspace Codex may edit"
        panel.message = "Codex Voice will confine coding turns to this folder."
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: workspacePath)

        guard panel.runModal() == .OK, let url = panel.url else { return }
        selectWorkspace(url.path)
    }

    func revealWorkspaceInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([
            URL(fileURLWithPath: workspacePath)
        ])
    }

    func revealEffectiveWorkingDirectoryInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([
            URL(fileURLWithPath: effectiveWorkingPath)
        ])
    }

    func adoptEffectiveWorkingDirectoryAsWorkspace() {
        guard canAdoptEffectiveWorkingDirectory else { return }
        selectWorkspace(effectiveWorkingPath)
    }

    func startNewConversation() {
        guard !isWorking,
              !isConversationTransitioning,
              connectionPhase != .connecting
        else {
            statusText = "Finish the active task before starting a new conversation."
            return
        }

        // Publish the transition before yielding to the task so a rapid
        // Reconnect/New conversation click cannot stop `thread/start` midway.
        isConversationTransitioning = true
        Task {
            defer { isConversationTransitioning = false }
            do {
                if connectionPhase != .ready || client == nil {
                    // Preserve the existing mapping until a replacement has
                    // actually been created. A launch/authentication failure
                    // must never orphan a resumable conversation.
                    await connectNow(startFreshConversation: true)
                    if connectionPhase == .ready {
                        clearConversationPresentation()
                        statusText = "New conversation ready in \(workspaceDisplayName)."
                    }
                    return
                }

                guard let client else { return }
                statusText = "Starting a new conversation in \(workspaceDisplayName)…"
                let newThread = try await client.startThread(cwd: workspacePath)
                setCurrentThread(newThread, continuity: .new, persist: true)
                clearConversationPresentation()
                statusText = "New conversation ready in \(workspaceDisplayName)."
            } catch {
                statusText = "The new conversation could not be created. Your previous conversation is still saved."
            }
        }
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

    func setWorkingAmbienceEnabled(_ enabled: Bool) {
        workingAmbienceEnabled = enabled
        UserDefaults.standard.set(
            enabled,
            forKey: Self.workingAmbienceEnabledDefaultsKey
        )
        audio.configureWorkingAmbience(
            enabled: enabled,
            gain: workingAmbienceGain
        )
    }

    func setWorkingAmbienceGain(_ gain: Double) {
        let gain = WorkingAudioPolicy.clampedGain(gain)
        workingAmbienceGain = gain
        UserDefaults.standard.set(
            gain,
            forKey: Self.workingAmbienceGainDefaultsKey
        )
        audio.configureWorkingAmbience(
            enabled: workingAmbienceEnabled,
            gain: gain
        )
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

    private func loadHandsFreeConfiguration() {
        handsFreeEnabled = UserDefaults.standard.bool(
            forKey: Self.handsFreeEnabledDefaultsKey
        )
        guard handsFreeEnabled else { return }

        conversationSession = ConversationSessionReducer()
        conversationPhase = .dormant
        hotKeyStatus = "Say “Hey Codex” or press ⌃⌥Space"
    }

    private func loadWorkingAmbienceConfiguration() {
        workingAmbienceEnabled = UserDefaults.standard.bool(
            forKey: Self.workingAmbienceEnabledDefaultsKey
        )
        if UserDefaults.standard.object(
            forKey: Self.workingAmbienceGainDefaultsKey
        ) != nil {
            workingAmbienceGain = WorkingAudioPolicy.clampedGain(
                UserDefaults.standard.double(
                    forKey: Self.workingAmbienceGainDefaultsKey
                )
            )
        }
        audio.configureWorkingAmbience(
            enabled: workingAmbienceEnabled,
            gain: workingAmbienceGain
        )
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
        guard connectionPhase != .connecting,
              !isWorking,
              !isConversationTransitioning
        else { return }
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
        guard !isConversationTransitioning else {
            statusText = "Wait for the conversation change to finish, then try again."
            return
        }
        guard !isWorking else {
            statusText = "A turn is active. Use the correction field or speak a correction."
            return
        }

        isWorking = true
        beginLocalTurn(userText: text)
        if handsFreeEnabled {
            reduceConversation(.agentPhaseChanged(.working))
        }

        Task {
            var turnWasStarted = false
            do {
                try await ensureConnected()
                guard let client, let thread else { return }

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
                turnWasStarted = true
                didStartTurn(turn)

                let outcome = try await client.waitForTurnCompletion(turnID: turn.id)
                handleOutcome(outcome)
            } catch {
                await handleTurnTransportFailure(
                    turnWasStarted: turnWasStarted,
                    requestName: "request"
                )
            }
        }
    }

    func askCalendarToday() {
        guard !isConversationTransitioning else {
            statusText = "Wait for the conversation change to finish, then try again."
            return
        }
        guard !isWorking else {
            statusText = "Finish or stop the active turn before starting a Calendar request."
            return
        }
        isWorking = true
        let calendarPrompt = "What meetings do I have today?"
        beginLocalTurn(userText: calendarPrompt)
        if handsFreeEnabled {
            reduceConversation(.agentPhaseChanged(.working))
        }
        Task {
            var turnWasStarted = false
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
                turnWasStarted = true
                didStartTurn(turn)
                let outcome = try await client.waitForTurnCompletion(turnID: turn.id)
                handleOutcome(outcome)
            } catch {
                await handleTurnTransportFailure(
                    turnWasStarted: turnWasStarted,
                    requestName: "Calendar request"
                )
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
                statusText = "The correction could not be delivered. The active turn is unchanged."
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
        commandCaptureRecoveryTask?.cancel()
        commandCaptureRecoveryTask = nil
        commandCaptureFailureCount = 0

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

        var routedText = text
        if let wakeMatch = WakePhraseMatcher.match(text) {
            guard let command = wakeMatch.command, !command.isEmpty else {
                currentCaptureHasPartial = false
                currentCaptureIntentHandled = false
                prompt = ""
                acknowledgeWakePhrase()
                return
            }
            routedText = command
            liveTranscript = command
        }

        let intentWasHandledFromPartial = currentCaptureIntentHandled
        currentCaptureHasPartial = false
        currentCaptureIntentHandled = false
        activeListeningEpoch = nil
        activeListeningPurpose = nil
        prompt = ""

        if !intentWasHandledFromPartial {
            let intent = strictVoiceIntent(in: routedText) ?? .utterance(routedText)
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
        audio.workingLocalStop()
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
                statusText = "Codex did not accept the Stop request. Try Stop again or reconnect."
            }
        }
    }

    func setHandsFreeEnabled(_ enabled: Bool) {
        guard handsFreeEnabled != enabled else { return }

        if enabled {
            handsFreeEnabled = true
            UserDefaults.standard.set(true, forKey: Self.handsFreeEnabledDefaultsKey)
            wakeMonitorFailureCount = 0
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
            hotKeyStatus = "Say “Hey Codex” or press ⌃⌥Space"
            resumeWakePhraseMonitoring()
        } else {
            wakeAcknowledgementPending = false
            reduceConversation(.userIntent(.sleep, turnAvailability: turnAvailability))
            handsFreeEnabled = false
            UserDefaults.standard.set(false, forKey: Self.handsFreeEnabledDefaultsKey)
            suspendWakePhraseMonitoring()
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

    private func activateHandsFree(requiresEchoCooldown: Bool = false) {
        guard handsFreeEnabled else { return }
        wakeAcknowledgementPending = false
        commandCaptureRecoveryTask?.cancel()
        commandCaptureRecoveryTask = nil
        commandCaptureFailureCount = 0
        suspendWakePhraseMonitoring()
        reduceConversation(.activate(
            requiresEchoCooldown: requiresEchoCooldown || audio.isSpeaking
        ))
        statusText = "Hands-free is awake. Say a command, Stop, or Go to sleep."
    }

    private func acknowledgeWakePhrase() {
        guard handsFreeEnabled else { return }
        suspendWakePhraseMonitoring()
        conversationTimerTask?.cancel()
        conversationTimerTask = nil
        wakeAcknowledgementPending = true
        statusText = "Wake phrase heard. I’m listening…"
        audio.speak("I’m listening.")
    }

    private var canPhysicallyMonitorWakePhrase: Bool {
        prepared
            && handsFreeEnabled
            && conversationPhase == .dormant
            && !isSpeaking
            && !audio.isListening
    }

    private func resumeWakePhraseMonitoring() {
        guard canPhysicallyMonitorWakePhrase,
              !audio.isWakeMonitoring,
              wakeMonitorStartTask == nil,
              wakeMonitorRestartTask == nil
        else { return }

        wakeMonitorStartTask = Task { [weak self] in
            guard let self else { return }
            defer { self.wakeMonitorStartTask = nil }

            let authorization = await self.audio.requestAuthorization()
            guard !Task.isCancelled, self.canPhysicallyMonitorWakePhrase else { return }
            guard authorization.isAuthorized else {
                self.statusText = "Enable Microphone and Speech Recognition once to use “Hey Codex.”"
                return
            }

            do {
                try self.audio.startWakePhraseMonitoring()
                self.scheduleWakePhraseRenewal()
            } catch {
                self.statusText = "“Hey Codex” is unavailable: \(error.localizedDescription)"
                self.scheduleWakePhraseRecovery()
            }
        }
    }

    private func suspendWakePhraseMonitoring() {
        wakeMonitorStartTask?.cancel()
        wakeMonitorRestartTask?.cancel()
        wakeMonitorRenewalTask?.cancel()
        wakeMonitorStartTask = nil
        wakeMonitorRestartTask = nil
        wakeMonitorRenewalTask = nil
        if audio.isWakeMonitoring {
            audio.cancelRecognition()
        }
    }

    private func scheduleWakePhraseRestart(
        after nanoseconds: UInt64 = 350_000_000
    ) {
        guard handsFreeEnabled, wakeMonitorRestartTask == nil else { return }
        wakeMonitorRenewalTask?.cancel()
        wakeMonitorRenewalTask = nil
        wakeMonitorRestartTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: nanoseconds)
            } catch {
                return
            }
            guard let self else { return }
            self.wakeMonitorRestartTask = nil
            self.resumeWakePhraseMonitoring()
        }
    }

    private func scheduleWakePhraseRecovery() {
        wakeMonitorFailureCount = min(wakeMonitorFailureCount + 1, 5)
        let delaySeconds = min(8, 1 << (wakeMonitorFailureCount - 1))
        scheduleWakePhraseRestart(
            after: UInt64(delaySeconds) * 1_000_000_000
        )
    }

    private func scheduleWakePhraseRenewal() {
        wakeMonitorRenewalTask?.cancel()
        wakeMonitorRenewalTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 50_000_000_000)
            } catch {
                return
            }
            guard let self,
                  self.canPhysicallyMonitorWakePhrase,
                  self.audio.isWakeMonitoring
            else { return }

            self.wakeMonitorFailureCount = 0
            self.audio.cancelRecognition()
            self.scheduleWakePhraseRestart()
        }
    }

    private func handleWakePhraseResult(_ match: WakePhraseMatch?) {
        wakeMonitorRenewalTask?.cancel()
        wakeMonitorRenewalTask = nil
        guard handsFreeEnabled else { return }

        guard let match else {
            // Ambient speech is intentionally quarantined: it never reaches
            // the prompt, trace, conversation, or Codex transport.
            wakeMonitorFailureCount = 0
            scheduleWakePhraseRestart()
            return
        }

        wakeMonitorFailureCount = 0
        NSSound(named: NSSound.Name("Tink"))?.play()
        let command = match.command?.trimmingCharacters(in: .whitespacesAndNewlines)
        liveTranscript = command ?? ""
        prompt = ""

        guard let command, !command.isEmpty else {
            acknowledgeWakePhrase()
            return
        }

        activateHandsFree()
        let intent = strictVoiceIntent(in: command) ?? .utterance(command)
        reduceConversation(.userIntent(intent, turnAvailability: turnAvailability))
    }

    private static func isRecoverableWakeMonitorError(
        _ error: SpeechLayerError
    ) -> Bool {
        switch error {
        case .audioConfigurationChanged, .recognitionFailed, .noSpeechDetected:
            return true
        default:
            return false
        }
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
                commandCaptureRecoveryTask?.cancel()
                commandCaptureRecoveryTask = nil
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

            case .suspendWakeMonitoring:
                suspendWakePhraseMonitoring()

            case .resumeWakeMonitoring:
                resumeWakePhraseMonitoring()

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
                audio.workingLocalStop()
                interruptActiveTurnOnce()

            case .interruptWhenTurnStarts:
                audio.workingLocalStop()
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
                try self.audio.startPushToTalk(
                    enableVoiceProcessing: purpose == .correction
                )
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

    private func scheduleCommandCaptureRecovery(epoch: UInt64) {
        commandCaptureRecoveryTask?.cancel()
        commandCaptureFailureCount = min(commandCaptureFailureCount + 1, 5)
        let delayMilliseconds = min(
            2_000,
            250 * (1 << (commandCaptureFailureCount - 1))
        )

        commandCaptureRecoveryTask = Task { [weak self] in
            do {
                try await Task.sleep(
                    nanoseconds: UInt64(delayMilliseconds) * 1_000_000
                )
            } catch {
                return
            }
            guard let self,
                  self.handsFreeEnabled,
                  self.conversationSession.state.epoch == epoch,
                  case .listening = self.conversationSession.state.phase
            else { return }

            self.commandCaptureRecoveryTask = nil
            self.statusText = "Restoring command listening…"
            self.reduceConversation(.audioCaptureInterrupted(epoch: epoch))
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
        turnsThisLaunch += 1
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

    private func beginLocalTurn(userText: String) {
        finalResponse = ""
        turnStartedAt = nil
        effectiveWorkingPath = workspacePath
        lastCommandFailure = nil
        workMilestones = []
        workActivity = WorkActivity(
            title: "Sending your request to Codex",
            detail: "Waiting for App Server to confirm the turn.",
            workingDirectory: workspacePath,
            tone: .neutral,
            occurredAt: Date()
        )
        appendConversationMessage(role: .user, text: userText)
    }

    func answerApproval(accept: Bool) {
        guard let approval = pendingApproval, let client else { return }
        pendingApproval = nil
        audio.workingApprovalChanged(false)

        Task {
            do {
                if let decision = approval.decision(accept: accept) {
                    try await client.respondToSimpleApproval(
                        requestID: approval.id,
                        decision: decision
                    )
                } else if accept {
                    pendingApproval = approval
                    audio.workingApprovalChanged(true)
                    statusText = "This approval type needs a structured answer; it was not auto-approved."
                } else {
                    try await client.rejectUnsupportedServerRequest(approval.id)
                }
            } catch {
                pendingApproval = approval
                audio.workingApprovalChanged(true)
                statusText = "The approval response was not delivered. The request remains pending."
            }
        }
    }

    private func connectNow(startFreshConversation: Bool = false) async {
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
            let savedThreadID = loadThreadRegistry().threadID(for: workspacePath)
            if startFreshConversation {
                statusText = "Starting a new workspace-scoped Codex conversation…"
                let newThread = try await client.startThread(cwd: workspacePath)
                setCurrentThread(newThread, continuity: .new, persist: true)
            } else if let savedThreadID {
                statusText = "Resuming this workspace’s Codex conversation…"
                // A resume failure may be a transient process or transport
                // failure. Keep the saved ID intact; only the user's explicit
                // New conversation action is allowed to replace it.
                let resumedThread = try await client.resumeThread(id: savedThreadID)
                setCurrentThread(resumedThread, continuity: .resumed, persist: true)
            } else {
                statusText = "Starting a workspace-scoped Codex conversation…"
                let newThread = try await client.startThread(cwd: workspacePath)
                setCurrentThread(newThread, continuity: .new, persist: true)
            }
            connectionPhase = .ready
            statusText = "Ready. \(conversationContinuity.label) in \(workspaceDisplayName)."
        } catch {
            let failedClient = client
            client = nil
            thread = nil
            currentThreadID = nil
            currentSessionID = nil
            conversationContinuity = .unavailable
            eventTask?.cancel()
            serverRequestTask?.cancel()
            eventTask = nil
            serverRequestTask = nil
            if let failedClient {
                await failedClient.stop()
            }
            let safeMessage: String
            if loadThreadRegistry().threadID(for: workspacePath) != nil,
               !startFreshConversation {
                safeMessage = "The saved conversation could not be resumed. It is still preserved; reconnect or choose New conversation."
            } else {
                safeMessage = "Codex could not connect. Check the installed runtime and account, then reconnect."
            }
            connectionPhase = .failed(safeMessage)
            statusText = safeMessage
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
            turnStartedAt = event.receivedAt
            if let turnID = event.turnID
                ?? event.params["turn"]?["id"]?.stringValue
                ?? activeTurnID {
                audio.workingTurnStarted(id: turnID)
                if interruptedTurnIDs.contains(turnID) || interruptWhenTurnStarts {
                    audio.workingLocalStop()
                }
            }
            workActivity = WorkActivity(
                title: "Codex is planning and working",
                detail: "Turn \(String((event.turnID ?? activeTurnID ?? "").suffix(8))) is active.",
                workingDirectory: workspacePath,
                tone: .neutral,
                occurredAt: event.receivedAt
            )

        case "item/started":
            if let item = event.params["item"],
               let snapshot = SafeActivityParser.parse(item: item) {
                applyActivitySnapshot(snapshot, occurredAt: event.receivedAt)
            }

        case "item/completed":
            if let item = event.params["item"],
               let snapshot = SafeActivityParser.parse(item: item) {
                applyActivitySnapshot(snapshot, occurredAt: event.receivedAt)
            }

        case "turn/completed":
            if let turnID = event.turnID
                ?? event.params["turn"]?["id"]?.stringValue
                ?? activeTurnID {
                audio.workingTurnCompleted(id: turnID)
            }
            if let status = event.params["turn"]?["status"]?.stringValue {
                statusText = "Turn \(status)."
            }

        case "serverRequest/resolved":
            if pendingApprovalMatches(event.params["requestId"]) {
                pendingApproval = nil
                audio.workingApprovalChanged(false)
            }

        case "error":
            // Raw App Server errors can contain command output, paths, or
            // credentials. The visible status surface stays deliberately
            // generic; the redacted trace remains the diagnostic path.
            statusText = "Codex reported an error while processing this turn."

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
        audio.workingApprovalChanged(true)
        workActivity = WorkActivity(
            title: "Your approval is required",
            detail: title,
            workingDirectory: effectiveWorkingPath,
            tone: .warning,
            occurredAt: request.receivedAt
        )
        if handsFreeEnabled {
            reduceConversation(.agentPhaseChanged(.awaitingApproval))
        }
    }

    private func applyActivitySnapshot(
        _ snapshot: SafeActivitySnapshot,
        occurredAt: Date
    ) {
        updateEffectiveWorkingPath(snapshot.cwd)

        let detail: String
        let tone: ActivityTone
        switch snapshot.lifecycle {
        case .inProgress:
            detail = activityProgressDetail(for: snapshot)
            tone = .neutral
            statusText = snapshot.title

        case .succeeded:
            detail = activitySuccessDetail(for: snapshot)
            tone = .success
            statusText = detail
            recordMilestone(detail, tone: .success)

        case .failed:
            let suffix = snapshot.exitCode.map { " (exit \($0))" } ?? ""
            detail = "\(snapshot.title) failed\(suffix)."
            tone = .failure
            statusText = detail
            lastCommandFailure = detail
            recordMilestone(detail, tone: .failure)

        case .declined:
            detail = "\(snapshot.title) was declined."
            tone = .warning
            statusText = detail
            recordMilestone(detail, tone: .warning)

        case .unknown:
            detail = "Codex reported activity without a terminal result yet."
            tone = .neutral
        }

        workActivity = WorkActivity(
            title: snapshot.title,
            detail: detail,
            workingDirectory: effectiveWorkingPath,
            tone: tone,
            occurredAt: occurredAt
        )
    }

    private func activityProgressDetail(for snapshot: SafeActivitySnapshot) -> String {
        switch snapshot.kind {
        case .command: return "A verified command is running."
        case .fileChange: return "Codex is preparing file changes."
        case .connector: return "A connected app is being used."
        }
    }

    private func activitySuccessDetail(for snapshot: SafeActivitySnapshot) -> String {
        switch snapshot.kind {
        case .command:
            return "\(snapshot.title) succeeded."
        case .fileChange:
            if let count = snapshot.affectedFileCount {
                return "Codex changed \(count) file\(count == 1 ? "" : "s")."
            }
            return "Codex applied file changes."
        case .connector:
            return "\(snapshot.title) completed."
        }
    }

    private func handleOutcome(_ outcome: TurnOutcome) {
        let completedTurnID = activeTurn?.id
        pendingApproval = nil
        audio.workingApprovalChanged(false)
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
            appendConversationMessage(role: .codex, text: answer)
            let detail = lastCommandFailure.map {
                "The turn completed after an earlier command result: \($0) See the final response for the resolution."
            } ?? "App Server reported a completed turn."
            recordTerminalActivity(
                title: "Turn completed",
                detail: detail,
                tone: .success
            )

        case .interrupted:
            let answer = "I stopped the task."
            finalResponse = answer
            statusText = "Task interrupted."
            appendConversationMessage(role: .codex, text: answer)
            recordTerminalActivity(
                title: "Task interrupted",
                detail: "App Server confirmed that the active turn stopped.",
                tone: .warning
            )

        case .failed:
            // Terminal error payloads are not safe to echo into speech or the
            // activity card because they may contain raw tool output.
            let answer = "The task failed. Review the safe activity milestones or retry the request."
            finalResponse = answer
            statusText = answer
            appendConversationMessage(role: .codex, text: answer)
            recordTerminalActivity(
                title: "Turn failed",
                detail: answer,
                tone: .failure
            )
        }
        turnStartedAt = nil
    }

    private func handleTurnTransportFailure(
        turnWasStarted: Bool,
        requestName: String
    ) async {
        if turnWasStarted {
            // We no longer have an authoritative terminal event. Tear down
            // the transport so the optional audio cannot imply continued
            // work, while preserving every verified activity milestone.
            await resetConnection()
            statusText = "The Codex connection ended during the active turn. Reconnect to continue."
            recordTerminalActivity(
                title: "Connection lost during the turn",
                detail: "App Server did not report a terminal status. Earlier verified milestones remain visible.",
                tone: .failure
            )
        } else {
            let connectionMessage: String?
            if case let .failed(message) = connectionPhase {
                connectionMessage = message
            } else {
                connectionMessage = nil
            }
            statusText = connectionMessage
                ?? "The \(requestName) could not start. Check the Codex connection and try again."
            recordTerminalActivity(
                title: "The \(requestName) could not start",
                detail: "No command, file change, or connector result is claimed from this failed dispatch.",
                tone: .failure
            )
        }

        isWorking = false
        activeTurn = nil
        activeTurnID = nil
        interruptWhenTurnStarts = false
        queuedStartTurnUtterance = nil
        if handsFreeEnabled {
            reduceConversation(.agentPhaseChanged(.failed))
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

    private func resetConnection() async {
        let oldClient = detachConnectionState()
        if let oldClient {
            await oldClient.stop()
        }
    }

    /// Removes all authority-bearing references synchronously. This is used
    /// before publishing a new workspace path so a prompt can never combine
    /// the old conversation with the new sandbox root.
    private func detachConnectionState() -> AppServerClient? {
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
        currentThreadID = nil
        currentSessionID = nil
        conversationContinuity = .unavailable
        activeTurn = nil
        activeTurnID = nil
        eventReducer = EventReducer()
        pendingApproval = nil
        audio.workingApprovalChanged(false)
        audio.workingDisconnected()
        turnStartedAt = nil
        connectionPhase = .disconnected
        return oldClient
    }

    private func setCurrentThread(
        _ handle: ThreadHandle,
        continuity: ConversationContinuity,
        persist: Bool
    ) {
        thread = handle
        currentThreadID = handle.id
        currentSessionID = handle.sessionID
        conversationContinuity = continuity
        if persist {
            var registry = loadThreadRegistry()
            registry.setThreadID(handle.id, for: workspacePath)
            saveThreadRegistry(registry)
        }
    }

    private func loadThreadRegistry() -> WorkspaceThreadRegistry {
        guard let data = UserDefaults.standard.data(
            forKey: Self.workspaceThreadRegistryDefaultsKey
        ), let decoded = try? JSONDecoder().decode(
            WorkspaceThreadRegistry.self,
            from: data
        ) else {
            return WorkspaceThreadRegistry()
        }
        return decoded
    }

    private func saveThreadRegistry(_ registry: WorkspaceThreadRegistry) {
        guard let data = try? JSONEncoder().encode(registry) else { return }
        UserDefaults.standard.set(data, forKey: Self.workspaceThreadRegistryDefaultsKey)
    }

    private func selectWorkspace(_ path: String) {
        guard !isConversationTransitioning else {
            statusText = "Wait for the conversation change to finish before changing workspaces."
            return
        }
        guard let canonical = WorkspaceThreadRegistry.canonicalWorkspacePath(path),
              Self.isDirectory(canonical)
        else {
            statusText = "That workspace folder is unavailable."
            return
        }
        guard canonical != workspacePath else { return }

        let oldClient = detachConnectionState()
        workspacePath = canonical
        effectiveWorkingPath = canonical
        UserDefaults.standard.set(canonical, forKey: "workspacePath")
        conversationMessages = []
        turnsThisLaunch = 0
        workMilestones = []
        lastCommandFailure = nil
        resetActivityForWorkspace()
        statusText = "Workspace changed. Connect to resume its scoped conversation."
        Task {
            if let oldClient {
                await oldClient.stop()
            }
        }
    }

    private func resetActivityForWorkspace() {
        effectiveWorkingPath = workspacePath
        turnStartedAt = nil
        workActivity = WorkActivity(
            title: "Ready in \(workspaceDisplayName)",
            detail: "Writes are confined to the selected sandbox root.",
            workingDirectory: workspacePath,
            tone: .neutral,
            occurredAt: Date()
        )
    }

    private func clearConversationPresentation() {
        eventReducer = EventReducer()
        turnsThisLaunch = 0
        conversationMessages = []
        finalResponse = ""
        liveTranscript = ""
        traceRows = []
        workMilestones = []
        lastCommandFailure = nil
        resetActivityForWorkspace()
    }

    private func appendConversationMessage(
        role: ConversationMessage.Role,
        text: String
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        conversationMessages.append(ConversationMessage(
            role: role,
            text: trimmed,
            occurredAt: Date()
        ))
        if conversationMessages.count > 16 {
            conversationMessages.removeFirst(conversationMessages.count - 16)
        }
    }

    private func recordMilestone(_ title: String, tone: ActivityTone) {
        workMilestones.insert(WorkMilestone(
            title: title,
            tone: tone,
            occurredAt: Date()
        ), at: 0)
        if workMilestones.count > 5 {
            workMilestones.removeLast(workMilestones.count - 5)
        }
    }

    private func recordTerminalActivity(
        title: String,
        detail: String,
        tone: ActivityTone
    ) {
        workActivity = WorkActivity(
            title: title,
            detail: detail,
            workingDirectory: effectiveWorkingPath,
            tone: tone,
            occurredAt: Date()
        )
        recordMilestone(title, tone: tone)
    }

    private func updateEffectiveWorkingPath(_ candidate: String?) {
        guard let candidate,
              let canonical = WorkspaceThreadRegistry.canonicalWorkspacePath(candidate),
              Self.isPath(canonical, inside: workspacePath)
        else { return }
        effectiveWorkingPath = canonical
    }

    private static func isDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    private static func isPath(_ candidate: String, inside root: String) -> Bool {
        guard let candidate = WorkspaceThreadRegistry.canonicalWorkspacePath(candidate),
              let root = WorkspaceThreadRegistry.canonicalWorkspacePath(root)
        else { return false }
        return candidate == root || candidate.hasPrefix(root + "/")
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
