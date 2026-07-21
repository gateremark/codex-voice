import Foundation
import XCTest
@testable import CodexVoiceCore

final class WorkspaceThreadRegistryTests: XCTestCase {
    func testStandardizedPathsAddressTheSameWorkspace() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(
            at: workspace,
            withIntermediateDirectories: true
        )

        var registry = WorkspaceThreadRegistry()
        registry.setThreadID(
            "thread-1",
            for: workspace.appendingPathComponent("nested/..", isDirectory: true).path
        )

        XCTAssertEqual(registry.threadID(for: workspace.path), "thread-1")
        XCTAssertEqual(
            registry.entries,
            [
                try XCTUnwrap(
                    WorkspaceThreadRegistry.canonicalWorkspacePath(workspace.path)
                ): "thread-1"
            ]
        )
    }

    func testSymbolicLinkAndResolvedPathAddressTheSameWorkspace() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        let alias = root.appendingPathComponent("workspace-alias", isDirectory: true)
        try FileManager.default.createDirectory(
            at: workspace,
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            at: alias,
            withDestinationURL: workspace
        )

        var registry = WorkspaceThreadRegistry()
        registry.setThreadID("thread-through-alias", for: alias.path)

        XCTAssertEqual(
            registry.threadID(for: workspace.path),
            "thread-through-alias"
        )
        XCTAssertEqual(registry.entries.count, 1)
    }

    func testWorkspacesKeepIndependentThreadIDs() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let first = root.appendingPathComponent("first", isDirectory: true)
        let second = root.appendingPathComponent("second", isDirectory: true)
        try FileManager.default.createDirectory(
            at: first,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: second,
            withIntermediateDirectories: true
        )

        var registry = WorkspaceThreadRegistry()
        registry.setThreadID("thread-first", for: first.path)
        registry.setThreadID("thread-second", for: second.path)

        XCTAssertEqual(registry.threadID(for: first.path), "thread-first")
        XCTAssertEqual(registry.threadID(for: second.path), "thread-second")
    }

    func testSetReplacesAndRemoveClearsOnlyRequestedWorkspace() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let first = root.appendingPathComponent("first", isDirectory: true).path
        let second = root.appendingPathComponent("second", isDirectory: true).path

        var registry = WorkspaceThreadRegistry()
        registry.setThreadID("old", for: first)
        registry.setThreadID("other", for: second)
        registry.setThreadID("replacement", for: first)

        XCTAssertEqual(registry.threadID(for: first), "replacement")
        registry.removeThreadID(for: first)
        XCTAssertNil(registry.threadID(for: first))
        XCTAssertEqual(registry.threadID(for: second), "other")
    }

    func testInitializerAndSetterDiscardInvalidEntries() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appendingPathComponent("workspace", isDirectory: true).path

        var registry = WorkspaceThreadRegistry(entries: [
            "": "thread-without-workspace",
            workspace: "  valid-thread  "
        ])

        XCTAssertEqual(registry.threadID(for: workspace), "valid-thread")
        registry.setThreadID("   ", for: workspace)
        XCTAssertNil(registry.threadID(for: workspace))
        XCTAssertTrue(registry.entries.isEmpty)
    }

    func testCodableRoundTripPreservesCanonicalEntries() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        var original = WorkspaceThreadRegistry()
        original.setThreadID("thread-1", for: root.path)

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(
            WorkspaceThreadRegistry.self,
            from: data
        )

        XCTAssertEqual(decoded, original)
    }

    func testDecodingCanonicalizesPersistedKeysAndFiltersInvalidValues() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let noncanonicalPath = root
            .appendingPathComponent("nested/..", isDirectory: true)
            .path
        let data = try JSONEncoder().encode([
            "entries": [
                noncanonicalPath: "  thread-1  ",
                "": "thread-without-workspace"
            ]
        ])

        let decoded = try JSONDecoder().decode(
            WorkspaceThreadRegistry.self,
            from: data
        )

        XCTAssertEqual(decoded.threadID(for: root.path), "thread-1")
        XCTAssertEqual(decoded.entries.count, 1)
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true
        )
        return url
    }
}
