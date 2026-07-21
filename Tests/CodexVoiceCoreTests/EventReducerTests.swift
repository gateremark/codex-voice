import XCTest
@testable import CodexVoiceCore

final class EventReducerTests: XCTestCase {
    func testAgentAndDialoguePhasesRemainOrthogonalAcrossApproval() {
        var reducer = EventReducer()
        let started = event(
            method: "turn/started",
            threadID: "thread-1",
            turnID: "turn-1",
            params: [
                "threadId": .string("thread-1"),
                "turn": .object([
                    "id": .string("turn-1"),
                    "status": .string("inProgress")
                ])
            ]
        )

        let startTrace = reducer.reduce(started)
        XCTAssertEqual(reducer.state.agentPhase, .working)
        XCTAssertEqual(reducer.state.dialoguePhase, .progress)
        XCTAssertEqual(startTrace.first?.sourceEventID, started.id)
        XCTAssertEqual(startTrace.first?.sourceMethod, "turn/started")
        XCTAssertEqual(startTrace.first?.spokenText, "I've started working on that.")

        let approvalID = RPCID.integer(42)
        let approval = event(
            kind: .serverRequest,
            method: "item/commandExecution/requestApproval",
            requestID: approvalID,
            threadID: "thread-1",
            turnID: "turn-1",
            itemID: "command-1",
            params: [
                "threadId": .string("thread-1"),
                "turnId": .string("turn-1"),
                "itemId": .string("command-1")
            ]
        )

        let approvalTrace = reducer.reduce(approval)
        XCTAssertEqual(reducer.state.agentPhase, .awaitingApproval)
        XCTAssertEqual(reducer.state.dialoguePhase, .approval)
        XCTAssertEqual(reducer.state.pendingApprovalRequestIDs, [approvalID])
        XCTAssertEqual(
            approvalTrace.first?.spokenText,
            "I need your approval before I run a command."
        )

        let resolved = event(
            method: "serverRequest/resolved",
            threadID: "thread-1",
            params: [
                "threadId": .string("thread-1"),
                "requestId": .integer(42)
            ]
        )

        XCTAssertTrue(reducer.reduce(resolved).isEmpty)
        XCTAssertEqual(reducer.state.agentPhase, .working)
        XCTAssertEqual(reducer.state.dialoguePhase, .silent)
        XCTAssertTrue(reducer.state.pendingApprovalRequestIDs.isEmpty)
    }

    func testCommandNarrationRequiresExitCodeAndNeverSpeaksTerminalOutput() {
        var reducer = workingReducer()
        let started = itemEvent(
            method: "item/started",
            itemID: "command-1",
            item: [
                "type": .string("commandExecution"),
                "id": .string("command-1"),
                "command": .string("npm run build -- --mode production"),
                "status": .string("inProgress")
            ]
        )

        let startedTrace = reducer.reduce(started)
        XCTAssertEqual(startedTrace.first?.spokenText, "I'm verifying the project build.")
        XCTAssertFalse(startedTrace.first?.spokenText.contains("npm") ?? true)

        let output = event(
            method: "item/commandExecution/outputDelta",
            threadID: "thread-1",
            turnID: "turn-1",
            itemID: "command-1",
            params: [
                "threadId": .string("thread-1"),
                "turnId": .string("turn-1"),
                "itemId": .string("command-1"),
                "delta": .string("SECRET_TOKEN=do-not-speak")
            ]
        )
        XCTAssertTrue(reducer.reduce(output).isEmpty)

        let failed = itemEvent(
            method: "item/completed",
            itemID: "command-1",
            item: [
                "type": .string("commandExecution"),
                "id": .string("command-1"),
                "command": .string("npm run build -- --mode production"),
                "status": .string("completed"),
                "exitCode": .integer(1),
                "aggregatedOutput": .string("SECRET_TOKEN=do-not-speak")
            ]
        )

        let failedTrace = reducer.reduce(failed)
        XCTAssertEqual(failedTrace.first?.spokenText, "The build command failed.")
        XCTAssertFalse(failedTrace.first?.spokenText.contains("SECRET_TOKEN") ?? true)
        XCTAssertEqual(reducer.state.items["command-1"]?.verifiedSuccess, false)
        XCTAssertEqual(reducer.state.agentPhase, .working)

        let noExitCode = itemEvent(
            method: "item/completed",
            itemID: "command-2",
            item: [
                "type": .string("commandExecution"),
                "id": .string("command-2"),
                "command": .string("swift test"),
                "status": .string("completed"),
                "exitCode": .null
            ]
        )
        XCTAssertTrue(reducer.reduce(noExitCode).isEmpty)
        XCTAssertEqual(reducer.state.items["command-2"]?.verifiedSuccess, false)

        let succeeded = itemEvent(
            method: "item/completed",
            itemID: "command-3",
            item: [
                "type": .string("commandExecution"),
                "id": .string("command-3"),
                "command": .string("swift test"),
                "status": .string("completed"),
                "exitCode": .integer(0)
            ]
        )
        XCTAssertEqual(
            reducer.reduce(succeeded).first?.spokenText,
            "The tests completed successfully."
        )
        XCTAssertEqual(reducer.state.items["command-3"]?.verifiedSuccess, true)
    }

