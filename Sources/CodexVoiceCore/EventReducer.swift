import Foundation

/// Execution state reported by Codex. This deliberately does not describe
/// microphone or speech playback state.
public enum AgentPhase: String, Codable, Equatable, Sendable {
    case idle
    case working
    case awaitingApproval
    case completed
    case interrupted
    case failed
}

/// The kind of user-facing speech produced for the most recently reduced
/// event. It remains orthogonal to ``AgentPhase`` so, for example, an agent can
/// be awaiting approval while the dialogue layer speaks an approval prompt.
public enum DialoguePhase: String, Codable, Equatable, Sendable {
    case silent
    case progress
    case approval
    case finalResponse
}

public enum ReducedItemKind: String, Codable, Equatable, Sendable {
    case agentMessage
    case commandExecution
    case fileChange
    case mcpToolCall
    case reasoning
    case other
}

public enum ReducedItemStatus: String, Codable, Equatable, Sendable {
    case inProgress
    case completed
    case failed
    case declined
    case unknown
}

/// A small, privacy-preserving execution fact derived from an App Server item.
/// It intentionally excludes command output, MCP arguments/results, diffs, and
/// raw reasoning.
public struct ReducedItemState: Equatable, Sendable {
    public let id: String
    public let kind: ReducedItemKind
    public let status: ReducedItemStatus
    public let verifiedSuccess: Bool
    public let exitCode: Int64?
    public let affectedFileCount: Int?
    public let connectorName: String?
    public let toolName: String?

    public init(
        id: String,
        kind: ReducedItemKind,
        status: ReducedItemStatus,
        verifiedSuccess: Bool,
        exitCode: Int64? = nil,
        affectedFileCount: Int? = nil,
        connectorName: String? = nil,
        toolName: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.status = status
        self.verifiedSuccess = verifiedSuccess
        self.exitCode = exitCode
        self.affectedFileCount = affectedFileCount
        self.connectorName = connectorName
        self.toolName = toolName
    }
}

public struct EventReducerState: Equatable, Sendable {
    public fileprivate(set) var agentPhase: AgentPhase
    public fileprivate(set) var dialoguePhase: DialoguePhase
    public fileprivate(set) var threadID: String?
    public fileprivate(set) var turnID: String?
    public fileprivate(set) var items: [String: ReducedItemState]
    public fileprivate(set) var pendingApprovalRequestIDs: Set<RPCID>
    public fileprivate(set) var finalMessage: String?
    public fileprivate(set) var lastErrorMessage: String?

    public init(
        agentPhase: AgentPhase = .idle,
        dialoguePhase: DialoguePhase = .silent,
        threadID: String? = nil,
        turnID: String? = nil,
        items: [String: ReducedItemState] = [:],
        pendingApprovalRequestIDs: Set<RPCID> = [],
        finalMessage: String? = nil,
        lastErrorMessage: String? = nil
    ) {
        self.agentPhase = agentPhase
        self.dialoguePhase = dialoguePhase
        self.threadID = threadID
        self.turnID = turnID
        self.items = items
        self.pendingApprovalRequestIDs = pendingApprovalRequestIDs
        self.finalMessage = finalMessage
        self.lastErrorMessage = lastErrorMessage
    }
}

/// Auditable proof that a spoken sentence came from one concrete App Server
/// event. The source event UUID is also the trace entry identity so replaying
/// the same event cannot create a second trace row.
public struct VoiceTraceEntry: Identifiable, Equatable, Sendable {
    public var id: UUID { sourceEventID }

    public let sourceEventID: UUID
    public let sourceMethod: String
    public let spokenText: String
    public let occurredAt: Date
    public let threadID: String?
    public let turnID: String?
    public let itemID: String?
    public let agentPhase: AgentPhase
    public let dialoguePhase: DialoguePhase

    public init(
        sourceEventID: UUID,
        sourceMethod: String,
        spokenText: String,
        occurredAt: Date,
        threadID: String?,
        turnID: String?,
        itemID: String?,
        agentPhase: AgentPhase,
        dialoguePhase: DialoguePhase
    ) {
        self.sourceEventID = sourceEventID
        self.sourceMethod = sourceMethod
        self.spokenText = spokenText
        self.occurredAt = occurredAt
        self.threadID = threadID
        self.turnID = turnID
        self.itemID = itemID
        self.agentPhase = agentPhase
        self.dialoguePhase = dialoguePhase
    }
}

