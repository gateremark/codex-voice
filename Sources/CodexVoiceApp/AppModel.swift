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

    init() {
        workspacePath = Self.defaultWorkspacePath()

        audio.onPartialTranscript = { [weak self] text in
            self?.liveTranscript = text
        }
        audio.onFinalTranscript = { [weak self] text in
            guard let self else { return }
            self.liveTranscript = text
            self.prompt = text
            self.handleFinalVoiceTranscript(text)
        }
        audio.onListeningChanged = { [weak self] listening in
            self?.isListening = listening
            if listening {
                self?.statusText = "Listening…"
            }
        }
        audio.onSpeakingChanged = { [weak self] speaking in
            self?.isSpeaking = speaking
        }
        audio.onError = { [weak self] error in
            self?.statusText = error.localizedDescription
        }
    }

    func prepare() {
        guard !prepared else { return }
        prepared = true

        let hotKey = GlobalHotKey(
            onPress: { [weak self] in self?.beginPushToTalk() },
            onRelease: { [weak self] in self?.endPushToTalk() }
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

        Task {
            do {
                try await ensureConnected()
                guard let client, let thread else { return }

                finalResponse = ""
                prompt = ""
                liveTranscript = ""
                statusText = "Sending instruction to Codex…"
                isWorking = true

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
                activeTurn = turn
                activeTurnID = turn.id

                let outcome = try await client.waitForTurnCompletion(turnID: turn.id)
                handleOutcome(outcome)
            } catch {
                isWorking = false
                activeTurn = nil
                activeTurnID = nil
                statusText = error.localizedDescription
            }
        }
    }

    func askCalendarToday() {
        guard !isWorking else {
            statusText = "Finish or stop the active turn before starting a Calendar request."
            return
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
                isWorking = true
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
                activeTurn = turn
                activeTurnID = turn.id
                let outcome = try await client.waitForTurnCompletion(turnID: turn.id)
                handleOutcome(outcome)
            } catch {
                isWorking = false
                activeTurn = nil
                activeTurnID = nil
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

    func stopActiveTask() {
        audio.stopSpeaking()
        guard let client, let activeTurn else {
            statusText = "Nothing is currently running."
            return
        }

        statusText = "Stopping after Codex confirms interruption…"
        Task {
            do {
                try await client.interrupt(
                    threadID: activeTurn.threadID,
                    turnID: activeTurn.id
                )
            } catch {
                statusText = "Stop request failed: \(error.localizedDescription)"
            }
        }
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
        if audio.isListening || wantsPushToTalk {
            endPushToTalk()
        } else {
            beginPushToTalk()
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
            statusText = "Ready. Hold the microphone button or ⌃⌥Space."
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
    }

    private func handleOutcome(_ outcome: TurnOutcome) {
        isWorking = false
        activeTurn = nil
        activeTurnID = nil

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
        let isTerminal = entry.dialoguePhase == .finalResponse
        guard isTerminal || (now.timeIntervalSince(lastNarrationAt) >= 1.5 && !audio.isSpeaking) else {
            return
        }
        lastNarrationAt = now
        traceRows.insert(TraceRow(
            timestamp: entry.occurredAt,
            spokenText: entry.spokenText,
            sourceMethod: entry.sourceMethod,
            sourceID: entry.itemID ?? entry.turnID ?? entry.sourceEventID.uuidString,
            outcome: "\(entry.agentPhase.rawValue) · \(entry.dialoguePhase.rawValue)"
        ), at: 0)
        trimTrace()
        audio.speak(entry.spokenText)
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
