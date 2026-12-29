import Darwin
import Foundation

/// Safely manages the `"catpet-sync"` entry inside `~/.gemini/config/hooks.json`.
/// Enforces zero-destruction semantics: refuses to overwrite malformed JSON and writes atomically via temp file + rename.
enum HookConfigManager {
    enum HookConfigError: LocalizedError {
        case invalidExistingJSON(String)
        case serializationFailed
        case writeFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalidExistingJSON(let path):
                return "检测到 \(path) 不是合法的 JSON 对象，为防止覆盖你已有的 Hook 配置，已中止写入。请先手工修复该文件。"
            case .serializationFailed:
                return "无法序列化 hooks.json 配置。"
            case .writeFailed(let detail):
                return "写入 hooks.json 失败：\(detail)"
            }
        }
    }

    static let hookEntryKey = "catpet-sync"
    static let flatEvents = ["SessionStart", "PreInvocation", "Stop"]
    static let groupedEvents = ["PreToolUse", "PostToolUse"]

    static var defaultConfigURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/config/hooks.json", isDirectory: false)
    }

    /// Generates the fail-safe, sub-5ms curl hook command that avoids `100-continue` stall
    /// and always prints strict `{}` on stdout with exit code 0.
    static func hookCommand(forSocketPath socketPath: String) -> String {
        let escaped = posixSingleQuoted(socketPath)
        return "curl -sS --unix-socket \(escaped) --connect-timeout 0.15 --max-time 0.3 -X POST -H 'Content-Type: application/json' -H 'Expect:' --data-binary @- http://localhost/hook >/dev/null 2>&1 || true; printf '{}'"
    }

    /// Returns true if `"catpet-sync"` is currently installed in `hooks.json` (and matches `socketPath` if provided).
    static func isInstalled(
        forSocketPath socketPath: String? = nil,
        configURL: URL = defaultConfigURL
    ) -> Bool {
        guard let root = try? readExistingRootDictionary(at: configURL),
              let entry = root[hookEntryKey] as? [String: Any] else {
            return false
        }
        guard let socketPath else { return true }
        let expectedCommand = hookCommand(forSocketPath: socketPath)
        if let startHandlers = entry["SessionStart"] as? [[String: Any]],
           let cmd = startHandlers.first?["command"] as? String {
            return cmd == expectedCommand
        }
        return false
    }

    /// Installs or updates only the `"catpet-sync"` top-level key, preserving all other user hooks.
    static func install(
        socketPath: String,
        configURL: URL = defaultConfigURL
    ) throws {
        var root = try readExistingRootDictionary(at: configURL)
        root[hookEntryKey] = buildHookEntry(socketPath: socketPath)
        try writeAtomically(root, to: configURL)
    }

    /// Removes only the `"catpet-sync"` top-level key, preserving the file and all other user hooks.
    static func uninstall(configURL: URL = defaultConfigURL) throws {
        guard FileManager.default.fileExists(atPath: configURL.path) else {
            return
        }
        var root = try readExistingRootDictionary(at: configURL)
        guard root.removeValue(forKey: hookEntryKey) != nil else {
            return
        }
        try writeAtomically(root, to: configURL)
    }

    // MARK: - Schema Construction

    static func buildHookEntry(socketPath: String) -> [String: Any] {
        let handler: [String: Any] = [
            "type": "command",
            "command": hookCommand(forSocketPath: socketPath),
            "timeout": 2,
        ]
        let grouped: [[String: Any]] = [
            [
                "matcher": "*",
                "hooks": [handler],
            ],
        ]

        var entry: [String: Any] = [:]
        for event in flatEvents {
            entry[event] = [handler]
        }
        for event in groupedEvents {
            entry[event] = grouped
        }
        return entry
    }

    // MARK: - Safe Atomic File I/O

    private static func readExistingRootDictionary(at url: URL) throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return [:]
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw HookConfigError.writeFailed(error.localizedDescription)
        }

        // Treat an empty/whitespace-only file as an empty JSON object.
        if let text = String(data: data, encoding: .utf8),
           text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return [:]
        }

        guard let obj = try? JSONSerialization.jsonObject(with: data, options: []),
              let dict = obj as? [String: Any] else {
            throw HookConfigError.invalidExistingJSON(url.path)
        }
        return dict
    }

    private static func writeAtomically(_ root: [String: Any], to url: URL) throws {
        // Resolve symlinks when target exists so dotfiles symlinks are preserved across atomic rename().
        let targetURL = FileManager.default.fileExists(atPath: url.path)
            ? url.resolvingSymlinksInPath()
            : url
        let parentDir = targetURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: parentDir,
                withIntermediateDirectories: true,
                attributes: nil
            )
        } catch {
            throw HookConfigError.writeFailed(error.localizedDescription)
        }

        guard JSONSerialization.isValidJSONObject(root),
              let rawData = try? JSONSerialization.data(
                  withJSONObject: root,
                  options: [.prettyPrinted, .sortedKeys]
              ) else {
            throw HookConfigError.serializationFailed
        }

        var data = rawData
        data.append(0x0A) // trailing newline

        let tempURL = parentDir.appendingPathComponent(".hooks.json.tmp.\(UUID().uuidString)")
        do {
            try data.write(to: tempURL, options: [])
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw HookConfigError.writeFailed(error.localizedDescription)
        }

        if rename(tempURL.path, targetURL.path) != 0 {
            let errCode = errno
            try? FileManager.default.removeItem(at: tempURL)
            throw HookConfigError.writeFailed("rename 失败（errno=\(errCode): \(String(cString: strerror(errCode)))）")
        }
    }

    private static func posixSingleQuoted(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }
}
