import Foundation

public struct CodexRuntime: Equatable, Sendable {
    public let executableURL: URL
    public let version: String

    public init(executableURL: URL, version: String) {
        self.executableURL = executableURL
        self.version = version
    }
}

public struct CodexRuntimeLocator {
    public static let pinnedVersion = "codex-cli 0.145.0-alpha.27"

    public let environment: [String: String]
    public let fileManager: FileManager

    public init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) {
        self.environment = environment
        self.fileManager = fileManager
    }

    public func locate() throws -> CodexRuntime {
        let candidates = candidatePaths()
        guard let path = candidates.first(where: fileManager.fileExists(atPath:)) else {
            throw CodexClientError.runtimeNotFound(candidates)
        }
        guard fileManager.isExecutableFile(atPath: path) else {
            throw CodexClientError.runtimeNotExecutable(path)
        }

        let executableURL = URL(fileURLWithPath: path)
        let version = try readVersion(executableURL: executableURL)
        return CodexRuntime(executableURL: executableURL, version: version)
    }

    public func candidatePaths() -> [String] {
        var paths: [String] = []
        if let explicitPath = environment["CODEXVOICE_CODEX_PATH"], !explicitPath.isEmpty {
            paths.append(explicitPath)
        }

        paths.append(contentsOf: [
            "/Applications/ChatGPT.app/Contents/Resources/codex",
            "/Applications/Codex.app/Contents/Resources/codex",
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex"
        ])

        if let path = environment["PATH"] {
            paths.append(contentsOf: path
                .split(separator: ":")
                .map { String($0) + "/codex" })
        }

        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted }
    }

    private func readVersion(executableURL: URL) throws -> String {
        let process = Process()
        let stdout = Pipe()
        let stderr = Pipe()
        process.executableURL = executableURL
        process.arguments = ["--version"]
        process.standardOutput = stdout
        process.standardError = stderr

        do {
            try process.run()
        } catch {
            throw CodexClientError.runtimeVersionFailed(error.localizedDescription)
        }

        process.waitUntilExit()
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        let errorOutput = stderr.fileHandleForReading.readDataToEndOfFile()
        let version = String(decoding: output, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard process.terminationStatus == 0, !version.isEmpty else {
            let details = String(decoding: errorOutput, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw CodexClientError.runtimeVersionFailed(details)
        }
        return version
    }
}
