import AppKit
import Foundation

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var menu: NSMenu!

    private var statusHeaderItem: NSMenuItem!
    private var toggleItem: NSMenuItem!
    private var autoProxyItem: NSMenuItem!
    private var customProxyItem: NSMenuItem!
    private var domainsMenu: NSMenu!
    private var petMenu: NSMenu!

    private let petController = PetModuleController()
    private var lastStatus: DaemonStatus?
    private var pollTimer: Timer?

    private let defaults = UserDefaults.standard
    private let keyUpstream = "GemiProxy.Upstream"
    private let keyDomains = "GemiProxy.Domains"

    private static let geminiPresetDomains = [
        "googleapis.com",
        "google.com",
        "googleusercontent.com",
        "gstatic.com",
    ]
    private static let chatGPTPresetDomains = [
        "openai.com",
        "chatgpt.com",
        "oaistatic.com",
        "oaiusercontent.com",
        "oaistatsig.com",
    ]
    private static let defaultDomains = geminiPresetDomains

    private var configuredUpstream: String {
        get { defaults.string(forKey: keyUpstream) ?? "auto" }
        set { defaults.set(newValue, forKey: keyUpstream) }
    }

    private var configuredDomains: [String] {
        get {
            if let saved = defaults.stringArray(forKey: keyDomains), !saved.isEmpty {
                return saved
            }
            return Self.defaultDomains
        }
        set {
            let cleaned = Self.normalizeDomains(newValue)
            defaults.set(cleaned.isEmpty ? Self.defaultDomains : cleaned, forKey: keyDomains)
        }
    }

    private static func normalizeDomains(_ list: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in list {
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if s.isEmpty || s.hasPrefix("#") { continue }
            if s.hasPrefix("*.") { s = String(s.dropFirst(2)) }
            while s.hasPrefix(".") { s.removeFirst() }
            while s.hasSuffix(".") { s.removeLast() }
            guard !s.isEmpty, s.contains(".") else { continue }
            if seen.insert(s).inserted {
                result.append(s)
            }
        }
        return result
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        setupMenu()
        petController.startIfEnabled()
        refreshStatus()

        // Lightweight background refresh every 5 seconds to keep icon in sync
        pollTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshStatus()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        pollTimer?.invalidate()
        pollTimer = nil
        petController.shutdown()
    }

    private func setupMenu() {
        menu = NSMenu()
        menu.delegate = self

        statusHeaderItem = NSMenuItem(title: "状态：检测中...", action: nil, keyEquivalent: "")
        statusHeaderItem.isEnabled = false
        menu.addItem(statusHeaderItem)

        menu.addItem(.separator())

        toggleItem = NSMenuItem(title: "启用 GemiProxy", action: #selector(toggleProxy), keyEquivalent: "t")
        toggleItem.target = self
        menu.addItem(toggleItem)

        // Upstream proxy submenu
        let upstreamMenu = NSMenu()
        autoProxyItem = NSMenuItem(title: "自动跟随 macOS 系统代理", action: #selector(selectAutoProxy), keyEquivalent: "")
        autoProxyItem.target = self
        upstreamMenu.addItem(autoProxyItem)

        customProxyItem = NSMenuItem(title: "手动设置代理地址...", action: #selector(promptCustomProxy), keyEquivalent: "")
        customProxyItem.target = self
        upstreamMenu.addItem(customProxyItem)

        let upstreamRoot = NSMenuItem(title: "上游代理", action: nil, keyEquivalent: "")
        upstreamRoot.submenu = upstreamMenu
        menu.addItem(upstreamRoot)

        // Configurable domains submenu (rebuilt dynamically when menu opens)
        domainsMenu = NSMenu()
        let domainsRoot = NSMenuItem(title: "目标域名管理", action: nil, keyEquivalent: "")
        domainsRoot.submenu = domainsMenu
        menu.addItem(domainsRoot)

        // Embedded Desktop Pet submenu (lazy-loaded when enabled)
        petMenu = NSMenu()
        let petRoot = NSMenuItem(title: "桌宠", action: nil, keyEquivalent: "")
        petRoot.submenu = petMenu
        menu.addItem(petRoot)

        menu.addItem(.separator())

        let logsItem = NSMenuItem(title: "查看最近连接日志", action: #selector(showLogs), keyEquivalent: "l")
        logsItem.target = self
        menu.addItem(logsItem)

        let uninstallItem = NSMenuItem(title: "卸载后台服务并清理", action: #selector(uninstallService), keyEquivalent: "")
        uninstallItem.target = self
        menu.addItem(uninstallItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 GemiProxy", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    private func rebuildDomainsMenu() {
        domainsMenu.removeAllItems()

        let editItem = NSMenuItem(title: "编辑域名列表...", action: #selector(promptEditDomains), keyEquivalent: "d")
        editItem.target = self
        domainsMenu.addItem(editItem)

        // Multi-select preset toggles (can enable Gemini and ChatGPT simultaneously)
        let currentSet = Set(configuredDomains)
        let geminiOn = Self.geminiPresetDomains.allSatisfy { currentSet.contains($0) }
        let chatGPTOn = Self.chatGPTPresetDomains.allSatisfy { currentSet.contains($0) }

        domainsMenu.addItem(.separator())

        let pGemini = NSMenuItem(
            title: "Gemini（googleapis.com, google.com 等）",
            action: #selector(togglePresetGemini),
            keyEquivalent: ""
        )
        pGemini.target = self
        pGemini.state = geminiOn ? .on : .off
        domainsMenu.addItem(pGemini)

        let pChatGPT = NSMenuItem(
            title: "ChatGPT（openai.com, chatgpt.com 等）",
            action: #selector(togglePresetChatGPT),
            keyEquivalent: ""
        )
        pChatGPT.target = self
        pChatGPT.state = chatGPTOn ? .on : .off
        domainsMenu.addItem(pChatGPT)

        domainsMenu.addItem(.separator())

        let header = NSMenuItem(title: "当前生效域名（\(configuredDomains.count) 个）：", action: nil, keyEquivalent: "")
        header.isEnabled = false
        domainsMenu.addItem(header)

        for domain in configuredDomains {
            let item = NSMenuItem(title: "  \(domain)", action: nil, keyEquivalent: "")
            item.isEnabled = false
            domainsMenu.addItem(item)
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshStatus()
    }

    private func refreshStatus() {
        let status = IPCClient.status()
        lastStatus = status
        updateUI(status: status)
    }

    private func updateUI(status: DaemonStatus?) {
        if let button = statusItem.button {
            let enabled = status?.enabled ?? false
            button.image = StatusIcon.make(enabled: enabled)
            button.title = ""
            button.appearsDisabled = !enabled
        }

        let isAuto = configuredUpstream == "auto"
        autoProxyItem.state = isAuto ? .on : .off
        customProxyItem.state = isAuto ? .off : .on
        customProxyItem.title = isAuto
            ? "手动设置代理地址..."
            : "手动：\(configuredUpstream)（点击修改）"

        rebuildDomainsMenu()
        petController.updateProxyStatus(status)
        petController.populateSubmenu(petMenu)

        guard let s = status else {
            statusHeaderItem.title = "○ 后台服务未安装（点击启用将自动安装）"
            toggleItem.title = "启用 GemiProxy"
            toggleItem.state = .off
            return
        }

        if s.enabled {
            let upstreamDesc = s.resolved_upstream ?? "未检测到系统代理"
            let cidrSuffix = s.fake_ip_cidr.map { " · \($0)" } ?? ""
            statusHeaderItem.title = "● 运行中 · \(upstreamDesc) · 活跃 \(s.active_connections)\(cidrSuffix)"
            toggleItem.title = "关闭 GemiProxy"
            toggleItem.state = .on
        } else {
            statusHeaderItem.title = "○ 已关闭（0 占用）"
            toggleItem.title = "启用 GemiProxy"
            toggleItem.state = .off
        }
    }

    @objc private func toggleProxy() {
        if lastStatus?.enabled == true {
            switch IPCClient.disable() {
            case .success(let s):
                lastStatus = s
                updateUI(status: s)
            case .failure(let err):
                showAlert(title: "关闭失败", message: err.localizedDescription)
            }
            return
        }

        // If daemon isn't installed/running yet, install LaunchDaemon once via admin prompt.
        if !ServiceInstaller.isDaemonReachable() {
            switch ServiceInstaller.installDaemon() {
            case .failure(let err):
                showAlert(title: "安装后台服务失败", message: err.localizedDescription)
                return
            case .success:
                // Wait briefly for LaunchDaemon to bind the Unix socket
                for _ in 0..<20 {
                    if ServiceInstaller.isDaemonReachable() { break }
                    usleep(100_000)
                }
            }
        }

        switch IPCClient.enable(upstream: configuredUpstream, domains: configuredDomains) {
        case .success(let s):
            lastStatus = s
            updateUI(status: s)
            if !s.ok, let msg = s.error {
                showAlert(title: "启动失败", message: msg)
            }
        case .failure(let err):
            showAlert(title: "启用失败", message: err.localizedDescription)
        }
    }

    @objc private func selectAutoProxy() {
        configuredUpstream = "auto"
        applyConfigIfRunning()
    }

    @objc private func promptCustomProxy() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "设置上游代理地址"
        alert.informativeText = "支持 HTTP 或 SOCKS5，例如：\nhttp://127.0.0.1:7897 或 socks5://127.0.0.1:7897\n留空则恢复自动跟随系统代理。"
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        input.stringValue = configuredUpstream == "auto" ? "http://127.0.0.1:7897" : configuredUpstream
        alert.accessoryView = input

        if alert.runModal() == .alertFirstButtonReturn {
            let val = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            configuredUpstream = val.isEmpty ? "auto" : val
            applyConfigIfRunning()
        }
    }

    @objc private func promptEditDomains() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "编辑目标代理域名"
        alert.informativeText = "每行一个域名（支持精确子域名或父域名，如 robinfrontend-pa.googleapis.com 或 googleapis.com；支持 # 注释，保存后立即热生效）："
        alert.addButton(withTitle: "保存并生效")
        alert.addButton(withTitle: "取消")

        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 380, height: 180))
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder

        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 360, height: 180))
        textView.isEditable = true
        textView.isRichText = false
        textView.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.string = configuredDomains.joined(separator: "\n")
        scrollView.documentView = textView

        alert.accessoryView = scrollView

        if alert.runModal() == .alertFirstButtonReturn {
            let lines = textView.string.components(separatedBy: .newlines)
            let normalized = Self.normalizeDomains(lines)
            if normalized.isEmpty {
                showAlert(title: "域名列表不能为空", message: "请至少填写一个有效域名（例如 googleapis.com）。")
                return
            }
            configuredDomains = normalized
            applyConfigIfRunning()
        }
    }

    @objc private func togglePresetGemini() {
        togglePreset(Self.geminiPresetDomains)
    }

    @objc private func togglePresetChatGPT() {
        togglePreset(Self.chatGPTPresetDomains)
    }

    private func togglePreset(_ presetDomains: [String]) {
        let current = configuredDomains
        let currentSet = Set(current)
        let isAllEnabled = presetDomains.allSatisfy { currentSet.contains($0) }

        if isAllEnabled {
            let presetSet = Set(presetDomains)
            let remaining = current.filter { !presetSet.contains($0) }
            if remaining.isEmpty {
                showAlert(title: "至少保留一个目标域名", message: "如需暂停代理，请直接点击菜单栏的「关闭 GemiProxy」。")
                return
            }
            configuredDomains = remaining
        } else {
            configuredDomains = current + presetDomains
        }
        applyConfigIfRunning()
    }

    private func applyConfigIfRunning() {
        if ServiceInstaller.isDaemonReachable() {
            switch IPCClient.setConfig(upstream: configuredUpstream, domains: configuredDomains) {
            case .success(let s):
                lastStatus = s
                updateUI(status: s)
                if !s.ok, let msg = s.error {
                    showAlert(title: "应用配置失败", message: msg)
                }
                return
            case .failure(let err):
                showAlert(title: "应用配置失败", message: err.localizedDescription)
                return
            }
        }
        refreshStatus()
    }

    @objc private func showLogs() {
        refreshStatus()
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "GemiProxy 最近连接日志"
        let logs = lastStatus?.recent_logs ?? []
        let body = logs.isEmpty
            ? "暂无连接记录（请先启用 GemiProxy 并打开 Gemini.app）。"
            : logs.suffix(20).joined(separator: "\n")
        alert.informativeText = body
        alert.addButton(withTitle: "确定")
        alert.runModal()
    }

    @objc private func uninstallService() {
        NSApp.activate(ignoringOtherApps: true)
        let confirm = NSAlert()
        confirm.messageText = "确认卸载后台服务并清理？"
        confirm.informativeText = "将停止并移除 LaunchDaemon、清空 com.apple/gemiproxy 的 pf 子锚点并删除 GemiProxy 创建的 /etc/resolver 文件。"
        confirm.addButton(withTitle: "卸载并清理")
        confirm.addButton(withTitle: "取消")
        if confirm.runModal() != .alertFirstButtonReturn { return }

        switch ServiceInstaller.uninstallDaemon() {
        case .success:
            refreshStatus()
            showAlert(title: "已卸载", message: "后台服务及系统配置已全部清理干净。")
        case .failure(let err):
            showAlert(title: "卸载失败", message: err.localizedDescription)
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    private func showAlert(title: String, message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        alert.runModal()
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory) // Menu bar only, no Dock icon
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
