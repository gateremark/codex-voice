import Foundation

/// A small, display-safe description of one App Server activity item.
///
/// The snapshot never carries command arguments, environment values, command
/// output, connector arguments/results, or file paths. Callers can therefore
/// use it for status UI without accidentally surfacing secrets from raw JSON.
public struct SafeActivitySnapshot: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case command
        case fileChange
        case connector
    }

    public enum Lifecycle: String, Equatable, Sendable {
        case inProgress
        case succeeded
        case failed
        case declined
        case unknown
    }

    public let kind: Kind
    public let title: String
    public let cwd: String?
    public let lifecycle: Lifecycle
    public let exitCode: Int64?
    public let affectedFileCount: Int?

    public init(
        kind: Kind,
        title: String,
        cwd: String? = nil,
        lifecycle: Lifecycle,
        exitCode: Int64? = nil,
        affectedFileCount: Int? = nil
    ) {
        self.kind = kind
        self.title = title
        self.cwd = cwd
        self.lifecycle = lifecycle
        self.exitCode = exitCode
        self.affectedFileCount = affectedFileCount
    }
}

/// Converts raw App Server items into intentionally narrow status facts.
public enum SafeActivityParser {
    public static func parse(item: JSONValue) -> SafeActivitySnapshot? {
        switch item["type"]?.stringValue {
        case "commandExecution":
            return commandSnapshot(item)
        case "fileChange":
            return fileChangeSnapshot(item)
        case "mcpToolCall":
            return connectorSnapshot(item)
        default:
            return nil
        }
    }

    private static func commandSnapshot(_ item: JSONValue) -> SafeActivitySnapshot {
        let exitCode = item["exitCode"]?.intValue
        return SafeActivitySnapshot(
            kind: .command,
            title: safeCommandTitle(item["command"]?.stringValue),
            cwd: safeCWD(item["cwd"]?.stringValue),
            lifecycle: lifecycle(
                status: item["status"]?.stringValue,
                exitCode: exitCode,
                requiresExitCodeForSuccess: true,
                hasResult: false,
                hasError: false
            ),
            exitCode: exitCode
        )
    }

    private static func fileChangeSnapshot(_ item: JSONValue) -> SafeActivitySnapshot {
        let paths = item["changes"]?.arrayValue?.compactMap { change -> String? in
            guard let path = change["path"]?.stringValue?.trimmingCharacters(
                in: .whitespacesAndNewlines
            ), !path.isEmpty else { return nil }
            return path
        }

        return SafeActivitySnapshot(
            kind: .fileChange,
            title: "File changes",
            cwd: safeCWD(item["cwd"]?.stringValue),
            lifecycle: lifecycle(
                status: item["status"]?.stringValue,
                exitCode: nil,
                requiresExitCodeForSuccess: false,
                hasResult: false,
                hasError: isPresent(item["error"])
            ),
            affectedFileCount: paths.map { Set($0).count }
        )
    }

    private static func connectorSnapshot(_ item: JSONValue) -> SafeActivitySnapshot {
        let cleanName = safeConnectorName(item["appContext"]?["appName"]?.stringValue)
        return SafeActivitySnapshot(
            kind: .connector,
            title: cleanName ?? "Connected app",
            lifecycle: lifecycle(
                status: item["status"]?.stringValue,
                exitCode: nil,
                requiresExitCodeForSuccess: false,
                hasResult: isPresent(item["result"]),
                hasError: isPresent(item["error"]),
                requiresResultForSuccess: true
            )
        )
    }

    private static func lifecycle(
        status: String?,
        exitCode: Int64?,
        requiresExitCodeForSuccess: Bool,
        hasResult: Bool,
        hasError: Bool,
        requiresResultForSuccess: Bool = false
    ) -> SafeActivitySnapshot.Lifecycle {
        switch status {
        case "inProgress", "in_progress", "running":
            return .inProgress
        case "failed":
            return .failed
        case "declined", "rejected", "cancelled", "canceled":
            return .declined
        case "completed":
            if hasError { return .failed }
            if requiresExitCodeForSuccess {
                guard let exitCode else { return .unknown }
                return exitCode == 0 ? .succeeded : .failed
            }
            if requiresResultForSuccess && !hasResult { return .unknown }
            return .succeeded
        default:
            return .unknown
        }
    }

