import CodexVoiceCore
import Darwin
import Foundation

private struct ProbeOptions {
    var cwd = FileManager.default.currentDirectoryPath
    var prompt = "Reply with exactly CODEXVOICE_APP_SERVER_OK and do not use tools."
    var listApps = false
    var appName: String?
    var tracePath: String?

    static func parse(_ arguments: [String]) throws -> ProbeOptions {
        var result = ProbeOptions()
        var index = 0

        while index < arguments.count {
            switch arguments[index] {
            case "--cwd":
                index += 1
                guard index < arguments.count else { throw ProbeError.missingValue("--cwd") }
                result.cwd = arguments[index]
            case "--prompt":
                index += 1
                guard index < arguments.count else { throw ProbeError.missingValue("--prompt") }
                result.prompt = arguments[index]
            case "--list-apps":
                result.listApps = true
            case "--app":
                index += 1
                guard index < arguments.count else { throw ProbeError.missingValue("--app") }
                result.appName = arguments[index]
            case "--trace":
                index += 1
                guard index < arguments.count else { throw ProbeError.missingValue("--trace") }
                result.tracePath = arguments[index]
            case "--help", "-h":
                printUsage()
                Foundation.exit(EXIT_SUCCESS)
            default:
                throw ProbeError.unknownArgument(arguments[index])
            }
            index += 1
        }
        return result
    }
}

private enum ProbeError: Error, CustomStringConvertible {
    case missingValue(String)
    case unknownArgument(String)
    case timedOut
    case failedTurn(String)

    var description: String {
        switch self {
        case .missingValue(let option): return "Missing value for \(option)"
        case .unknownArgument(let argument): return "Unknown argument: \(argument)"
        case .timedOut: return "The App Server turn timed out"
        case .failedTurn(let message): return message
        }
    }
}

private func printUsage() {
    print("""
    Usage: codexvoice-probe [--cwd PATH] [--prompt TEXT] [--list-apps]
                            [--app NAME] [--trace PATH]

    Runs the text-only Codex App Server vertical-slice proof.
    """)
}

private func appSlug(_ name: String) -> String {
    name.lowercased()
        .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        .map(String.init)
        .joined(separator: "-")
}

private func withTimeout<T>(
    seconds: UInt64,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            throw ProbeError.timedOut
        }
        guard let result = try await group.next() else { throw ProbeError.timedOut }
        group.cancelAll()
        return result
    }
}

@main
private struct CodexVoiceProbe {
    static func main() async {
        setbuf(stdout, nil)
        setbuf(stderr, nil)

        do {
            let options = try ProbeOptions.parse(Array(CommandLine.arguments.dropFirst()))
            let runtime = try CodexRuntimeLocator().locate()
            print("runtime: \(runtime.executableURL.path)")
            print("version: \(runtime.version)")
            if runtime.version != CodexRuntimeLocator.pinnedVersion {
                print("warning: generated schema is pinned to \(CodexRuntimeLocator.pinnedVersion)")
            }

            let client = AppServerClient(runtime: runtime)
            let eventTask = Task {
                for await event in client.events {
                    switch event.method {
                    case "turn/started", "item/started", "item/completed", "turn/completed", "error":
                        print("event: \(event.method)")
                    default:
                        break
                    }
                }
            }
            defer { eventTask.cancel() }

            let initialized = try await withTimeout(seconds: 20) {
                try await client.initialize()
            }
            print("initialized: \(initialized.userAgent ?? "unknown user agent")")

            let account = try await withTimeout(seconds: 20) {
                try await client.readAccount()
            }
            guard account.isAuthenticated else {
                throw ProbeError.failedTurn("Codex requires an authenticated account")
            }
            print("account: \(account.accountType ?? "managed")")

            let thread = try await withTimeout(seconds: 30) {
                try await client.startThread(cwd: options.cwd)
            }
            print("thread: \(thread.id)")

            var apps: [AppInfo] = []
            if options.listApps || options.appName != nil {
                apps = try await withTimeout(seconds: 60) {
                    try await client.listApps(threadID: thread.id, forceRefetch: false)
                }
            }

            if options.listApps {
                let available = apps.filter { $0.isAccessible && $0.isEnabled }
                print("apps: \(available.count) accessible and enabled")
                for app in available.sorted(by: { $0.name < $1.name }) {
                    print("  - \(app.name)")
                }
            }

            let configuration = TurnConfiguration(
                cwd: options.cwd,
                approvalPolicy: "on-request",
                sandbox: .readOnly(networkAccess: false)
            )
            let inputs: [JSONValue]
            if let appName = options.appName {
                guard let app = apps.first(where: {
                    $0.name.caseInsensitiveCompare(appName) == .orderedSame
                        && $0.isAccessible
                        && $0.isEnabled
                }) else {
                    throw ProbeError.failedTurn("The requested app is not accessible and enabled: \(appName)")
                }
                inputs = [
                    .textInput("$\(appSlug(app.name)) \(options.prompt)"),
                    .object([
                        "type": .string("mention"),
                        "name": .string(app.name),
                        "path": .string("app://\(app.id)")
                    ])
                ]
            } else {
                inputs = [.textInput(options.prompt)]
            }

            let turn = try await withTimeout(seconds: 30) {
                try await client.startTurn(
                    threadID: thread.id,
                    inputs: inputs,
                    configuration: configuration
                )
            }
            print("turn: \(turn.id)")

            let outcome = try await withTimeout(seconds: 180) {
                try await client.waitForTurnCompletion(turnID: turn.id)
            }
            print("status: \(outcome.status.rawValue)")
            if let finalMessage = outcome.finalMessage {
                print("final: \(finalMessage)")
            }
            if outcome.status == .failed {
                throw ProbeError.failedTurn(outcome.errorMessage ?? "Codex turn failed")
            }

            if let tracePath = options.tracePath {
                let records = await client.wireRecordSnapshot()
                let traceURL = URL(fileURLWithPath: tracePath)
                try TraceExporter.writeRedactedJSONL(records, to: traceURL)
                print("trace: \(traceURL.path)")
            }

            await client.stop()
        } catch {
            fputs("codexvoice-probe: \(error)\n", stderr)
            Foundation.exit(EXIT_FAILURE)
        }
    }
}
