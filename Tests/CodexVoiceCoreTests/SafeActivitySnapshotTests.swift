import XCTest
@testable import CodexVoiceCore

final class SafeActivitySnapshotTests: XCTestCase {
    func testCommandSnapshotUsesAllowlistedTitleAndStandardizedCWD() {
        let snapshot = SafeActivityParser.parse(item: .object([
            "type": .string("commandExecution"),
            "command": .string("npm run build -- --mode production"),
            "cwd": .string("/Users/example/project/./src/.."),
            "status": .string("inProgress")
        ]))

        XCTAssertEqual(snapshot?.kind, .command)
        XCTAssertEqual(snapshot?.title, "npm run build")
        XCTAssertEqual(snapshot?.cwd, "/Users/example/project")
        XCTAssertEqual(snapshot?.lifecycle, .inProgress)
        XCTAssertNil(snapshot?.exitCode)
    }

    func testCommandCompletionRequiresExitCodeAndReportsFailureWithoutOutput() {
        let snapshot = SafeActivityParser.parse(item: .object([
            "type": .string("commandExecution"),
            "command": .string("swift test"),
            "cwd": .string("relative/path"),
            "status": .string("completed"),
            "exitCode": .integer(9),
            "aggregatedOutput": .string("OPENAI_API_KEY=sk-do-not-display")
        ]))

        XCTAssertEqual(snapshot?.title, "Swift tests")
        XCTAssertNil(snapshot?.cwd)
        XCTAssertEqual(snapshot?.lifecycle, .failed)
        XCTAssertEqual(snapshot?.exitCode, 9)
        XCTAssertFalse(snapshot?.title.contains("sk-do-not-display") ?? true)

        let missingExitCode = SafeActivityParser.parse(item: .object([
            "type": .string("commandExecution"),
            "command": .string("swift build"),
            "status": .string("completed")
        ]))
        XCTAssertEqual(missingExitCode?.lifecycle, .unknown)
    }

    func testEnvironmentPrefixIsDiscardedAndNeverDisplayed() {
        let snapshot = SafeActivityParser.parse(item: .object([
            "type": .string("commandExecution"),
            "command": .string("/usr/bin/env OPENAI_API_KEY=sk-secret NODE_ENV=production npm run test -- --token=also-secret"),
            "status": .string("completed"),
            "exitCode": .integer(0)
        ]))

        XCTAssertEqual(snapshot?.title, "npm run test")
        XCTAssertEqual(snapshot?.lifecycle, .succeeded)
        XCTAssertFalse(snapshot?.title.contains("secret") ?? true)
        XCTAssertFalse(snapshot?.title.contains("OPENAI") ?? true)
    }

    func testSecretBearingArbitraryCommandFallsBackToGenericTitle() {
        let snapshot = SafeActivityParser.parse(item: .object([
            "type": .string("commandExecution"),
            "command": .string("curl -H 'Authorization: Bearer top-secret' https://example.test/private"),
            "status": .string("inProgress")
        ]))

        XCTAssertEqual(snapshot?.title, "Command")
        XCTAssertFalse(snapshot?.title.contains("curl") ?? true)
        XCTAssertFalse(snapshot?.title.contains("secret") ?? true)
    }

    func testURLQueryNeverAppearsInAllowlistedTitle() {
        let snapshot = SafeActivityParser.parse(item: .object([
            "type": .string("commandExecution"),
            "command": .string("npm run build -- --endpoint=https://example.test/?token=top-secret"),
            "status": .string("inProgress")
        ]))

        XCTAssertEqual(snapshot?.title, "npm run build")
        XCTAssertFalse(snapshot?.title.contains("https") ?? true)
        XCTAssertFalse(snapshot?.title.contains("token") ?? true)
    }

    func testShellChainsFallBackToGenericTitle() {
        for command in [
            "npm run build && curl https://example.test/?token=secret",
            "swift test; echo secret",
            "git status | tee /tmp/private"
        ] {
            let snapshot = SafeActivityParser.parse(item: .object([
                "type": .string("commandExecution"),
                "command": .string(command),
                "status": .string("inProgress")
            ]))
            XCTAssertEqual(snapshot?.title, "Command", command)
        }
    }

    func testFileChangeReportsUniquePathCountWithoutExposingPaths() {
        let snapshot = SafeActivityParser.parse(item: .object([
            "type": .string("fileChange"),
            "status": .string("completed"),
            "changes": .array([
                .object(["path": .string("Sources/Secret.swift")]),
                .object(["path": .string("Sources/Secret.swift")]),
                .object(["path": .string("Tests/AppTests.swift")])
            ])
        ]))

        XCTAssertEqual(snapshot?.kind, .fileChange)
        XCTAssertEqual(snapshot?.title, "File changes")
        XCTAssertEqual(snapshot?.lifecycle, .succeeded)
        XCTAssertEqual(snapshot?.affectedFileCount, 2)
        XCTAssertFalse(snapshot?.title.contains("Secret.swift") ?? true)
    }

    func testConnectorUsesOnlyCleanAppNameAndRequiresResultForSuccess() {
        let completed = SafeActivityParser.parse(item: .object([
            "type": .string("mcpToolCall"),
            "status": .string("completed"),
            "appContext": .object(["appName": .string("  Google   Calendar ")]),
            "arguments": .object(["query": .string("private event")]),
            "result": .object(["content": .string("private result")])
        ]))

        XCTAssertEqual(completed?.kind, .connector)
        XCTAssertEqual(completed?.title, "Google Calendar")
        XCTAssertEqual(completed?.lifecycle, .succeeded)

        let unsafeName = SafeActivityParser.parse(item: .object([
            "type": .string("mcpToolCall"),
            "status": .string("completed"),
            "appContext": .object([
                "appName": .string("https://example.test/?token=secret")
            ]),
            "result": .null
        ]))
        XCTAssertEqual(unsafeName?.title, "Connected app")
        XCTAssertEqual(unsafeName?.lifecycle, .unknown)
    }

    func testUnsupportedItemReturnsNil() {
        XCTAssertNil(SafeActivityParser.parse(item: .object([
            "type": .string("agentMessage"),
            "text": .string("hello")
        ])))
    }
}
