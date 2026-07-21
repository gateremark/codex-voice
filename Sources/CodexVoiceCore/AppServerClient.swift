import Foundation

public actor AppServerClient {
    private enum State: Equatable {
        case stopped
        case running
        case initialized
        case stopping
    }

    public nonisolated var events: AsyncStream<CodexEvent> { eventStream }
    public nonisolated var serverRequests: AsyncStream<PendingServerRequest> { serverRequestStream }
    public nonisolated var wireRecords: AsyncStream<CodexWireRecord> { wireRecordStream }

    private nonisolated let eventStream: AsyncStream<CodexEvent>
    private nonisolated let serverRequestStream: AsyncStream<PendingServerRequest>
    private nonisolated let wireRecordStream: AsyncStream<CodexWireRecord>
    private let eventContinuation: AsyncStream<CodexEvent>.Continuation
    private let serverRequestContinuation: AsyncStream<PendingServerRequest>.Continuation
    private let wireRecordContinuation: AsyncStream<CodexWireRecord>.Continuation

    private let runtime: CodexRuntime
    private let environment: [String: String]
    private var state: State = .stopped
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutHandle: FileHandle?
    private var stderrHandle: FileHandle?
    private var stdoutTask: Task<Void, Never>?
    private var stderrTask: Task<Void, Never>?
    private var stderrTail = ""
    private var wireRecordBuffer: [CodexWireRecord] = []
    private var nextRequestID: Int64 = 1
    private var pendingResponses: [RPCID: CheckedContinuation<JSONValue, Error>] = [:]
    private var pendingServerRequests: [RPCID: PendingServerRequest] = [:]
    private var completionWaiters: [String: [CheckedContinuation<TurnOutcome, Error>]] = [:]
    private var completedOutcomes: [String: TurnOutcome] = [:]
    private var finalMessages: [String: String] = [:]
    private var fallbackMessages: [String: String] = [:]

    public init(
        runtime: CodexRuntime,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.runtime = runtime
        self.environment = environment

        var eventContinuation: AsyncStream<CodexEvent>.Continuation!
        self.eventStream = AsyncStream(bufferingPolicy: .bufferingNewest(2_000)) {
            eventContinuation = $0
        }
        self.eventContinuation = eventContinuation

        var serverRequestContinuation: AsyncStream<PendingServerRequest>.Continuation!
        self.serverRequestStream = AsyncStream(bufferingPolicy: .bufferingNewest(100)) {
            serverRequestContinuation = $0
        }
        self.serverRequestContinuation = serverRequestContinuation

        var wireRecordContinuation: AsyncStream<CodexWireRecord>.Continuation!
        self.wireRecordStream = AsyncStream(bufferingPolicy: .bufferingNewest(5_000)) {
            wireRecordContinuation = $0
        }
        self.wireRecordContinuation = wireRecordContinuation
    }

    deinit {
        stdoutTask?.cancel()
        stderrTask?.cancel()
        stdoutHandle?.readabilityHandler = nil
        stderrHandle?.readabilityHandler = nil
        if let process, process.isRunning {
            process.terminate()
        }
        eventContinuation.finish()
        serverRequestContinuation.finish()
        wireRecordContinuation.finish()
    }

    public func initialize() async throws -> InitializeInfo {
        switch state {
        case .stopped:
            try startProcess()
        case .running:
            break
        case .initialized:
            throw CodexClientError.invalidState("initialize may be sent only once per connection")
        case .stopping:
            throw CodexClientError.invalidState("App Server is stopping")
        }

        let result = try await sendRequest(
            method: "initialize",
            params: .object([
                "clientInfo": .object([
                    "name": .string("codexvoice"),
                    "title": .string("Codex Voice"),
                    "version": .string("0.1.0")
                ]),
                "capabilities": .object([
                    "experimentalApi": .bool(false),
                    "requestAttestation": .bool(false),
                    "mcpServerOpenaiFormElicitation": .bool(false),
                    "optOutNotificationMethods": .null
                ])
            ])
        )

        try sendNotification(method: "initialized", params: nil)
        state = .initialized

        return InitializeInfo(
            userAgent: result["userAgent"]?.stringValue,
            codexHome: result["codexHome"]?.stringValue,
            platformFamily: result["platformFamily"]?.stringValue,
            platformOS: result["platformOs"]?.stringValue
        )
    }

    public func startThread(
        cwd: String,
        approvalPolicy: String = "on-request",
        sandbox: String = "workspace-write",
        ephemeral: Bool = false
    ) async throws -> ThreadHandle {
        try requireInitialized()
        let result = try await sendRequest(
            method: "thread/start",
            params: .object([
                "cwd": .string(cwd),
                "approvalPolicy": .string(approvalPolicy),
                "sandbox": .string(sandbox),
                "ephemeral": .bool(ephemeral),
                "serviceName": .string("codexvoice")
            ])
        )

        guard let thread = result["thread"], let id = thread["id"]?.stringValue else {
            throw CodexClientError.missingField("result.thread.id")
        }
        return ThreadHandle(id: id, sessionID: thread["sessionId"]?.stringValue)
    }

    public func readAccount(refreshToken: Bool = false) async throws -> AccountStatus {
        try requireInitialized()
        let result = try await sendRequest(
            method: "account/read",
            params: .object(["refreshToken": .bool(refreshToken)])
        )
        return AccountStatus(
            requiresOpenAIAuth: result["requiresOpenaiAuth"]?.boolValue ?? true,
            accountType: result["account"]?["type"]?.stringValue,
            planType: result["account"]?["planType"]?.stringValue
        )
    }

    public func resumeThread(id: String) async throws -> ThreadHandle {
        try requireInitialized()
        let result = try await sendRequest(
            method: "thread/resume",
            params: .object(["threadId": .string(id)])
        )
        guard let thread = result["thread"], let threadID = thread["id"]?.stringValue else {
            throw CodexClientError.missingField("result.thread.id")
        }
        return ThreadHandle(id: threadID, sessionID: thread["sessionId"]?.stringValue)
    }

    public func startTurn(
        threadID: String,
        text: String,
        configuration: TurnConfiguration = TurnConfiguration()
    ) async throws -> TurnHandle {
        try await startTurn(
            threadID: threadID,
            inputs: [.textInput(text)],
            configuration: configuration
        )
    }

    public func startTurn(
        threadID: String,
        inputs: [JSONValue],
        configuration: TurnConfiguration = TurnConfiguration()
    ) async throws -> TurnHandle {
        try requireInitialized()
        var params = configuration.params
        params["threadId"] = .string(threadID)
        params["input"] = .array(inputs)

        let result = try await sendRequest(method: "turn/start", params: .object(params))
        guard let turnID = result["turn"]?["id"]?.stringValue else {
            throw CodexClientError.missingField("result.turn.id")
        }
        return TurnHandle(id: turnID, threadID: threadID)
    }

    public func steer(threadID: String, turnID: String, text: String) async throws {
        try requireInitialized()
        _ = try await sendRequest(
            method: "turn/steer",
            params: .object([
                "threadId": .string(threadID),
                "expectedTurnId": .string(turnID),
                "input": .array([.textInput(text)])
            ])
        )
    }

    public func interrupt(threadID: String, turnID: String) async throws {
        try requireInitialized()
        _ = try await sendRequest(
            method: "turn/interrupt",
            params: .object([
                "threadId": .string(threadID),
                "turnId": .string(turnID)
            ])
        )
    }

    public func listApps(threadID: String? = nil, forceRefetch: Bool = false) async throws -> [AppInfo] {
        try requireInitialized()
        var params: [String: JSONValue] = [
            "cursor": .null,
            "limit": .integer(100),
            "forceRefetch": .bool(forceRefetch)
        ]
        if let threadID {
            params["threadId"] = .string(threadID)
        }

        let result = try await sendRequest(method: "app/list", params: .object(params))
        return result["data"]?.arrayValue?.compactMap { value in
            guard
                let id = value["id"]?.stringValue,
                let name = value["name"]?.stringValue
            else { return nil }
            return AppInfo(
                id: id,
                name: name,
                isAccessible: value["isAccessible"]?.boolValue ?? false,
                isEnabled: value["isEnabled"]?.boolValue ?? false
            )
        } ?? []
    }

    public func waitForTurnCompletion(turnID: String) async throws -> TurnOutcome {
        if let outcome = completedOutcomes.removeValue(forKey: turnID) {
            return outcome
        }

        return try await withCheckedThrowingContinuation { continuation in
            completionWaiters[turnID, default: []].append(continuation)
        }
    }

    public func respond(to requestID: RPCID, result: JSONValue) throws {
        guard pendingServerRequests.removeValue(forKey: requestID) != nil else {
            throw CodexClientError.invalidState("No pending server request with id \(requestID)")
        }
        try write(OutboundResult(id: requestID, result: result))
    }

    public func respondToSimpleApproval(requestID: RPCID, decision: String) throws {
        try respond(
            to: requestID,
            result: .object(["decision": .string(decision)])
        )
    }

    public func wireRecordSnapshot() -> [CodexWireRecord] {
        wireRecordBuffer
    }

    public func rejectUnsupportedServerRequest(_ requestID: RPCID) throws {
        guard pendingServerRequests.removeValue(forKey: requestID) != nil else {
            return
        }
        try write(OutboundError(
            id: requestID,
            error: RPCError(code: -32601, message: "Unsupported server request", data: nil)
        ))
    }

    public func stop() {
        guard state != .stopped else { return }
        state = .stopping
        stdoutTask?.cancel()
        stderrTask?.cancel()
        stdoutTask = nil
        stderrTask = nil
        stdoutHandle?.readabilityHandler = nil
        stderrHandle?.readabilityHandler = nil
        stdinHandle?.closeFile()
        if let process, process.isRunning {
            process.terminate()
        }
        failAllPending(with: CodexClientError.transportClosed)
        self.process = nil
        self.stdinHandle = nil
        self.stdoutHandle = nil
        self.stderrHandle = nil
        self.state = .stopped
    }

    private func startProcess() throws {
        guard state == .stopped else {
            throw CodexClientError.processAlreadyRunning
        }

        let process = Process()
        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        process.executableURL = runtime.executableURL
        process.arguments = ["app-server", "--listen", "stdio://"]
        process.environment = environment
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr

        do {
            try process.run()
        } catch {
            throw CodexClientError.processTerminated(-1, error.localizedDescription)
        }

        self.process = process
        self.stdinHandle = stdin.fileHandleForWriting
        self.stdoutHandle = stdout.fileHandleForReading
        self.stderrHandle = stderr.fileHandleForReading
        self.stderrTail = ""
        self.state = .running

        let stdoutHandle = stdout.fileHandleForReading
        let client = self
        var stdoutContinuationStorage: AsyncStream<Data>.Continuation!
        let stdoutChunks = AsyncStream<Data>(bufferingPolicy: .unbounded) {
            stdoutContinuationStorage = $0
        }
        let stdoutContinuation = stdoutContinuationStorage!
        stdoutHandle.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                stdoutContinuation.finish()
            } else {
                stdoutContinuation.yield(data)
            }
        }
        stdoutTask = Task.detached(priority: .userInitiated) {
            await Self.readLines(from: stdoutChunks) { line in
                await client.handleInboundLine(line)
            }
            await client.handleTransportEOF()
        }

        let stderrHandle = stderr.fileHandleForReading
        var stderrContinuationStorage: AsyncStream<Data>.Continuation!
        let stderrChunks = AsyncStream<Data>(bufferingPolicy: .unbounded) {
            stderrContinuationStorage = $0
        }
        let stderrContinuation = stderrContinuationStorage!
        stderrHandle.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                stderrContinuation.finish()
            } else {
                stderrContinuation.yield(data)
            }
        }
        stderrTask = Task.detached(priority: .utility) {
            await Self.readLines(from: stderrChunks) { line in
                await client.handleStderrLine(line)
            }
        }

        process.terminationHandler = { [weak self] terminatedProcess in
            Task {
                await self?.handleProcessTermination(status: terminatedProcess.terminationStatus)
            }
        }
    }

    private nonisolated static func readLines(
        from chunks: AsyncStream<Data>,
        onLine: @escaping @Sendable (String) async -> Void
    ) async {
        var buffer = Data()

        for await chunk in chunks {
            if Task.isCancelled { break }
            buffer.append(chunk)

            while let newlineIndex = buffer.firstIndex(of: 0x0A) {
                let lineData = Data(buffer[..<newlineIndex])
                buffer.removeSubrange(...newlineIndex)
                let line = String(decoding: lineData, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !line.isEmpty {
                    await onLine(line)
                }
            }
        }

        if !buffer.isEmpty {
            let line = String(decoding: buffer, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.isEmpty {
                await onLine(line)
            }
        }
    }

    private func sendRequest(method: String, params: JSONValue) async throws -> JSONValue {
        guard state == .running || state == .initialized else {
            throw CodexClientError.processNotRunning
        }

        let id = RPCID.integer(nextRequestID)
        nextRequestID += 1
        let request = OutboundRequest(method: method, id: id, params: params)

        return try await withCheckedThrowingContinuation { continuation in
            pendingResponses[id] = continuation
            do {
                try write(request)
            } catch {
                pendingResponses.removeValue(forKey: id)
                continuation.resume(throwing: error)
            }
        }
    }

    private func sendNotification(method: String, params: JSONValue?) throws {
        try write(OutboundNotification(method: method, params: params))
    }

    private func write<T: Encodable>(_ message: T) throws {
        guard let stdinHandle else {
            throw CodexClientError.processNotRunning
        }
        var data = try JSONEncoder().encode(message)
        let line = String(decoding: data, as: UTF8.self)
        data.append(0x0A)
        recordWire(CodexWireRecord(direction: .outbound, rawLine: line))
        try stdinHandle.write(contentsOf: data)
    }

    private func handleInboundLine(_ line: String) {
        recordWire(CodexWireRecord(direction: .inbound, rawLine: line))

        let envelope: InboundEnvelope
        do {
            envelope = try JSONDecoder().decode(InboundEnvelope.self, from: Data(line.utf8))
        } catch {
            let event = CodexEvent(
                kind: .transport,
                method: "protocol/decodeError",
                params: .object(["message": .string(error.localizedDescription)]),
                rawJSON: line
            )
            eventContinuation.yield(event)
            return
        }

        if let id = envelope.id, envelope.method == nil {
            guard let continuation = pendingResponses.removeValue(forKey: id) else { return }
            if let error = envelope.error {
                continuation.resume(throwing: error)
            } else {
                continuation.resume(returning: envelope.result ?? .null)
            }
            return
        }

        guard let method = envelope.method else { return }
        let params = envelope.params ?? .object([:])
        let threadID = params["threadId"]?.stringValue
        let turnID = params["turnId"]?.stringValue ?? params["turn"]?["id"]?.stringValue
        let itemID = params["itemId"]?.stringValue ?? params["item"]?["id"]?.stringValue

        if let id = envelope.id {
            let request = PendingServerRequest(id: id, method: method, params: params)
            pendingServerRequests[id] = request
            serverRequestContinuation.yield(request)
            eventContinuation.yield(CodexEvent(
                kind: .serverRequest,
                method: method,
                requestID: id,
                threadID: threadID,
                turnID: turnID,
                itemID: itemID,
                params: params,
                rawJSON: line
            ))
            return
        }

        reduceNotification(method: method, params: params)
        eventContinuation.yield(CodexEvent(
            kind: .notification,
            method: method,
            threadID: threadID,
            turnID: turnID,
            itemID: itemID,
            params: params,
            rawJSON: line
        ))
    }

    private func reduceNotification(method: String, params: JSONValue) {
        switch method {
        case "item/completed":
            guard
                let turnID = params["turnId"]?.stringValue,
                let item = params["item"],
                item["type"]?.stringValue == "agentMessage",
                let text = item["text"]?.stringValue,
                !text.isEmpty
            else { return }

            fallbackMessages[turnID] = text
            if item["phase"]?.stringValue == "final_answer" {
                finalMessages[turnID] = text
            }

        case "turn/completed":
            guard
                let threadID = params["threadId"]?.stringValue,
                let turn = params["turn"],
                let turnID = turn["id"]?.stringValue,
                let statusText = turn["status"]?.stringValue,
                let status = TurnTerminalStatus(rawValue: statusText)
            else { return }

            let outcome = TurnOutcome(
                threadID: threadID,
                turnID: turnID,
                status: status,
                finalMessage: finalMessages.removeValue(forKey: turnID)
                    ?? fallbackMessages.removeValue(forKey: turnID),
                errorMessage: turn["error"]?["message"]?.stringValue
            )
            if let waiters = completionWaiters.removeValue(forKey: turnID), !waiters.isEmpty {
                waiters.forEach { $0.resume(returning: outcome) }
            } else {
                completedOutcomes[turnID] = outcome
            }

        case "serverRequest/resolved":
            if let requestIDValue = params["requestId"] {
                if let integer = requestIDValue.intValue {
                    pendingServerRequests.removeValue(forKey: .integer(integer))
                } else if let string = requestIDValue.stringValue {
                    pendingServerRequests.removeValue(forKey: .string(string))
                }
            }

        default:
            break
        }
    }

    private func handleStderrLine(_ line: String) {
        stderrTail += line + "\n"
        if stderrTail.utf8.count > 16_384 {
            stderrTail = String(stderrTail.suffix(12_000))
        }
        wireRecordContinuation.yield(CodexWireRecord(direction: .stderr, rawLine: line))
    }

    private func handleTransportEOF() {
        guard state != .stopping && state != .stopped else { return }
        failAllPending(with: CodexClientError.transportClosed)
    }

    private func handleProcessTermination(status: Int32) {
        let wasStopping = state == .stopping || state == .stopped
        state = .stopped
        process = nil
        stdinHandle = nil
        stdoutHandle?.readabilityHandler = nil
        stderrHandle?.readabilityHandler = nil
        stdoutHandle = nil
        stderrHandle = nil
        if !wasStopping {
            failAllPending(with: CodexClientError.processTerminated(status, stderrTail))
        }
    }

    private func failAllPending(with error: Error) {
        let responses = pendingResponses.values
        pendingResponses.removeAll()
        responses.forEach { $0.resume(throwing: error) }

        let turnWaiters = completionWaiters.values.flatMap { $0 }
        completionWaiters.removeAll()
        turnWaiters.forEach { $0.resume(throwing: error) }
    }

    private func requireInitialized() throws {
        guard state == .initialized else {
            throw CodexClientError.invalidState("initialize and initialized must complete first")
        }
    }

    private func recordWire(_ record: CodexWireRecord) {
        wireRecordBuffer.append(record)
        if wireRecordBuffer.count > 5_000 {
            wireRecordBuffer.removeFirst(wireRecordBuffer.count - 5_000)
        }
        wireRecordContinuation.yield(record)
    }
}