/// Deterministically reduces App Server events into compact execution state and
/// zero or one speech trace entries. Item failures never make a whole turn
/// terminal; only `turn/completed` can do that.
public struct EventReducer: Sendable {
    public private(set) var state: EventReducerState

    private let narrationPolicy: NarrationPolicy
    private var processedEventIDs: Set<UUID> = []
    private var finalMessagesByTurn: [String: String] = [:]
    private var fallbackMessagesByTurn: [String: String] = [:]
    private var errorsByTurn: [String: String] = [:]
    private var approvalTurnByRequestID: [RPCID: String] = [:]

    public init(
        state: EventReducerState = EventReducerState(),
        narrationPolicy: NarrationPolicy = NarrationPolicy()
    ) {
        self.state = state
        self.narrationPolicy = narrationPolicy
    }

    @discardableResult
    public mutating func reduce(_ event: CodexEvent) -> [VoiceTraceEntry] {
        guard processedEventIDs.insert(event.id).inserted else { return [] }

        // Dialogue phase describes output caused by this event, not persistent
        // audio playback state.
        state.dialoguePhase = .silent
        apply(event)

        guard let narration = narrationPolicy.narration(for: event, state: state) else {
            return []
        }

        state.dialoguePhase = narration.dialoguePhase
        return [VoiceTraceEntry(
            sourceEventID: event.id,
            sourceMethod: event.method,
            spokenText: narration.text,
            occurredAt: event.receivedAt,
            threadID: event.threadID ?? state.threadID,
            turnID: event.turnID ?? state.turnID,
            itemID: event.itemID,
            agentPhase: state.agentPhase,
            dialoguePhase: narration.dialoguePhase
        )]
    }

