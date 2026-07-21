import Foundation

public struct RPCError: Codable, Error, Equatable, Sendable, CustomStringConvertible {
    public let code: Int
    public let message: String
    public let data: JSONValue?

    public var description: String {
        "App Server error \(code): \(message)"
    }
}

struct InboundEnvelope: Decodable, Sendable {
    let id: RPCID?
    let method: String?
    let params: JSONValue?
    let result: JSONValue?
    let error: RPCError?
}

struct OutboundRequest: Encodable {
    let method: String
    let id: RPCID
    let params: JSONValue
}

struct OutboundNotification: Encodable {
    let method: String
    let params: JSONValue?

    enum CodingKeys: String, CodingKey {
        case method
        case params
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(method, forKey: .method)
        if let params {
            try container.encode(params, forKey: .params)
        }
    }
}

struct OutboundResult: Encodable {
    let id: RPCID
    let result: JSONValue
}

struct OutboundError: Encodable {
    let id: RPCID
    let error: RPCError
}

public enum CodexEventKind: String, Codable, Sendable {
    case notification
    case serverRequest
    case transport
}

public struct CodexEvent: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let receivedAt: Date
    public let kind: CodexEventKind
    public let method: String
    public let requestID: RPCID?
    public let threadID: String?
    public let turnID: String?
    public let itemID: String?
    public let params: JSONValue
    public let rawJSON: String

    public init(
        id: UUID = UUID(),
        receivedAt: Date = Date(),
        kind: CodexEventKind,
        method: String,
        requestID: RPCID? = nil,
        threadID: String? = nil,
        turnID: String? = nil,
        itemID: String? = nil,
        params: JSONValue = .object([:]),
        rawJSON: String
    ) {
        self.id = id
        self.receivedAt = receivedAt
        self.kind = kind
        self.method = method
        self.requestID = requestID
        self.threadID = threadID
        self.turnID = turnID
        self.itemID = itemID
        self.params = params
        self.rawJSON = rawJSON
    }
}

public struct PendingServerRequest: Identifiable, Equatable, Sendable {
    public let id: RPCID
    public let method: String
    public let params: JSONValue
    public let receivedAt: Date

    public init(id: RPCID, method: String, params: JSONValue, receivedAt: Date = Date()) {
        self.id = id
        self.method = method
        self.params = params
        self.receivedAt = receivedAt
    }
}

public enum TurnTerminalStatus: String, Codable, Sendable {
    case completed
    case interrupted
    case failed
}

public struct TurnOutcome: Equatable, Sendable {
    public let threadID: String
    public let turnID: String
    public let status: TurnTerminalStatus
    public let finalMessage: String?
    public let errorMessage: String?

    public init(
        threadID: String,
        turnID: String,
        status: TurnTerminalStatus,
        finalMessage: String?,
        errorMessage: String?
    ) {
        self.threadID = threadID
        self.turnID = turnID
        self.status = status
        self.finalMessage = finalMessage
        self.errorMessage = errorMessage
    }
}

public struct AppInfo: Equatable, Sendable {
    public let id: String
    public let name: String
    public let isAccessible: Bool
    public let isEnabled: Bool

    public init(id: String, name: String, isAccessible: Bool, isEnabled: Bool) {
        self.id = id
        self.name = name
        self.isAccessible = isAccessible
        self.isEnabled = isEnabled
    }
}

public struct InitializeInfo: Equatable, Sendable {
    public let userAgent: String?
    public let codexHome: String?
    public let platformFamily: String?
    public let platformOS: String?

    public init(
        userAgent: String?,
        codexHome: String?,
        platformFamily: String?,
        platformOS: String?
    ) {
        self.userAgent = userAgent
        self.codexHome = codexHome
        self.platformFamily = platformFamily
        self.platformOS = platformOS
    }
}

public struct AccountStatus: Equatable, Sendable {
    public let requiresOpenAIAuth: Bool
    public let accountType: String?
    public let planType: String?

