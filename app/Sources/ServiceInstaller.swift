import Foundation

enum ServiceInstaller {
    static let label = "com.gemiproxy.daemon"
    static let installDir = "/Library/Application Support/GemiProxy"
    static let installedDaemonPath = "/Library/Application Support/GemiProxy/gemiproxyd"
    static let plistPath = "/Library/LaunchDaemons/com.gemiproxy.daemon.plist"

    /// Locates the bundled `gemiproxyd` inside `GemiProxy.app/Contents/Helpers/gemiproxyd`.
    static func bundledDaemonPath() -> String? {
        let bundlePath = Bundle.main.bundlePath
        let helper = (bundlePath as NSString).appendingPathComponent("Contents/Helpers/gemiproxyd")
        if FileManager.default.isExecutableFile(atPath: helper) {
            return helper
        }
        return nil
    }

    static func isDaemonReachable() -> Bool {
        IPCClient.status() != nil
    }

    /// Prompts once for macOS admin password and installs + boots the LaunchDaemon.
    static func installDaemon() -> Result<Void, Error> {
        guard let src = bundledDaemonPath() else {
            return .failure(NSError(domain: "GemiProxy.Installer", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "未找到内置后台程序 Contents/Helpers/gemiproxyd"
            ]))
        }

        let plistContent = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(label)</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(installedDaemonPath)</string>
                <string>--daemon</string>
            </array>
            <key>RunAtLoad</key>
            <true/>
            <key>KeepAlive</key>
            <true/>
            <key>StandardErrorPath</key>
            <string>/var/log/gemiproxyd.log</string>
        </dict>
        </plist>
        """

        let tmpPlist = NSTemporaryDirectory() + "com.gemiproxy.daemon.plist"
        do {
            try plistContent.write(toFile: tmpPlist, atomically: true, encoding: .utf8)
        } catch {
            return .failure(error)
        }

        let shell = """
        mkdir -p '\(installDir)' && \
        cp '\(src)' '\(installedDaemonPath)' && \
        chmod 755 '\(installedDaemonPath)' && \
        chown root:wheel '\(installedDaemonPath)' && \
        cp '\(tmpPlist)' '\(plistPath)' && \
        chmod 644 '\(plistPath)' && \
        chown root:wheel '\(plistPath)' && \
        (launchctl bootout system '\(plistPath)' 2>/dev/null || true) && \
        launchctl bootstrap system '\(plistPath)'
        """

        return runPrivilegedShell(shell)
    }

    /// Cleanly disables, stops, and removes the LaunchDaemon, pf anchor, and /etc/resolver entries.
    static func uninstallDaemon() -> Result<Void, Error> {
        _ = IPCClient.disable()
        let shell = """
        (launchctl bootout system '\(plistPath)' 2>/dev/null || true) && \
        ('\(installedDaemonPath)' --clean 2>/dev/null || true) && \
        rm -f '\(plistPath)' '/var/run/gemiproxyd.sock' && \
        rm -rf '\(installDir)'
        """
        return runPrivilegedShell(shell)
    }

    private static func runPrivilegedShell(_ script: String) -> Result<Void, Error> {
        let escaped = script
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let appleScript = "do shell script \"\(escaped)\" with administrator privileges"

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", appleScript]
        let errPipe = Pipe()
        proc.standardError = errPipe

        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            return .failure(error)
        }

        if proc.terminationStatus == 0 {
            return .success(())
        }
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        let errMsg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? "授权被取消或执行失败"
        return .failure(NSError(domain: "GemiProxy.Installer", code: Int(proc.terminationStatus), userInfo: [
            NSLocalizedDescriptionKey: errMsg
        ]))
    }
}