    func testFileChangeNarrationDistinguishesProposedFromApplied() {
        var reducer = workingReducer()
        let proposed = itemEvent(
            method: "item/started",
            itemID: "files-1",
            item: [
                "type": .string("fileChange"),
                "id": .string("files-1"),
                "status": .string("inProgress"),
                "changes": .array([
                    .object(["path": .string("index.html")])
                ])
            ]
        )

        let proposedText = reducer.reduce(proposed).first?.spokenText
        XCTAssertEqual(proposedText, "I'm preparing the file changes.")
        XCTAssertFalse(proposedText?.contains("applied") ?? true)

        let applied = itemEvent(
            method: "item/completed",
            itemID: "files-1",
            item: [
                "type": .string("fileChange"),
                "id": .string("files-1"),
                "status": .string("completed"),
                "changes": .array([
                    .object(["path": .string("index.html")]),
                    .object(["path": .string("styles.css")]),
                    .object(["path": .string("styles.css")])
                ])
            ]
        )

        XCTAssertEqual(
            reducer.reduce(applied).first?.spokenText,
            "I applied changes to 2 files."
        )
        XCTAssertEqual(reducer.state.items["files-1"]?.affectedFileCount, 2)
        XCTAssertEqual(reducer.state.items["files-1"]?.verifiedSuccess, true)
        XCTAssertEqual(reducer.state.agentPhase, .working)
    }

    func testMCPNarrationUsesLifecycleButNotArgumentsOrResults() {
        var reducer = workingReducer()
        let started = itemEvent(
            method: "item/started",
            itemID: "mcp-1",
            item: [
                "type": .string("mcpToolCall"),
                "id": .string("mcp-1"),
                "tool": .string("search_events"),
                "status": .string("inProgress"),
                "arguments": .object(["query": .string("Private meeting title")]),
                "appContext": .object(["appName": .string("Google Calendar")])
            ]
        )

        let startedText = reducer.reduce(started).first?.spokenText
        XCTAssertEqual(startedText, "I'm checking Google Calendar.")
        XCTAssertFalse(startedText?.contains("Private meeting") ?? true)

        let completed = itemEvent(
            method: "item/completed",
            itemID: "mcp-1",
            item: [
                "type": .string("mcpToolCall"),
                "id": .string("mcp-1"),
                "tool": .string("search_events"),
                "status": .string("completed"),
                "appContext": .object(["appName": .string("Google Calendar")]),
                "result": .object(["content": .string("Private meeting title")]),
                "error": .null
            ]
        )

        let completedText = reducer.reduce(completed).first?.spokenText
        XCTAssertEqual(completedText, "Google Calendar completed the request.")
        XCTAssertFalse(completedText?.contains("Private meeting") ?? true)
        XCTAssertEqual(reducer.state.items["mcp-1"]?.verifiedSuccess, true)

        let ambiguous = itemEvent(
            method: "item/completed",
            itemID: "mcp-2",
            item: [
                "type": .string("mcpToolCall"),
                "id": .string("mcp-2"),
                "tool": .string("search_events"),
                "status": .string("completed"),
                "appContext": .object(["appName": .string("Google Calendar")]),
                "result": .null,
                "error": .null
            ]
        )
        XCTAssertTrue(reducer.reduce(ambiguous).isEmpty)
        XCTAssertEqual(reducer.state.items["mcp-2"]?.verifiedSuccess, false)
    }

    func testFinalAnswerWaitsForTerminalTurnAndTechnicalBlocksAreNotSpoken() {
        var reducer = workingReducer()

        let reasoning = event(
            method: "item/reasoning/textDelta",
            threadID: "thread-1",
            turnID: "turn-1",
            itemID: "reasoning-1",
            params: [
                "threadId": .string("thread-1"),
                "turnId": .string("turn-1"),
                "itemId": .string("reasoning-1"),
                "delta": .string("raw hidden reasoning")
            ]
        )
        XCTAssertTrue(reducer.reduce(reasoning).isEmpty)

        let commentary = itemEvent(
            method: "item/completed",
            itemID: "message-1",
            item: [
                "type": .string("agentMessage"),
                "id": .string("message-1"),
                "phase": .string("commentary"),
                "text": .string("I'm checking the project.\n```sh\nSECRET_OUTPUT\n```")
            ]
        )
        XCTAssertEqual(
            reducer.reduce(commentary).first?.spokenText,
            "I'm checking the project."
        )

        let finalMessage = itemEvent(
            method: "item/completed",
            itemID: "message-2",
            item: [
                "type": .string("agentMessage"),
                "id": .string("message-2"),
                "phase": .string("final_answer"),
                "text": .string("Done.\n```text\nRAW_TERMINAL_OUTPUT\n```\nThe verified build passed.")
            ]
        )
        XCTAssertTrue(reducer.reduce(finalMessage).isEmpty)

        let terminal = completedTurn(status: "completed")
        let terminalTrace = reducer.reduce(terminal)
        XCTAssertEqual(reducer.state.agentPhase, .completed)
        XCTAssertEqual(reducer.state.dialoguePhase, .finalResponse)
        XCTAssertEqual(
            terminalTrace.first?.spokenText,
            "Done. The verified build passed."
        )
        XCTAssertFalse(terminalTrace.first?.spokenText.contains("RAW_TERMINAL_OUTPUT") ?? true)
        XCTAssertEqual(terminalTrace.first?.sourceEventID, terminal.id)
        XCTAssertEqual(terminalTrace.first?.sourceMethod, "turn/completed")
    }

