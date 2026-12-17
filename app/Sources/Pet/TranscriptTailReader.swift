import Foundation

/// On-demand, UTF-8-safe tail reader for Antigravity JSONL transcript files.
/// Performs zero background I/O: only reads the last 16 KB when the user clicks the pet,
/// and gracefully degrades to in-memory `SessionSnapshot` details if the file is absent or unreadable.
enum TranscriptTailReader {
    static let maxTailBytes: UInt64 = 16 * 1024
    static let maxSummaryEntries: Int = 3

    static func buildClickSummary(snapshot: SessionSnapshot?) -> BubbleMessage {
        guard let snapshot else {
            return BubbleMessage(
                style: .info,
                title: "当前空闲",
                detail: "暂无活跃的 Antigravity 会话",
                sessionKey: nil,
                isPersistent: false
            )
        }

        let headerTitle: String
        if let ws = snapshot.workspaceName, !ws.isEmpty {
            headerTitle = "当前任务 · \(ws)"
        } else {
            headerTitle = "当前任务摘要"
        }

        var lines: [String] = []
        if let path = snapshot.transcriptPath, !path.isEmpty {
            lines = readRecentEntries(fromPath: path, maxEntries: maxSummaryEntries)
        }

        if lines.isEmpty {
            lines = buildMemoryFallbackLines(from: snapshot)
        }

        let detail = lines.isEmpty
            ? "会话活跃中，等待下一步事件…"
            : lines.joined(separator: "\n")

        let style: BubbleStyle
        if snapshot.lastErrorText != nil {
            style = .alert
        } else if !snapshot.activeToolNames.isEmpty {
            style = .working
        } else {
            style = .info
        }

        return BubbleMessage(
            style: style,
            title: headerTitle,
            detail: detail,
            sessionKey: snapshot.id,
            isPersistent: false
        )
    }

    /// Reads the trailing 16 KB of a JSONL transcript safely across UTF-8 multi-byte boundaries
    /// and returns up to `maxEntries` most recent human-readable summary lines (chronological order).
    static func readRecentEntries(fromPath path: String, maxEntries: Int = maxSummaryEntries) -> [String] {
        guard let handle = FileHandle(forReadingAtPath: path) else {
            return []
        }
        defer { try? handle.close() }

        let fileSize: UInt64
        do {
            fileSize = try handle.seekToEnd()
        } catch {
            return []
        }
        guard fileSize > 0 else { return [] }

        let offset: UInt64 = fileSize > maxTailBytes ? (fileSize - maxTailBytes) : 0
        do {
            try handle.seek(toOffset: offset)
        } catch {
            return []
        }

        let rawData = handle.readData(ofLength: Int(min(fileSize - offset, maxTailBytes)))
        guard !rawData.isEmpty else { return [] }

        // If we started mid-file, discard bytes up to and including the first newline (0x0A)
        // so we never split a multi-byte UTF-8 sequence or partial JSON object.
        let safeData: Data
        if offset > 0 {
            if let newlineIndex = rawData.firstIndex(of: 0x0A) {
                let nextIndex = rawData.index(after: newlineIndex)
                safeData = nextIndex < rawData.endIndex ? rawData[nextIndex...] : Data()
            } else {
                // Single line longer than 16 KB without newline; cannot safely parse partial head.
                return []
            }
        } else {
            safeData = rawData
        }

        guard let text = String(data: safeData, encoding: .utf8) else {
            return []
        }

        let rawLines = text.components(separatedBy: .newlines)
        var collected: [String] = []
        var seen = Set<String>()

        for line in rawLines.reversed() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{"), let lineData = trimmed.data(using: .utf8) else {
                continue
            }
            guard let obj = try? JSONSerialization.jsonObject(with: lineData, options: []),
                  let dict = obj as? [String: Any] else {
                continue
            }
            if let summary = summarizeJSONLine(dict), seen.insert(summary).inserted {
                collected.append("• \(summary)")
                if collected.count >= maxEntries {
                    break
                }
            }
        }

