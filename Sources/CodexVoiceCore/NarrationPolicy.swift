import Foundation

public struct NarrationDecision: Equatable, Sendable {
    public let text: String
    public let dialoguePhase: DialoguePhase

    public init(text: String, dialoguePhase: DialoguePhase) {
        self.text = text
        self.dialoguePhase = dialoguePhase
    }
}

/// Converts authoritative App Server lifecycle events into concise speech.
/// The policy never reads command output, diffs, MCP arguments/results, or
/// reasoning content.
public struct NarrationPolicy: Sendable {
    public init() {}

    public func narration(
        for event: CodexEvent,
        state: EventReducerState
    ) -> NarrationDecision? {
        switch event.method {
        case "turn/started":
            // `turn/started` is useful execution state, but it carries no
            // semantic information worth speaking. A fixed acknowledgement
            // on every turn makes greetings and quick questions feel robotic
            // and can delay the actual answer. The UI still reflects the
            // working state; speech begins only when Codex has meaningful
            // progress or a final response.
            return nil

        case "item/started":
            return narrationForStartedItem(event.params["item"])

        case "item/completed":
            return narrationForCompletedItem(event: event, state: state)

        case "turn/completed":
            return narrationForCompletedTurn(state)

        case "error":
            guard event.params["willRetry"]?.boolValue == true else { return nil }
            return progress("Codex hit a temporary problem and is retrying.")

        case "item/commandExecution/requestApproval", "execCommandApproval":
            return approval("I need your approval before I run a command.")

        case "item/fileChange/requestApproval", "applyPatchApproval":
            return approval("I need your approval before I apply file changes.")

        case "item/permissions/requestApproval":
            return approval("I need your approval for additional access.")

        case "item/tool/requestUserInput":
            return approval("I need your input before I can continue.")

        case "mcpServer/elicitation/request":
            return approval("A connected service needs your input before I can continue.")

        // These streams can contain secrets, raw output, diffs, or internal
        // reasoning. Their lifecycle item provides the safe narration source.
        case "item/commandExecution/outputDelta",
             "item/commandExecution/terminalInteraction",
             "item/fileChange/outputDelta",
             "item/fileChange/patchUpdated",
             "item/mcpToolCall/progress",
             "item/reasoning/summaryTextDelta",
             "item/reasoning/summaryPartAdded",
             "item/reasoning/textDelta",
             "rawResponseItem/completed",
             "rawResponse/completed",
             "turn/diff/updated",
             "turn/plan/updated",
             "item/plan/delta":
            return nil

        default:
            return nil
        }
    }

    private func narrationForStartedItem(_ item: JSONValue?) -> NarrationDecision? {
        switch item?["type"]?.stringValue {
        case "commandExecution":
            let intent = CommandIntent(command: item?["command"]?.stringValue)
            guard let text = intent.startedText else { return nil }
            return progress(text)

        case "fileChange":
            // The changes are proposed/in progress here, not yet applied.
            return progress("I'm preparing the file changes.")

        case "mcpToolCall":
            let connector = connectorName(from: item)
            let tool = item?["tool"]?.stringValue
            if Self.looksReadOnly(tool) {
                return progress("I'm checking \(connector.objectName).")
            }
            if Self.looksMutating(tool) {
                return progress("I'm carrying out the requested action in \(connector.objectName).")
            }
            return progress("I'm contacting \(connector.indefiniteName).")

        // Agent messages are spoken only when a complete commentary item is
        // available. Final answers wait for the terminal turn status.
        case "agentMessage", "reasoning", "plan":
            return nil

        default:
            return nil
        }
    }

    private func narrationForCompletedItem(
        event: CodexEvent,
        state: EventReducerState
    ) -> NarrationDecision? {
        guard let item = event.params["item"] else { return nil }
        let itemID = event.itemID ?? item["id"]?.stringValue
        let reducedItem = itemID.flatMap { state.items[$0] }

        switch item["type"]?.stringValue {
        case "agentMessage":
            guard item["phase"]?.stringValue == "commentary",
                  let text = Self.speechSafeMessage(item["text"]?.stringValue)
            else { return nil }
            return progress(text)

        case "commandExecution":
            return narrationForCommand(item: item, reducedItem: reducedItem)

        case "fileChange":
            return narrationForFileChange(reducedItem)

        case "mcpToolCall":
            return narrationForMCP(item: item, reducedItem: reducedItem)

        case "reasoning", "plan":
            return nil

        default:
            return nil
        }
    }

    private func narrationForCommand(
        item: JSONValue,
        reducedItem: ReducedItemState?
    ) -> NarrationDecision? {
        let intent = CommandIntent(command: item["command"]?.stringValue)
        let status = reducedItem?.status

        switch status {
        case .declined:
            return progress("The command was not approved.")

        case .failed:
            return progress(intent.failureText)

        case .completed:
            guard let exitCode = reducedItem?.exitCode else {
                // Process completion without an exit code is not proof of
                // command success.
                return nil
            }
            guard exitCode == 0 else {
                return progress(intent.failureText)
            }
            guard let text = intent.successText else { return nil }
            return progress(text)

        default:
            return nil
        }
    }

    private func narrationForFileChange(
        _ item: ReducedItemState?
    ) -> NarrationDecision? {
        switch item?.status {
        case .completed where item?.verifiedSuccess == true:
            switch item?.affectedFileCount {
            case 1:
                return progress("I applied changes to one file.")
            case let count? where count > 1:
                return progress("I applied changes to \(count) files.")
            default:
                return progress("The file changes were applied.")
            }

        case .failed:
            return progress("The file changes could not be applied.")

        case .declined:
            return progress("The file changes were not approved.")

        default:
            return nil
        }
    }

