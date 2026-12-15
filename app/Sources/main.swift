import AppKit
import Foundation

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var menu: NSMenu!

    private var statusHeaderItem: NSMenuItem!
    private var toggleItem: NSMenuItem!
    private var autoProxyItem: NSMenuItem!
    private var customProxyItem: NSMenuItem!
    private var domainsMenu: NSMenu!
    private var ssdGuardRootItem: NSMenuItem!
    private var ssdGuardMenu: NSMenu!

    private var lastStatus: DaemonStatus?
    private var pollTimer: Timer?

    private let defaults = UserDefaults.standard
    private let keyUpstream = "GemiProxy.Upstream"
    private let keyDomains = "GemiProxy.Domains"

    private static let geminiPresetDomains = ["googleapis.com", "google.com"]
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
        AgySsdGuard.shared.onStatusChange = { [weak self] in
            self?.rebuildSsdGuardMenu()
        }
        AgySsdGuard.shared.restoreStateOnLaunch()
        refreshStatus()

        // Lightweight background refresh every 5 seconds to keep icon in sync
        pollTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            self?.refreshStatus()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Automatically restore task logs back to disk and detach RAM disk on exit
        AgySsdGuard.shared.shutdownSynchronously(clearPreference: false)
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

        // Agy_ssd_guard submenu (rebuilt dynamically when menu opens)
        ssdGuardMenu = NSMenu()
        ssdGuardRootItem = NSMenuItem(title: "反重力 SSD 防护", action: nil, keyEquivalent: "")
        ssdGuardRootItem.submenu = ssdGuardMenu
        menu.addItem(ssdGuardRootItem)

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
            title: "Gemini（googleapis.com, google.com）",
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
        rebuildSsdGuardMenu()

        guard let s = status else {
            statusHeaderItem.title = "○ 后台服务未安装（点击启用将自动安装）"
            toggleItem.title = "启用 GemiProxy"
            toggleItem.state = .off
            return
        }

        if s.enabled {
            let upstreamDesc = s.resolved_upstream ?? "未检测到系统代理"
            statusHeaderItem.title = "● 运行中 · \(upstreamDesc) · 活跃 \(s.active_connections)"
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

    private func rebuildSsdGuardMenu() {
        let guardStatus = AgySsdGuard.shared.currentStatus()
        ssdGuardRootItem.title = guardStatus.enabled
            ? "反重力 SSD 防护（已开启）"
            : "反重力 SSD 防护"

        ssdGuardMenu.removeAllItems()

        let headerTitle: String
        if guardStatus.isBusy {
            headerTitle = "⏳ 正在处理内存盘..."
        } else if guardStatus.enabled {
            headerTitle = "● 防护中 · \(guardStatus.formattedUsage) · \(guardStatus.protectedSessionCount) 个会话"
        } else {
            headerTitle = "○ 未开启 · 预设容量 \(guardStatus.configuredSizeMB) MB"
        }
        let headerItem = NSMenuItem(title: headerTitle, action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        ssdGuardMenu.addItem(headerItem)

        let sessionSavedStr = AgySsdGuardStatus.formatBytes(guardStatus.sessionSavedWriteBytes)
        let totalSavedStr = AgySsdGuardStatus.formatBytes(guardStatus.totalSavedWriteBytes)
        let statsTitle = guardStatus.enabled
            ? "已防护写入：本次 \(sessionSavedStr) · 累计 \(totalSavedStr)"
            : "累计已防护写入：\(totalSavedStr)"
        let statsItem = NSMenuItem(title: statsTitle, action: nil, keyEquivalent: "")
        statsItem.isEnabled = false
        ssdGuardMenu.addItem(statsItem)

        ssdGuardMenu.addItem(.separator())

        let toggleTitle = guardStatus.enabled
            ? "关闭反重力 SSD 防护（回迁日志）"
            : "启用反重力 SSD 防护"
        let toggleGuardItem = NSMenuItem(title: toggleTitle, action: #selector(toggleSsdGuard), keyEquivalent: "")
        toggleGuardItem.target = self
        toggleGuardItem.state = guardStatus.enabled ? .on : .off
        toggleGuardItem.isEnabled = !guardStatus.isBusy
        ssdGuardMenu.addItem(toggleGuardItem)

        let syncItem = NSMenuItem(title: "立即同步新会话目录", action: #selector(syncSsdGuardNow), keyEquivalent: "")
        syncItem.target = self
        syncItem.isEnabled = guardStatus.enabled && !guardStatus.isBusy
        ssdGuardMenu.addItem(syncItem)

        ssdGuardMenu.addItem(.separator())

        let sizeMenu = NSMenu()
        for preset in AgySsdGuard.presetSizesMB {
            let label: String
            if preset == 1024 {
                label = "1024 MB (1 GB)"
            } else if preset == AgySsdGuard.defaultSizeMB {
                label = "\(preset) MB（推荐）"
            } else {
                label = "\(preset) MB"
            }
            let item = NSMenuItem(title: label, action: #selector(selectSsdGuardPresetSize(_:)), keyEquivalent: "")
            item.target = self
            item.tag = preset
            item.state = (guardStatus.configuredSizeMB == preset) ? .on : .off
            item.isEnabled = !guardStatus.isBusy
            sizeMenu.addItem(item)
        }

        sizeMenu.addItem(.separator())

        let customSizeItem = NSMenuItem(
            title: "自定义大小 (50–1024 MB)...",
            action: #selector(promptCustomSsdGuardSize),
            keyEquivalent: ""
        )
        customSizeItem.target = self
        customSizeItem.isEnabled = !guardStatus.isBusy
        sizeMenu.addItem(customSizeItem)

        let sizeRoot = NSMenuItem(
            title: "内存盘大小（当前 \(guardStatus.configuredSizeMB) MB）",
            action: nil,
            keyEquivalent: ""
        )
        sizeRoot.submenu = sizeMenu
        ssdGuardMenu.addItem(sizeRoot)

        let resetStatsItem = NSMenuItem(
            title: "重置防护写入统计",
            action: #selector(resetSsdGuardStats),
            keyEquivalent: ""
        )
        resetStatsItem.target = self
        resetStatsItem.isEnabled = !guardStatus.isBusy && guardStatus.totalSavedWriteBytes > 0
        ssdGuardMenu.addItem(resetStatsItem)
    }

    @objc private func toggleSsdGuard() {
        let status = AgySsdGuard.shared.currentStatus()
        if status.isBusy { return }

        if status.enabled {
            AgySsdGuard.shared.disable { [weak self] result in
                self?.rebuildSsdGuardMenu()
                if case .failure(let err) = result {
                    self?.showAlert(title: "关闭反重力 SSD 防护失败", message: err.localizedDescription)
                }
            }
        } else {
            AgySsdGuard.shared.enable { [weak self] result in
                self?.rebuildSsdGuardMenu()
                if case .failure(let err) = result {
                    self?.showAlert(title: "启用反重力 SSD 防护失败", message: err.localizedDescription)
                }
            }
        }
    }

    @objc private func syncSsdGuardNow() {
        AgySsdGuard.shared.syncNow { [weak self] result in
            self?.rebuildSsdGuardMenu()
            switch result {
            case .success(let count):
                self?.showAlert(title: "同步完成", message: "当前已将 \(count) 个 Antigravity 会话的 tasks 目录接入内存盘。")
            case .failure(let err):
                self?.showAlert(title: "同步失败", message: err.localizedDescription)
            }
        }
    }

    @objc private func selectSsdGuardPresetSize(_ sender: NSMenuItem) {
        applySsdGuardSize(sender.tag)
    }

    @objc private func promptCustomSsdGuardSize() {
        NSApp.activate(ignoringOtherApps: true)
        let currentSize = AgySsdGuard.shared.configuredSizeMB
        let alert = NSAlert()
        alert.messageText = "设置反重力 SSD 防护内存盘大小"
        alert.informativeText = "可调节范围为 50 MB – 1024 MB (1 GB)。若当前已开启防护，修改后将自动安全回迁并重建内存盘。"
        alert.addButton(withTitle: "保存并应用")
        alert.addButton(withTitle: "取消")

        let picker = SsdGuardSizePickerView(initialSizeMB: currentSize)
        alert.accessoryView = picker

        if alert.runModal() == .alertFirstButtonReturn {
            applySsdGuardSize(picker.selectedSizeMB)
        }
    }

    private func applySsdGuardSize(_ sizeMB: Int) {
        AgySsdGuard.shared.setSizeMB(sizeMB) { [weak self] result in
            self?.rebuildSsdGuardMenu()
            if case .failure(let err) = result {
                self?.showAlert(title: "调整内存盘大小失败", message: err.localizedDescription)
            }
        }
    }

    @objc private func resetSsdGuardStats() {
        AgySsdGuard.shared.resetSavedWriteStats()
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

        AgySsdGuard.shared.shutdownSynchronously(clearPreference: true)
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

let app = NSApplication.shared
app.setActivationPolicy(.accessory) // Menu bar only, no Dock icon
let delegate = AppDelegate()
app.delegate = delegate
app.run()