        return collected.reversed()
    }

    // MARK: - Lenient Transcript Line Summarizer

    private static func summarizeJSONLine(_ dict: [String: Any]) -> String? {
        // 1. Explicit tool call object (top-level or nested)
        if let toolDict = (dict["toolCall"] ?? dict["tool_call"]) as? [String: Any],
           let toolSummary = summarizeToolDict(toolDict) {
            return toolSummary
        }

        // 2. Direct tool name + args fields
        if let toolName = nonEmptyString(dict["toolName"] ?? dict["tool_name"]) {
            if let argText = extractShortArg(dict["args"] ?? dict["arguments"]) {
                return "工具 \(toolName): \(argText)"
            }
            return "工具 \(toolName)"
        }

        // 3. Tool calls array (common in assistant/model transcript turns)
        if let toolCalls = (dict["toolCalls"] ?? dict["tool_calls"]) as? [[String: Any]],
           let lastCall = toolCalls.last,
           let toolSummary = summarizeToolDict(lastCall) {
            return toolSummary
        }

        // 4. Error line
        if let err = nonEmptyString(dict["error"]) {
            return "错误: \(HookEvent.truncateSingleLine(err, limit: 42))"
        }

        // 5. Role + text/content/message
        let role = nonEmptyString(dict["role"] ?? dict["type"] ?? dict["sender"])?.lowercased()
        if let contentText = extractTextContent(dict["text"] ?? dict["content"] ?? dict["message"] ?? dict["prompt"]) {
            let clipped = HookEvent.truncateSingleLine(contentText, limit: 42)
            switch role {
            case "user", "human":
                return "指令: \(clipped)"
            case "assistant", "model", "agent":
                return "回复: \(clipped)"
            case "tool":
                return "结果: \(clipped)"
            default:
                return clipped
            }
        }

        return nil
    }

    private static func summarizeToolDict(_ dict: [String: Any]) -> String? {
        guard let name = nonEmptyString(dict["name"] ?? dict["toolName"]) else {
            return nil
        }
        if let arg = extractShortArg(dict["args"] ?? dict["arguments"] ?? dict["input"]) {
            return "\(name) (\(arg))"
        }
        return name
    }

    private static func extractShortArg(_ raw: Any?) -> String? {
        guard let args = raw as? [String: Any] else {
            if let s = nonEmptyString(raw) {
                return HookEvent.truncateSingleLine(s, limit: 32)
            }
            return nil
        }
        let keys = [
            "CommandLine", "commandLine", "command",
            "Path", "path", "TargetFile", "AbsolutePath",
            "query", "Query", "pattern", "Url", "url",
        ]
        for key in keys {
            if let val = nonEmptyString(args[key]) {
                if key.lowercased().contains("path") || key.lowercased().contains("file") {
                    let base = (val as NSString).lastPathComponent
                    if !base.isEmpty { return HookEvent.truncateSingleLine(base, limit: 28) }
                }
                return HookEvent.truncateSingleLine(val, limit: 32)
            }
        }
        return nil
    }

    private static func extractTextContent(_ raw: Any?) -> String? {
        if let s = nonEmptyString(raw) {
            return s
        }
        if let parts = raw as? [[String: Any]] {
            for part in parts {
                if let text = nonEmptyString(part["text"] ?? part["content"]) {
                    return text
                }
            }
        }
        if let dict = raw as? [String: Any] {
            return nonEmptyString(dict["text"] ?? dict["content"])
        }
        return nil
    }

    private static func buildMemoryFallbackLines(from snapshot: SessionSnapshot) -> [String] {
        var lines: [String] = []
        if let input = snapshot.lastUserInput, !input.isEmpty {
            lines.append("• 指令: \(HookEvent.truncateSingleLine(input, limit: 42))")
        }
        if !snapshot.activeToolNames.isEmpty {
            lines.append("• 进行中: \(HookEvent.truncateSingleLine(snapshot.activeToolNames.joined(separator: ", "), limit: 42))")
        } else if let tool = snapshot.lastToolSummary, !tool.isEmpty {
            lines.append("• 最近工具: \(HookEvent.truncateSingleLine(tool, limit: 42))")
        }
        if let err = snapshot.lastErrorText, !err.isEmpty {
            lines.append("• 异常: \(HookEvent.truncateSingleLine(err, limit: 42))")
        }
        return lines
    }

    private static func nonEmptyString(_ raw: Any?) -> String? {
        guard let str = raw as? String else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