    private mutating func apply(_ event: CodexEvent) {
        switch event.method {
        case "thread/started":
            state.threadID = event.threadID
                ?? event.params["thread"]?["id"]?.stringValue

        case "turn/started":
            let turnID = event.turnID
                ?? event.params["turn"]?["id"]?.stringValue
            state.threadID = event.threadID
                ?? event.params["threadId"]?.stringValue
                ?? state.threadID
            state.turnID = turnID
            state.agentPhase = .working
            state.items.removeAll(keepingCapacity: true)
            state.pendingApprovalRequestIDs.removeAll(keepingCapacity: true)
            approvalTurnByRequestID.removeAll(keepingCapacity: true)
            state.finalMessage = nil
            state.lastErrorMessage = nil

        case "item/started", "item/completed":
            reduceItem(event)

        case "error":
            let turnID = event.turnID
                ?? event.params["turnId"]?.stringValue
                ?? state.turnID
            if let message = event.params["error"]?["message"]?.stringValue,
               !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if let turnID {
                    errorsByTurn[turnID] = message
                }
                if turnID == state.turnID {
                    state.lastErrorMessage = message
                }
            }
            // An error notification can be retryable. It is not a terminal
            // state; wait for turn/completed before setting failed.

        case "turn/completed":
            reduceTurnCompletion(event)

        case "serverRequest/resolved":
            resolveServerRequest(event)

        default:
            if event.kind == .serverRequest,
               Self.approvalMethods.contains(event.method),
               let requestID = event.requestID {
                state.pendingApprovalRequestIDs.insert(requestID)
                approvalTurnByRequestID[requestID] = event.turnID ?? state.turnID ?? ""
                if event.turnID == nil || event.turnID == state.turnID {
                    state.agentPhase = .awaitingApproval
                }
            }
        }
    }

    private mutating func reduceItem(_ event: CodexEvent) {
        guard let item = event.params["item"] else { return }
        let itemID = event.itemID
            ?? item["id"]?.stringValue
        guard let itemID else { return }

        state.items[itemID] = Self.itemState(id: itemID, item: item)

        guard event.method == "item/completed",
              item["type"]?.stringValue == "agentMessage",
              let text = Self.nonEmpty(item["text"]?.stringValue)
        else { return }

        let turnID = event.turnID
            ?? event.params["turnId"]?.stringValue
            ?? state.turnID
        guard let turnID else { return }

        switch item["phase"]?.stringValue {
        case "final_answer":
            finalMessagesByTurn[turnID] = text
        case "commentary":
            break
        default:
            // Older providers can omit message phase. Retain the last unknown
            // message only as a terminal fallback; do not speak it early.
            fallbackMessagesByTurn[turnID] = text
        }
    }

    private mutating func reduceTurnCompletion(_ event: CodexEvent) {
        guard let turn = event.params["turn"],
              let turnID = event.turnID
                ?? turn["id"]?.stringValue,
              let status = turn["status"]?.stringValue
        else { return }

        state.threadID = event.threadID
            ?? event.params["threadId"]?.stringValue
            ?? state.threadID
        state.turnID = turnID

        let requestIDsForTurn = approvalTurnByRequestID.compactMap { requestID, requestTurnID in
            requestTurnID.isEmpty || requestTurnID == turnID ? requestID : nil
        }
        requestIDsForTurn.forEach {
            state.pendingApprovalRequestIDs.remove($0)
            approvalTurnByRequestID.removeValue(forKey: $0)
        }

        switch status {
        case "completed":
            state.agentPhase = .completed
            state.finalMessage = finalMessagesByTurn.removeValue(forKey: turnID)
                ?? fallbackMessagesByTurn.removeValue(forKey: turnID)
            state.lastErrorMessage = nil

        case "interrupted":
            state.agentPhase = .interrupted
            state.finalMessage = nil
            state.lastErrorMessage = nil
            finalMessagesByTurn.removeValue(forKey: turnID)
            fallbackMessagesByTurn.removeValue(forKey: turnID)

        case "failed":
            state.agentPhase = .failed
            state.finalMessage = nil
            state.lastErrorMessage = turn["error"]?["message"]?.stringValue
                ?? errorsByTurn[turnID]
            finalMessagesByTurn.removeValue(forKey: turnID)
            fallbackMessagesByTurn.removeValue(forKey: turnID)

        default:
            return
        }

        errorsByTurn.removeValue(forKey: turnID)
    }

    private mutating func resolveServerRequest(_ event: CodexEvent) {
        guard let requestID = Self.rpcID(from: event.params["requestId"]) else { return }
        let requestTurnID = approvalTurnByRequestID.removeValue(forKey: requestID)
        state.pendingApprovalRequestIDs.remove(requestID)

        if state.agentPhase == .awaitingApproval,
           state.pendingApprovalRequestIDs.isEmpty,
           requestTurnID == nil || requestTurnID?.isEmpty == true || requestTurnID == state.turnID {
            state.agentPhase = .working
        }
    }

    private static func itemState(id: String, item: JSONValue) -> ReducedItemState {
        let type = item["type"]?.stringValue
        let kind: ReducedItemKind
        switch type {
        case "agentMessage": kind = .agentMessage
        case "commandExecution": kind = .commandExecution
        case "fileChange": kind = .fileChange
        case "mcpToolCall": kind = .mcpToolCall
        case "reasoning": kind = .reasoning
        default: kind = .other
        }

        let status = ReducedItemStatus(rawValue: item["status"]?.stringValue ?? "")
            ?? .unknown
        let exitCode = item["exitCode"]?.intValue
        let fileCount: Int? = kind == .fileChange
            ? Set(item["changes"]?.arrayValue?.compactMap { $0["path"]?.stringValue } ?? []).count
            : nil
        let connectorName = nonEmpty(item["appContext"]?["appName"]?.stringValue)
        let toolName = nonEmpty(item["tool"]?.stringValue)

        let verifiedSuccess: Bool
        switch kind {
        case .commandExecution:
            verifiedSuccess = status == .completed && exitCode == 0
        case .fileChange:
            verifiedSuccess = status == .completed
        case .mcpToolCall:
            verifiedSuccess = status == .completed
                && isPresent(item["result"])
                && !isPresent(item["error"])
        default:
            verifiedSuccess = false
        }

        return ReducedItemState(
            id: id,
            kind: kind,
            status: status,
            verifiedSuccess: verifiedSuccess,
            exitCode: exitCode,
            affectedFileCount: fileCount,
            connectorName: connectorName,
            toolName: toolName
        )
    }

    private static func rpcID(from value: JSONValue?) -> RPCID? {
        if let integer = value?.intValue { return .integer(integer) }
        if let string = value?.stringValue { return .string(string) }
        return nil
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func isPresent(_ value: JSONValue?) -> Bool {
        guard let value else { return false }
        if case .null = value { return false }
        return true
    }

    private static let approvalMethods: Set<String> = [
        "item/commandExecution/requestApproval",
        "item/fileChange/requestApproval",
        "item/permissions/requestApproval",
        "item/tool/requestUserInput",
        "mcpServer/elicitation/request",
        "execCommandApproval",
        "applyPatchApproval"
    ]
}