    public init(requiresOpenAIAuth: Bool, accountType: String?, planType: String?) {
        self.requiresOpenAIAuth = requiresOpenAIAuth
        self.accountType = accountType
        self.planType = planType
    }

    public var isAuthenticated: Bool {
        !requiresOpenAIAuth || accountType != nil
    }
}

public struct ThreadHandle: Equatable, Sendable {
    public let id: String
    public let sessionID: String?

    public init(id: String, sessionID: String?) {
        self.id = id
        self.sessionID = sessionID
    }
}

public struct TurnHandle: Equatable, Sendable {
    public let id: String
    public let threadID: String

    public init(id: String, threadID: String) {
        self.id = id
        self.threadID = threadID
    }
}

public struct TurnConfiguration: Equatable, Sendable {
    public enum Sandbox: Equatable, Sendable {
        case readOnly(networkAccess: Bool)
        case workspaceWrite(writableRoots: [String], networkAccess: Bool)
    }

    public let cwd: String?
    public let approvalPolicy: String
    public let sandbox: Sandbox?

    public init(
        cwd: String? = nil,
        approvalPolicy: String = "on-request",
        sandbox: Sandbox? = nil
    ) {
        self.cwd = cwd
        self.approvalPolicy = approvalPolicy
        self.sandbox = sandbox
    }

    var params: [String: JSONValue] {
        var result: [String: JSONValue] = [
            "approvalPolicy": .string(approvalPolicy)
        ]
        if let cwd {
            result["cwd"] = .string(cwd)
        }
        if let sandbox {
            switch sandbox {
            case .readOnly(let networkAccess):
                result["sandboxPolicy"] = .object([
                    "type": .string("readOnly"),
                    "networkAccess": .bool(networkAccess)
                ])
            case .workspaceWrite(let writableRoots, let networkAccess):
                result["sandboxPolicy"] = .object([
                    "type": .string("workspaceWrite"),
                    "writableRoots": .array(writableRoots.map(JSONValue.string)),
                    "networkAccess": .bool(networkAccess)
                ])
            }
        }
        return result
    }
}

public struct CodexWireRecord: Equatable, Sendable {
    public enum Direction: String, Codable, Sendable {
        case outbound
        case inbound
        case stderr
    }

    public let receivedAt: Date
    public let direction: Direction
    public let rawLine: String

    public init(receivedAt: Date = Date(), direction: Direction, rawLine: String) {
        self.receivedAt = receivedAt
        self.direction = direction
        self.rawLine = rawLine
    }
}

public enum CodexClientError: Error, CustomStringConvertible, Sendable {
    case runtimeNotFound([String])
    case runtimeNotExecutable(String)
    case runtimeVersionFailed(String)
    case processAlreadyRunning
    case processNotRunning
    case processTerminated(Int32, String)
    case invalidResponse(String)
    case missingField(String)
    case invalidState(String)
    case transportClosed
    case protocolDecode(String)

    public var description: String {
        switch self {
        case .runtimeNotFound(let paths):
            return "Codex executable not found. Checked: \(paths.joined(separator: ", "))"
        case .runtimeNotExecutable(let path):
            return "Codex exists but is not executable: \(path)"
        case .runtimeVersionFailed(let details):
            return "Could not read the Codex version: \(details)"
        case .processAlreadyRunning:
            return "App Server is already running"
        case .processNotRunning:
            return "App Server is not running"
        case .processTerminated(let status, let stderr):
            return "App Server exited with status \(status). \(stderr)"
        case .invalidResponse(let details):
            return "Invalid App Server response: \(details)"
        case .missingField(let field):
            return "App Server response is missing \(field)"
        case .invalidState(let details):
            return "Invalid client state: \(details)"
        case .transportClosed:
            return "App Server transport closed"
        case .protocolDecode(let details):
            return "Could not decode App Server JSONL: \(details)"
        }
    }
}
