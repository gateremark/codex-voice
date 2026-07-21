import Foundation

public enum TraceExporter {
    private struct ExportRecord: Encodable {
        let timestamp: Date
        let direction: CodexWireRecord.Direction
        let message: JSONValue
    }

    public static func writeRedactedJSONL(
        _ records: [CodexWireRecord],
        to url: URL
    ) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        var output = Data()
        for record in records where record.direction != .stderr {
            guard let value = try? JSONDecoder().decode(
                JSONValue.self,
                from: Data(record.rawLine.utf8)
            ) else { continue }

            if shouldOmit(value) { continue }

            let export = ExportRecord(
                timestamp: record.receivedAt,
                direction: record.direction,
                message: compactAppListResponse(redact(value))
            )
            output.append(try encoder.encode(export))
            output.append(0x0A)
        }

        try output.write(to: url, options: .atomic)
    }

    private static func redact(_ value: JSONValue, key: String? = nil) -> JSONValue {
        if let key, shouldRedactValue(for: key) {
            return .string("<redacted>")
        }

        switch value {
        case .object(let object):
            if object["type"]?.stringValue == "mcpToolCall" {
                return .object(redactMCPItem(object))
            }
            if object["type"]?.stringValue == "reasoning" {
                return .object([
                    "type": .string("reasoning"),
                    "id": object["id"].map { redact($0, key: "id") } ?? .string("<redacted>")
                ])
            }
            return .object(object.mapValues { nested in
                nested
            }.reduce(into: [String: JSONValue]()) { result, entry in
                result[entry.key] = redact(entry.value, key: entry.key)
            })
        case .array(let values):
            return .array(values.map { redact($0, key: key) })
        case .string(let string):
            return .string(redactHomePath(string))
        case .integer, .number, .bool, .null:
            return value
        }
    }

    private static func shouldRedactValue(for key: String) -> Bool {
        let normalized = key.lowercased()
        return normalized.contains("token")
            || normalized.contains("secret")
            || normalized.contains("authorization")
            || normalized.contains("apikey")
            || normalized == "connectorid"
            || normalized == "linkid"
            || normalized == "installationid"
            || normalized == "servername"
            || normalized == "email"
            || normalized.contains("iconassets")
            || normalized.contains("logourl")
            || normalized == "installurl"
            || normalized == "arguments"
            || normalized == "aggregatedoutput"
            || normalized == "output"
            || normalized == "command"
            || normalized == "commandactions"
            || normalized == "content"
            || normalized == "summary"
            || normalized == "patch"
            || normalized == "diff"
    }

    private static func redactHomePath(_ value: String) -> String {
        if value.contains("files.openai.com") || value.contains("sig=") {
            return "<redacted-url>"
        }
        let expression = try? NSRegularExpression(pattern: #"/Users/[^/\s\"']+"#)
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        return expression?.stringByReplacingMatches(
            in: value,
            range: range,
            withTemplate: "/Users/<redacted>"
        ) ?? value
    }

    private static func shouldOmit(_ value: JSONValue) -> Bool {
        guard let method = value["method"]?.stringValue else { return false }
        return [
            "remoteControl/status/changed",
            "mcpServer/startupStatus/updated",
            "app/list/updated",
            "thread/status/changed",
            "thread/tokenUsage/updated",
            "account/rateLimits/updated",
            "item/agentMessage/delta"
        ].contains(method)
    }

    private static func compactAppListResponse(_ value: JSONValue) -> JSONValue {
        guard case .object(var envelope) = value,
              case .object(var result)? = envelope["result"],
              let data = result["data"]?.arrayValue,
              data.contains(where: { $0["isAccessible"] != nil && $0["name"] != nil })
        else { return value }

        result["data"] = .array(data.compactMap { app in
            guard app["isAccessible"]?.boolValue == true,
                  app["isEnabled"]?.boolValue == true,
                  let name = app["name"]?.stringValue
            else { return nil }
            return .object([
                "id": .string("<redacted>"),
                "name": .string(name),
                "isAccessible": .bool(true),
                "isEnabled": .bool(true)
            ])
        })
        envelope["result"] = .object(result)
        return .object(envelope)
    }

    private static func redactMCPItem(
        _ object: [String: JSONValue]
    ) -> [String: JSONValue] {
        var safe: [String: JSONValue] = [:]
        for key in ["type", "id", "status", "server", "tool"] {
            if let value = object[key] {
                safe[key] = redact(value, key: key)
            }
        }
        if let appName = object["appContext"]?["appName"]?.stringValue {
            safe["appContext"] = .object(["appName": .string(appName)])
        }
        if object["result"] != nil { safe["result"] = .string("<redacted>") }
        if object["error"] != nil { safe["error"] = .string("<redacted>") }
        return safe
    }
}