    /// Returns a label from a fixed allowlist. No arbitrary token from a raw
    /// command is ever copied into the title.
    private static func safeCommandTitle(_ rawCommand: String?) -> String {
        guard let rawCommand else { return "Command" }
        let command = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty,
              command.utf8.count <= 8_192,
              !containsShellControl(command)
        else { return "Command" }

        var tokens = command.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else { return "Command" }

        if executableName(tokens[0]) == "env" {
            tokens.removeFirst()
            while let first = tokens.first, first.hasPrefix("-") {
                tokens.removeFirst()
            }
        }
        while let first = tokens.first, isEnvironmentAssignment(first) {
            tokens.removeFirst()
        }
        guard let first = tokens.first else { return "Command" }

        let executable = executableName(first)
        let arguments = Array(tokens.dropFirst())

        switch executable {
        case "npm", "pnpm", "yarn", "bun":
            return packageManagerTitle(executable, arguments: arguments)
        case "npx", "bunx":
            return packageRunnerTitle(arguments)
        case "swift":
            return swiftTitle(arguments)
        case "xcodebuild":
            return "Xcode build"
        case "git":
            return gitTitle(arguments)
        case "make":
            return makeTitle(arguments)
        case "next":
            return arguments.first == "build" ? "Next.js build" : "Next.js command"
        case "tsc":
            return "TypeScript check"
        case "eslint":
            return "ESLint check"
        case "vite":
            return arguments.first == "build" ? "Vite build" : "Vite command"
        default:
            return "Command"
        }
    }

    private static func packageManagerTitle(_ manager: String, arguments: [String]) -> String {
        guard let action = arguments.first else { return "\(manager) command" }

        if action == "run", arguments.count > 1 {
            let script = arguments[1]
            if safePackageScripts.contains(script) {
                return "\(manager) run \(script)"
            }
            return "\(manager) script"
        }

        if action == "test" { return "\(manager) test" }
        if ["install", "i", "ci"].contains(action) { return "\(manager) install" }
        if action == "build" { return "\(manager) build" }
        return "\(manager) command"
    }

    private static func packageRunnerTitle(_ arguments: [String]) -> String {
        guard let package = arguments.first else { return "Package command" }
        switch executableName(package) {
        case "create-next-app": return "Next.js project scaffold"
        case "next":
            return arguments.dropFirst().first == "build" ? "Next.js build" : "Next.js command"
        case "tsc": return "TypeScript check"
        case "eslint": return "ESLint check"
        case "vite":
            return arguments.dropFirst().first == "build" ? "Vite build" : "Vite command"
        default: return "Package command"
        }
    }

    private static func swiftTitle(_ arguments: [String]) -> String {
        switch arguments.first {
        case "build": return "Swift build"
        case "test": return "Swift tests"
        case "run": return "Swift run"
        case "package": return "Swift package command"
        default: return "Swift command"
        }
    }

    private static func gitTitle(_ arguments: [String]) -> String {
        guard let action = arguments.first, safeGitActions.contains(action) else {
            return "Git command"
        }
        return "git \(action)"
    }

    private static func makeTitle(_ arguments: [String]) -> String {
        switch arguments.first {
        case "build": return "Make build"
        case "test": return "Make tests"
        case "check": return "Make check"
        case nil: return "Make command"
        default: return "Make target"
        }
    }

    private static func safeCWD(_ rawCWD: String?) -> String? {
        guard let rawCWD else { return nil }
        let trimmed = rawCWD.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/"),
              trimmed.utf8.count <= 4_096,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { return nil }

        let standardized = (trimmed as NSString).standardizingPath
        guard standardized.hasPrefix("/") else { return nil }
        return standardized
    }

    private static func safeConnectorName(_ rawName: String?) -> String? {
        guard let rawName else { return nil }
        let words = rawName.split(whereSeparator: { $0.isWhitespace })
        let normalized = words.joined(separator: " ")
        guard !normalized.isEmpty, normalized.count <= 64 else { return nil }

        let allowed = CharacterSet.alphanumerics.union(
            CharacterSet(charactersIn: " -_&+.'()")
        )
        guard normalized.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        return normalized
    }

    private static func executableName(_ token: String) -> String {
        let unquoted = token.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
        return (unquoted as NSString).lastPathComponent.lowercased()
    }

    private static func isEnvironmentAssignment(_ token: String) -> Bool {
        guard let equals = token.firstIndex(of: "=") else { return false }
        let name = token[..<equals]
        guard let first = name.first, first == "_" || first.isLetter else { return false }
        return name.dropFirst().allSatisfy { $0 == "_" || $0.isLetter || $0.isNumber }
    }

    private static func containsShellControl(_ command: String) -> Bool {
        if command.contains("\n") || command.contains("\r") { return true }
        return ["&&", "||", ";", "|", "`", "$(", ">", "<"].contains {
            command.contains($0)
        }
    }

    private static func isPresent(_ value: JSONValue?) -> Bool {
        guard let value else { return false }
        if case .null = value { return false }
        return true
    }

    private static let safePackageScripts: Set<String> = [
        "build", "check", "dev", "format", "lint", "start", "test", "typecheck", "verify"
    ]

    private static let safeGitActions: Set<String> = [
        "add", "branch", "checkout", "commit", "diff", "fetch", "log", "merge", "pull",
        "push", "rebase", "restore", "show", "status", "switch"
    ]
}