    func testInterruptedAndFailedTurnsOverrideOptimisticMessages() {
        var interruptedReducer = workingReducer()
        let optimistic = itemEvent(
            method: "item/completed",
            itemID: "message-1",
            item: [
                "type": .string("agentMessage"),
                "id": .string("message-1"),
                "phase": .string("final_answer"),
                "text": .string("Everything succeeded.")
            ]
        )
        XCTAssertTrue(interruptedReducer.reduce(optimistic).isEmpty)
        XCTAssertEqual(
            interruptedReducer.reduce(completedTurn(status: "interrupted")).first?.spokenText,
            "I stopped the active task."
        )
        XCTAssertEqual(interruptedReducer.state.agentPhase, .interrupted)
        XCTAssertNil(interruptedReducer.state.finalMessage)

        var failedReducer = workingReducer()
        let error = event(
            method: "error",
            threadID: "thread-1",
            turnID: "turn-1",
            params: [
                "threadId": .string("thread-1"),
                "turnId": .string("turn-1"),
                "willRetry": .bool(false),
                "error": .object([
                    "message": .string("Build failed: SECRET_OUTPUT_FROM_TERMINAL")
                ])
            ]
        )
        XCTAssertTrue(failedReducer.reduce(error).isEmpty)
        XCTAssertEqual(failedReducer.state.agentPhase, .working)

        let failedTrace = failedReducer.reduce(
            completedTurn(
                status: "failed",
                errorMessage: "Build failed: SECRET_OUTPUT_FROM_TERMINAL"
            )
        )
        XCTAssertEqual(failedReducer.state.agentPhase, .failed)
        XCTAssertEqual(
            failedTrace.first?.spokenText,
            "The Codex turn failed. Check the app for details."
        )
        XCTAssertFalse(failedTrace.first?.spokenText.contains("SECRET_OUTPUT") ?? true)
    }

    func testRetryableErrorIsProgressAndDuplicateEventsAreIgnored() {
        var reducer = workingReducer()
        let retry = event(
            method: "error",
            threadID: "thread-1",
            turnID: "turn-1",
            params: [
                "threadId": .string("thread-1"),
                "turnId": .string("turn-1"),
                "willRetry": .bool(true),
                "error": .object(["message": .string("private upstream details")])
            ]
        )

        let firstTrace = reducer.reduce(retry)
        XCTAssertEqual(
            firstTrace.first?.spokenText,
            "Codex hit a temporary problem and is retrying."
        )
        XCTAssertEqual(reducer.state.agentPhase, .working)
        XCTAssertTrue(reducer.reduce(retry).isEmpty)
    }

    private func workingReducer() -> EventReducer {
        var reducer = EventReducer()
        _ = reducer.reduce(event(
            method: "turn/started",
            threadID: "thread-1",
            turnID: "turn-1",
            params: [
                "threadId": .string("thread-1"),
                "turn": .object([
                    "id": .string("turn-1"),
                    "status": .string("inProgress")
                ])
            ]
        ))
        return reducer
    }

    private func itemEvent(
        method: String,
        itemID: String,
        item: [String: JSONValue]
    ) -> CodexEvent {
        event(
            method: method,
            threadID: "thread-1",
            turnID: "turn-1",
            itemID: itemID,
            params: [
                "threadId": .string("thread-1"),
                "turnId": .string("turn-1"),
                "item": .object(item)
            ]
        )
    }

    private func completedTurn(
        status: String,
        errorMessage: String? = nil
    ) -> CodexEvent {
        var turn: [String: JSONValue] = [
            "id": .string("turn-1"),
            "status": .string(status)
        ]
        if let errorMessage {
            turn["error"] = .object(["message": .string(errorMessage)])
        } else {
            turn["error"] = .null
        }
        return event(
            method: "turn/completed",
            threadID: "thread-1",
            turnID: "turn-1",
            params: [
                "threadId": .string("thread-1"),
                "turn": .object(turn)
            ]
        )
    }

    private func event(
        kind: CodexEventKind = .notification,
        method: String,
        requestID: RPCID? = nil,
        threadID: String? = nil,
        turnID: String? = nil,
        itemID: String? = nil,
        params: [String: JSONValue]
    ) -> CodexEvent {
        CodexEvent(
            kind: kind,
            method: method,
            requestID: requestID,
            threadID: threadID,
            turnID: turnID,
            itemID: itemID,
            params: .object(params),
            rawJSON: "{}"
        )
    }
}
