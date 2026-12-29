import Foundation

/// Parsed Antigravity Lifecycle Hook event (official camelCase JSON schema).
/// Uses lenient JSONSerialization decoding so unknown or nested fields never break parsing.
struct HookEvent {
    struct ToolCall {
        let id: String?
        let name: String
        let argsSummary: String?
    }

    let hookEventName: String
    let conversationId: String?
    let rootConversationId: String?
    let workspacePaths: [String]
    let cwd: String?
    let transcriptPath: String?
    let artifactDirectoryPath: String?
    let modelName: String?
    let lastUserInput: String?

    let toolCall: ToolCall?
    let stepIdx: Int?
    let error: String?

    let executionNum: Int?
    let terminationReason: String?
    let fullyIdle: Bool?
    let continuationActive: Bool?

    /// Primary session aggregation key (prefers rootConversationId when present, else conversationId).
    var sessionKey: String {
        if let root = rootConversationId, !root.isEmpty { return root }
        if let conv = conversationId, !conv.isEmpty { return conv }
        return "default"
    }

    var workspaceName: String? {
        if let first = workspacePaths.first, !first.isEmpty {
            return (first as NSString).lastPathComponent
        }
        if let cwd, !cwd.isEmpty {
            return (cwd as NSString).lastPathComponent
        }
        return nil
    }

    static func decode(from data: Data) -> HookEvent? {
        guard let obj = try? JSONSerialization.jsonObject(with: data, options: []),
              let dict = obj as? [String: Any] else {
            return nil
        }

        let eventName = stringValue(dict["hookEventName"])
            ?? stringValue(dict["hook_event_name"])
            ?? ""
        guard !eventName.isEmpty else { return nil }

        let conversationId = stringValue(dict["conversationId"]) ?? stringValue(dict["conversation_id"])
        let rootConversationId = stringValue(dict["rootConversationId"]) ?? stringValue(dict["root_conversation_id"])

        let workspacePaths: [String]
        if let arr = dict["workspacePaths"] as? [String] {
            workspacePaths = arr
        } else if let arr = dict["workspace_paths"] as? [String] {
            workspacePaths = arr
        } else {
            workspacePaths = []
        }

        let cwd = stringValue(dict["cwd"])
        let transcriptPath = stringValue(dict["transcriptPath"]) ?? stringValue(dict["transcript_path"])
        let artifactDirectoryPath = stringValue(dict["artifactDirectoryPath"]) ?? stringValue(dict["artifact_directory_path"])
        let modelName = stringValue(dict["modelName"]) ?? stringValue(dict["model_name"])
        let lastUserInput = stringValue(dict["lastUserInput"]) ?? stringValue(dict["last_user_input"])

        let toolCall = parseToolCall(dict["toolCall"] ?? dict["tool_call"])
        let stepIdx = intValue(dict["stepIdx"] ?? dict["step_idx"])
        let error = parseErrorText(dict["error"])

        let executionNum = intValue(dict["executionNum"] ?? dict["execution_num"])
        let terminationReason = stringValue(dict["terminationReason"]) ?? stringValue(dict["termination_reason"])
        let fullyIdle = dict["fullyIdle"] as? Bool ?? dict["fully_idle"] as? Bool
        let continuationActive = dict["continuationActive"] as? Bool ?? dict["continuation_active"] as? Bool

        return HookEvent(
            hookEventName: eventName,
            conversationId: conversationId,
            rootConversationId: rootConversationId,
            workspacePaths: workspacePaths,
            cwd: cwd,
            transcriptPath: transcriptPath,
            artifactDirectoryPath: artifactDirectoryPath,
            modelName: modelName,
            lastUserInput: lastUserInput,
            toolCall: toolCall,
            stepIdx: stepIdx,
            error: error,
            executionNum: executionNum,
            terminationReason: terminationReason,
            fullyIdle: fullyIdle,
            continuationActive: continuationActive
        )
    }

    // MARK: - Lenient Field Extractors

    private static func parseToolCall(_ raw: Any?) -> ToolCall? {
        guard let dict = raw as? [String: Any] else { return nil }
        let name = stringValue(dict["name"]) ?? stringValue(dict["toolName"]) ?? ""
        guard !name.isEmpty else { return nil }

        let id = stringValue(dict["id"]) ?? stringValue(dict["toolCallId"])
        let argsSummary = extractArgsSummary(dict["args"] ?? dict["arguments"])
        return ToolCall(id: id, name: name, argsSummary: argsSummary)
    }

    private static func extractArgsSummary(_ raw: Any?) -> String? {
        guard let args = raw as? [String: Any] else {
            if let str = raw as? String {
                return truncateSingleLine(str, limit: 60)
            }
            return nil
        }

        // Priority list of human-meaningful argument keys across Antigravity tools.
        let priorityKeys = [
            "CommandLine", "commandLine", "command",
            "Path", "path", "TargetFile", "targetFile", "AbsolutePath", "absolutePath",
            "DirectoryPath", "SearchPath",
            "query", "Query", "pattern", "Pattern",
            "Url", "url", "Prompt", "prompt",
        ]

        for key in priorityKeys {
            if let value = stringValue(args[key]), !value.isEmpty {
                if key.lowercased().contains("path") || key.lowercased().contains("file") {
                    let basename = (value as NSString).lastPathComponent
                    if !basename.isEmpty {
                        return truncateSingleLine(basename, limit: 48)
                    }
                }
                return truncateSingleLine(value, limit: 56)
            }
        }
        return nil
    }

    private static func parseErrorText(_ raw: Any?) -> String? {
        if let str = stringValue(raw), !str.isEmpty {
            return truncateSingleLine(str, limit: 120)
        }
        if let dict = raw as? [String: Any] {
            if let msg = stringValue(dict["message"]) ?? stringValue(dict["error"]) ?? stringValue(dict["detail"]),
               !msg.isEmpty {
                return truncateSingleLine(msg, limit: 120)
            }
        }
        return nil
    }

    private static func stringValue(_ raw: Any?) -> String? {
        guard let str = raw as? String else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func intValue(_ raw: Any?) -> Int? {
        if let i = raw as? Int { return i }
        if let n = raw as? NSNumber { return n.intValue }
        return nil
    }

    static func truncateSingleLine(_ text: String, limit: Int) -> String {
        let collapsed = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard collapsed.count > limit else { return collapsed }
        let idx = collapsed.index(collapsed.startIndex, offsetBy: max(1, limit - 1))
        return String(collapsed[..<idx]) + "…"
    }
}