    private func narrationForMCP(
        item: JSONValue,
        reducedItem: ReducedItemState?
    ) -> NarrationDecision? {
        let connector = connectorName(from: item)

        if reducedItem?.verifiedSuccess == true {
            return progress("\(connector.subjectName) completed the request.")
        }

        switch reducedItem?.status {
        case .failed:
            return progress("The request to \(connector.objectName) failed.")
        case .completed where Self.isPresent(item["error"]):
            return progress("The request to \(connector.objectName) failed.")
        default:
            // A completed status without a result is not treated as verified
            // connector success.
            return nil
        }
    }

    private func narrationForCompletedTurn(
        _ state: EventReducerState
    ) -> NarrationDecision? {
        switch state.agentPhase {
        case .completed:
            let text = Self.speechSafeMessage(state.finalMessage)
                ?? "I've finished this turn."
            return NarrationDecision(text: text, dialoguePhase: .finalResponse)

        case .interrupted:
            return NarrationDecision(
                text: "I stopped the active task.",
                dialoguePhase: .finalResponse
            )

        case .failed:
            // Turn errors can contain command output, paths, or credentials.
            // Keep details visible in the app instead of speaking them.
            return NarrationDecision(
                text: "The Codex turn failed. Check the app for details.",
                dialoguePhase: .finalResponse
            )

        default:
            return nil
        }
    }

    private func connectorName(from item: JSONValue?) -> ConnectorName {
        let raw = item?["appContext"]?["appName"]?.stringValue
        guard let name = Self.safeDisplayName(raw) else {
            return ConnectorName(value: nil)
        }
        return ConnectorName(value: name)
    }

    private func progress(_ text: String) -> NarrationDecision {
        NarrationDecision(text: text, dialoguePhase: .progress)
    }

    private func approval(_ text: String) -> NarrationDecision {
        NarrationDecision(text: text, dialoguePhase: .approval)
    }

    private static func looksReadOnly(_ tool: String?) -> Bool {
        containsToken(
            tool,
            tokens: ["search", "list", "get", "read", "find", "query", "fetch", "lookup"]
        )
    }

    private static func looksMutating(_ tool: String?) -> Bool {
        containsToken(
            tool,
            tokens: ["create", "update", "delete", "send", "move", "cancel", "write", "publish"]
        )
    }

    private static func containsToken(_ value: String?, tokens: [String]) -> Bool {
        guard let value = value?.lowercased() else { return false }
        return tokens.contains { value.contains($0) }
    }

    private static func safeDisplayName(_ value: String?) -> String? {
        guard let value else { return nil }
        let collapsed = value
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        return String(collapsed.prefix(60))
    }

    /// Removes fenced technical blocks and caps speech length. The full final
    /// answer remains available in the visual transcript.
    private static func speechSafeMessage(_ value: String?) -> String? {
        guard let value else { return nil }

        var insideFence = false
        var retainedLines: [String] = []
        for line in value.components(separatedBy: .newlines) {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                insideFence.toggle()
                continue
            }
            if !insideFence {
                retainedLines.append(line)
            }
        }

        let collapsed = retainedLines
            .joined(separator: " ")
            .replacingOccurrences(of: "`", with: "")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        guard collapsed.count > 600 else { return collapsed }

        let prefix = String(collapsed.prefix(560))
        let boundary = prefix.lastIndex(of: " ") ?? prefix.endIndex
        return String(prefix[..<boundary]) + ". See CodexVoice for the full details."
    }

    private static func isPresent(_ value: JSONValue?) -> Bool {
        guard let value else { return false }
        if case .null = value { return false }
        return true
    }
}

private struct ConnectorName {
    let value: String?

    var objectName: String { value ?? "the connected app" }
    var subjectName: String { value ?? "The connected app" }
    var indefiniteName: String { value ?? "a connected app" }
}

private enum CommandIntent {
    case environmentCheck
    case dependencyInstall
    case build
    case test
    case other

    init(command: String?) {
        let command = command?.lowercased() ?? ""
        if command.contains("npm run test")
            || command.contains("npm test")
            || command.contains("pnpm test")
            || command.contains("yarn test")
            || command.contains("swift test")
            || command.contains("pytest")
            || command.contains("xcodebuild test") {
            self = .test
        } else if command.contains("npm run build")
            || command.contains("pnpm build")
            || command.contains("yarn build")
            || command.contains("swift build")
            || command.contains("xcodebuild") {
            self = .build
        } else if command.contains("npm install")
            || command.contains("npm ci")
            || command.contains("pnpm install")
            || command.contains("yarn install")
            || command.contains("swift package resolve") {
            self = .dependencyInstall
        } else if command.contains("node --version")
            || command.contains("node -v")
            || command.contains("which node")
            || command.contains("command -v node") {
            self = .environmentCheck
        } else {
            self = .other
        }
    }

    var startedText: String? {
        switch self {
        case .environmentCheck: return "I'm checking the development tools."
        case .dependencyInstall: return "I'm installing the project dependencies."
        case .build: return "I'm verifying the project build."
        case .test: return "I'm running the tests."
        case .other: return nil
        }
    }

    var successText: String? {
        switch self {
        case .environmentCheck: return "The development tools check completed successfully."
        case .dependencyInstall: return "The project dependencies were installed successfully."
        case .build: return "The build completed successfully."
        case .test: return "The tests completed successfully."
        case .other: return nil
        }
    }

    var failureText: String {
        switch self {
        case .environmentCheck: return "The development tools check did not succeed."
        case .dependencyInstall: return "The dependency installation failed."
        case .build: return "The build command failed."
        case .test: return "The test command failed."
        case .other: return "A command failed."
        }
    }
}
