import Foundation

/// Persists the App Server conversation selected for each workspace root.
///
/// The registry is storage-agnostic: callers can serialize `entries` in
/// UserDefaults, a file, or another local store. Workspace keys are always
/// canonical absolute paths so spelling differences such as `..`, `~`, or a
/// symbolic-link alias address the same conversation.
public struct WorkspaceThreadRegistry: Codable, Equatable, Sendable {
    public private(set) var entries: [String: String]

    private enum CodingKeys: String, CodingKey {
        case entries
    }

    public init(entries: [String: String] = [:]) {
        self.entries = [:]

        for (workspacePath, threadID) in entries {
            guard
                let canonicalPath = Self.canonicalWorkspacePath(workspacePath),
                let normalizedThreadID = Self.normalizedThreadID(threadID)
            else {
                continue
            }

            self.entries[canonicalPath] = normalizedThreadID
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedEntries = try container.decodeIfPresent(
            [String: String].self,
            forKey: .entries
        ) ?? [:]
        self.init(entries: decodedEntries)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(entries, forKey: .entries)
    }

    public func threadID(for workspacePath: String) -> String? {
        guard let canonicalPath = Self.canonicalWorkspacePath(workspacePath) else {
            return nil
        }

        return entries[canonicalPath]
    }

    public mutating func setThreadID(
        _ threadID: String,
        for workspacePath: String
    ) {
        guard let canonicalPath = Self.canonicalWorkspacePath(workspacePath) else {
            return
        }

        guard let normalizedThreadID = Self.normalizedThreadID(threadID) else {
            entries.removeValue(forKey: canonicalPath)
            return
        }

        entries[canonicalPath] = normalizedThreadID
    }

    public mutating func removeThreadID(for workspacePath: String) {
        guard let canonicalPath = Self.canonicalWorkspacePath(workspacePath) else {
            return
        }

        entries.removeValue(forKey: canonicalPath)
    }

    public static func canonicalWorkspacePath(_ path: String) -> String? {
        let trimmedPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPath.isEmpty else {
            return nil
        }

        let expandedPath = NSString(string: trimmedPath).expandingTildeInPath
        return URL(fileURLWithPath: expandedPath, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
    }

    private static func normalizedThreadID(_ threadID: String) -> String? {
        let trimmedThreadID = threadID.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedThreadID.isEmpty ? nil : trimmedThreadID
    }
}
