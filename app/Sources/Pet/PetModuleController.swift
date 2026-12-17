import AppKit
import Foundation

/// Thread-safe snapshot read by `LocalHookServer`'s `GET /health` handler on its background queue.
private final class PetHealthSnapshotStore: @unchecked Sendable {
    private let lock = NSLock()
    private var petState: String = PetState.idle.rawValue
    private var activeSessions: Int = 0
    private var summary: String = "暂无活跃会话"
    private var hookInstalled: Bool = false

    func update(petState: PetState, activeSessions: Int, summary: String, hookInstalled: Bool) {
        lock.lock()
        self.petState = petState.rawValue
        self.activeSessions = activeSessions
        self.summary = summary
        self.hookInstalled = hookInstalled
        lock.unlock()
    }

    func toDictionary(socketPath: String, serverRunning: Bool) -> [String: Any] {
        lock.lock()
        let dict: [String: Any] = [
            "ok": true,
            "running": serverRunning,
            "socketPath": socketPath,
            "petState": petState,
            "activeSessions": activeSessions,
            "summary": summary,
            "hookInstalled": hookInstalled,
        ]
        lock.unlock()
        return dict
    }
}

/// Top-level coordinator for the embedded Desktop Pet module.
/// Enforces lazy initialization: when disabled, allocates no windows, timers, or sockets.
@MainActor
final class PetModuleController: NSObject {
    let preferences: PetPreferences

    private static let scalePresets: [(title: String, value: Double)] = [
        ("75%", 0.75),
        ("100%（默认）", 1.0),
        ("125%", 1.25),
        ("150%", 1.5),
    ]

    private let healthStore = PetHealthSnapshotStore()

    private var isStarted = false
    private var currentPack: SpritePack?
    private var petPanel: PetPanel?
    private var canvasView: PetCanvasView?
    private var bubblePanel: BubblePanel?
    private var animator: SpriteAnimator?
    private var stateEngine: SessionStateEngine?
    private var hookServer: LocalHookServer?
    private var hookServerErrorText: String?
    private var settingsWindowController: PetSettingsWindowController?

    private var workspaceObservers: [NSObjectProtocol] = []
    private var defaultObservers: [NSObjectProtocol] = []

    private var lastProxyEnabled: Bool?
    private var lastProxyUpstreamMissing = false

    var activeSocketPath: String {
        hookServer?.socketPath ?? LocalHookServer.defaultSocketPath()
    }

    var isHookServerRunning: Bool {
        hookServer?.isRunning ?? false
    }

    var currentPackDescription: String {
        if let pack = currentPack {
            return pack.isPlaceholder
                ? "\(pack.manifest.displayName)（内置矢量）"
                : "\(pack.manifest.displayName)（\(pack.id)）"
        }
        return "\(preferences.selectedPackId)（未加载）"
    }

    init(preferences: PetPreferences? = nil) {
        self.preferences = preferences ?? .shared
        super.init()
    }

    /// Starts the pet subsystems only if the user has enabled the module.
    func startIfEnabled() {
        guard preferences.isEnabled else { return }
        startSubsystems()
    }

    /// Cleanly tears down all pet subsystems on app termination.
    func shutdown() {
        settingsWindowController?.close()
        guard isStarted else { return }
        stopSubsystems()
    }

    /// Optional lightweight proxy status feed from GemiProxy's status poller.
    /// Never preempts active Antigravity sessions; shows a single gentle notice on abnormal transitions.
    func updateProxyStatus(_ status: DaemonStatus?) {
        guard isStarted, preferences.proxyAlertEnabled else { return }
        let enabled = status?.enabled ?? false
        let upstreamMissing = enabled && (status?.resolved_upstream?.isEmpty ?? true)
        let transitionedToMissing = upstreamMissing && !lastProxyUpstreamMissing

        lastProxyEnabled = enabled
        lastProxyUpstreamMissing = upstreamMissing

        if transitionedToMissing,
           !preferences.hideBubble,
           (stateEngine?.activeSessionCount ?? 0) == 0,
           let panel = petPanel {
            let notice = BubbleMessage(
                style: .alert,
                title: "未检测到系统代理",
                detail: "GemiProxy 已开启，但尚未检测到可用的上游代理。",
                sessionKey: nil,
                isPersistent: false
            )
            bubblePanel?.show(message: notice, relativeTo: panel, autoHideAfter: 5.0)
        }
    }

    /// Populates the "桌宠" submenu attached to GemiProxy's menu bar item.
    func populateSubmenu(_ submenu: NSMenu) {
        submenu.removeAllItems()

        let showItem = NSMenuItem(
            title: "显示桌宠",
            action: #selector(toggleEnabledAction),
            keyEquivalent: ""
        )
        showItem.target = self
        showItem.state = preferences.isEnabled ? .on : .off
        submenu.addItem(showItem)

        let hookInstalled = HookConfigManager.isInstalled(forSocketPath: activeSocketPath)
        let hookTitle: String
        if hookInstalled && (hookServer?.isRunning == true) {
            hookTitle = "启用 Antigravity 联动（已连接）"
        } else if hookInstalled {
            hookTitle = "启用 Antigravity 联动（已配置）"
        } else {
            hookTitle = "启用 Antigravity 联动"
        }
        let hookItem = NSMenuItem(
            title: hookTitle,
            action: #selector(toggleAntigravityHookAction),
            keyEquivalent: ""
        )
        hookItem.target = self
        hookItem.state = hookInstalled ? .on : .off
        submenu.addItem(hookItem)

        let ghostItem = NSMenuItem(
            title: "专注穿透模式",
            action: #selector(toggleGhostModeAction),
            keyEquivalent: ""
        )
        ghostItem.target = self
        ghostItem.state = preferences.isGhostMode ? .on : .off
        ghostItem.isEnabled = preferences.isEnabled
        submenu.addItem(ghostItem)

        let hideBubbleItem = NSMenuItem(
            title: "隐藏头顶气泡（仅保留动作）",
            action: #selector(toggleHideBubbleAction),
            keyEquivalent: ""
        )
        hideBubbleItem.target = self
        hideBubbleItem.state = preferences.hideBubble ? .on : .off
        hideBubbleItem.isEnabled = preferences.isEnabled
        submenu.addItem(hideBubbleItem)

        submenu.addItem(.separator())

        let statusItem = NSMenuItem(title: statusSummaryText(), action: nil, keyEquivalent: "")
        statusItem.isEnabled = false
        submenu.addItem(statusItem)

        submenu.addItem(.separator())

        let settingsItem = NSMenuItem(
            title: "桌宠设置...",
            action: #selector(openSettingsAction),
            keyEquivalent: ""
        )
        settingsItem.target = self
        submenu.addItem(settingsItem)
    }

    // MARK: - State & Lifecycle

    func setEnabled(_ enabled: Bool) {
        guard preferences.isEnabled != enabled else { return }
        preferences.isEnabled = enabled
        if enabled {
            startSubsystems()
        } else {
            stopSubsystems()
        }
    }

    func setAntigravityHookEnabled(_ enabled: Bool) {
        do {
            if enabled {
                try HookConfigManager.install(socketPath: activeSocketPath)
            } else {
                try HookConfigManager.uninstall()
            }
            preferences.antigravityHookEnabled = enabled
            refreshHealthSnapshot()
        } catch {
            showAlert(title: enabled ? "启用 Antigravity 联动失败" : "关闭 Antigravity 联动失败", message: error.localizedDescription)
        }
    }

    func setGhostMode(_ enabled: Bool) {
        preferences.isGhostMode = enabled
        petPanel?.setGhostMode(enabled)
    }

    func setHideBubble(_ hidden: Bool) {
        preferences.hideBubble = hidden
        if hidden {
            bubblePanel?.hide()
        } else if let msg = stateEngine?.bubbleMessage, let panel = petPanel {
            bubblePanel?.show(message: msg, relativeTo: panel)
        }
    }

    func setScale(_ newScale: Double) {
        preferences.scale = newScale
        guard let panel = petPanel, let pack = currentPack else { return }
        panel.applyScale(preferences.scale, basePointSize: pack.manifest.defaultPointSize)
        preferences.savedOrigin = panel.frame.origin
        bubblePanel?.reposition(relativeTo: panel)
    }

    func setLongToolThresholdSeconds(_ seconds: Double) {
        preferences.longToolThresholdSeconds = seconds
        stateEngine?.longToolThresholdSeconds = preferences.longToolThresholdSeconds
    }

    func setDozeTimeoutSeconds(_ seconds: Double) {
        preferences.dozeTimeoutSeconds = seconds
        animator?.dozeTimeoutSeconds = preferences.dozeTimeoutSeconds
    }

    func selectPack(id: String) {
        preferences.selectedPackId = id
        guard isStarted, let panel = petPanel else { return }
        let pack = SpriteSheetLoader.loadPack(id: preferences.selectedPackId)
        currentPack = pack
        canvasView?.clearAlphaMaskCache()
        animator?.updatePack(pack)
        panel.applyScale(preferences.scale, basePointSize: pack.manifest.defaultPointSize)
        preferences.savedOrigin = panel.frame.origin
        bubblePanel?.reposition(relativeTo: panel)
    }

    private func startSubsystems() {
        guard !isStarted else { return }
        isStarted = true

        let pack = SpriteSheetLoader.loadPack(id: preferences.selectedPackId)
        currentPack = pack

        let side = max(64.0, (pack.manifest.defaultPointSize * preferences.scale).rounded())
        let panel = PetPanel(size: CGSize(width: side, height: side))
        let canvas = PetCanvasView(frame: NSRect(origin: .zero, size: CGSize(width: side, height: side)))
        canvas.autoresizingMask = [.width, .height]

        canvas.onSingleClick = { [weak self] in
            self?.handleSingleClick()
        }
        canvas.onDoubleClick = { [weak self] in
            self?.handleDoubleClick()
        }
        canvas.onDragMoved = { [weak self] _ in
            guard let self, let panel = self.petPanel else { return }
            self.animator?.wakeFromDozeIfNeeded()
            self.bubblePanel?.reposition(relativeTo: panel)
        }
        canvas.onDragEnded = { [weak self] _ in
            guard let self, let panel = self.petPanel else { return }
            let clamped = panel.clampToVisibleScreen(snapToEdges: true)
            self.preferences.savedOrigin = clamped
            self.bubblePanel?.reposition(relativeTo: panel)
        }
        canvas.contextMenuProvider = { [weak self] in
            self?.buildContextMenu() ?? NSMenu()
        }

        panel.contentView = canvas
        panel.restoreOrPlaceDefault(savedOrigin: preferences.savedOrigin)
        panel.setGhostMode(preferences.isGhostMode)

        let bubble = BubblePanel()

        let spriteAnimator = SpriteAnimator(
            pack: pack,
            dozeTimeoutSeconds: preferences.dozeTimeoutSeconds
        )
        spriteAnimator.onFrame = { [weak canvas] image in
            canvas?.setFrameImage(image)
        }
        spriteAnimator.onStateChanged = { [weak self] _ in
            self?.refreshHealthSnapshot()
        }

        let engine = SessionStateEngine()
        engine.longToolThresholdSeconds = preferences.longToolThresholdSeconds
        engine.onStateChange = { [weak self] newState, bubbleMessage in
            self?.applyEngineUpdate(state: newState, bubbleMessage: bubbleMessage)
        }

        let server = LocalHookServer()
        let healthStoreRef = healthStore
        let socketPath = server.socketPath
        server.healthProvider = { [weak server] in
            healthStoreRef.toDictionary(
                socketPath: socketPath,
                serverRunning: server?.isRunning ?? false
            )
        }
        server.onHookPayload = { [weak self] payload in
            guard let event = HookEvent.decode(from: payload) else { return }
            Task { @MainActor [weak self] in
                self?.stateEngine?.handle(event: event)
            }
        }

        petPanel = panel
        canvasView = canvas
        bubblePanel = bubble
        animator = spriteAnimator
        stateEngine = engine
        hookServer = server

        do {
            try server.start()
            hookServerErrorText = nil
        } catch {
            hookServerErrorText = error.localizedDescription
        }

        if preferences.antigravityHookEnabled,
           !HookConfigManager.isInstalled(forSocketPath: server.socketPath) {
            try? HookConfigManager.install(socketPath: server.socketPath)
        }

        registerSystemObservers()
        engine.startWatchdog()
        spriteAnimator.start()
        refreshHealthSnapshot()
        panel.orderFrontRegardless()
    }

    private func stopSubsystems() {
        guard isStarted else { return }
        isStarted = false

        if let origin = petPanel?.frame.origin {
            preferences.savedOrigin = origin
        }

        unregisterSystemObservers()

        hookServer?.stop()
        hookServer = nil
        hookServerErrorText = nil

        stateEngine?.stopWatchdog()
        stateEngine = nil

        animator?.stop()
        animator = nil

        bubblePanel?.hide()
        bubblePanel?.close()
        bubblePanel = nil

        canvasView?.clearAlphaMaskCache()
        canvasView = nil

        petPanel?.orderOut(nil)
        petPanel?.close()
        petPanel = nil

        currentPack = nil
        lastProxyEnabled = nil
        lastProxyUpstreamMissing = false
    }

    private func applyEngineUpdate(state newState: PetState, bubbleMessage: BubbleMessage?) {
        if let animator {
            if !(newState == .idle && animator.currentState == .doze) {
                if newState == .cheering {
                    animator.setState(.cheering, duration: 5.0, revertTo: .idle)
                } else {
                    animator.setState(newState)
                }
            }
        }

        if preferences.hideBubble {
            bubblePanel?.hide()
        } else if let bubbleMessage, let panel = petPanel {
            bubblePanel?.show(message: bubbleMessage, relativeTo: panel)
        } else {
            bubblePanel?.hide()
        }

        refreshHealthSnapshot()
    }

    private func refreshHealthSnapshot() {
        let state = animator?.currentState ?? stateEngine?.globalState ?? .idle
        let sessions = stateEngine?.activeSessionCount ?? 0
        let summary = stateEngine?.statusSummaryLine ?? "暂无活跃会话"
        let installed = HookConfigManager.isInstalled(forSocketPath: activeSocketPath)
        healthStore.update(
            petState: state,
            activeSessions: sessions,
            summary: summary,
            hookInstalled: installed
        )
    }

    // MARK: - Interaction Handlers

    private func handleSingleClick() {
        stateEngine?.acknowledgeAlert()
        animator?.wakeFromDozeIfNeeded()
        showTaskSummaryBubble()
    }

    private func handleDoubleClick() {
        animator?.setState(.cheering, duration: 2.0, revertTo: stateEngine?.globalState ?? .idle)
        if !preferences.hideBubble, let panel = petPanel {
            let msg = BubbleMessage(
                style: .cheering,
                title: "随时待命～",
                detail: nil,
                sessionKey: nil,
                isPersistent: false
            )
            bubblePanel?.show(message: msg, relativeTo: panel, autoHideAfter: 2.0)
        }
    }

    private func showTaskSummaryBubble() {
        guard let panel = petPanel else { return }
        let snapshot = stateEngine?.primarySessionSnapshot()
        let summaryBubble = TranscriptTailReader.buildClickSummary(snapshot: snapshot)
        bubblePanel?.show(message: summaryBubble, relativeTo: panel, autoHideAfter: 6.0)
    }

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu()

        let header = NSMenuItem(title: statusSummaryText(), action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let summaryItem = NSMenuItem(
            title: "查看最近任务摘要",
            action: #selector(showSummaryAction),
            keyEquivalent: ""
        )
        summaryItem.target = self
        menu.addItem(summaryItem)

        menu.addItem(.separator())

        let ghostItem = NSMenuItem(
            title: "专注穿透模式",
            action: #selector(toggleGhostModeAction),
            keyEquivalent: ""
        )
        ghostItem.target = self
        ghostItem.state = preferences.isGhostMode ? .on : .off
        menu.addItem(ghostItem)

        let hideBubbleItem = NSMenuItem(
            title: "隐藏头顶气泡（仅保留动作）",
            action: #selector(toggleHideBubbleAction),
            keyEquivalent: ""
        )
        hideBubbleItem.target = self
        hideBubbleItem.state = preferences.hideBubble ? .on : .off
        menu.addItem(hideBubbleItem)

        // Scale submenu
        let scaleMenu = NSMenu()
        for preset in Self.scalePresets {
            let item = NSMenuItem(
                title: preset.title,
                action: #selector(selectScalePresetAction(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = NSNumber(value: preset.value)
            item.state = abs(preferences.scale - preset.value) < 0.01 ? .on : .off
            scaleMenu.addItem(item)
        }
        let scaleRoot = NSMenuItem(title: "缩放比例", action: nil, keyEquivalent: "")
        scaleRoot.submenu = scaleMenu
        menu.addItem(scaleRoot)

        // Action preview submenu
        let previewMenu = NSMenu()
        for state in PetState.allCases {
            let item = NSMenuItem(
                title: state.displayName,
                action: #selector(previewStateAction(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = state.rawValue
            item.state = animator?.currentState == state ? .on : .off
            previewMenu.addItem(item)
        }
        let previewRoot = NSMenuItem(title: "动作预览", action: nil, keyEquivalent: "")
        previewRoot.submenu = previewMenu
        menu.addItem(previewRoot)

        menu.addItem(.separator())

        let hookInstalled = HookConfigManager.isInstalled(forSocketPath: activeSocketPath)
        let hookItem = NSMenuItem(
            title: "启用 Antigravity 联动",
            action: #selector(toggleAntigravityHookAction),
            keyEquivalent: ""
        )
        hookItem.target = self
        hookItem.state = hookInstalled ? .on : .off
        menu.addItem(hookItem)

        let settingsItem = NSMenuItem(
            title: "桌宠设置...",
            action: #selector(openSettingsAction),
            keyEquivalent: ""
        )
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let hidePetItem = NSMenuItem(
            title: "隐藏桌宠",
            action: #selector(hidePetAction),
            keyEquivalent: ""
        )
        hidePetItem.target = self
        menu.addItem(hidePetItem)

        return menu
    }

    // MARK: - Sleep, Lock & Screen Observers

    private func registerSystemObservers() {
        unregisterSystemObservers()

        let wsCenter = NSWorkspace.shared.notificationCenter
        let suspendNames: [NSNotification.Name] = [
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification,
        ]
        for name in suspendNames {
            let token = wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.animator?.suspend()
                    self?.stateEngine?.suspendWatchdog()
                }
            }
            workspaceObservers.append(token)
        }

        let resumeNames: [NSNotification.Name] = [
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification,
        ]
        for name in resumeNames {
            let token = wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.animator?.resume()
                    self?.stateEngine?.resumeWatchdog()
                }
            }
            workspaceObservers.append(token)
        }

        let screenToken = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let panel = self.petPanel else { return }
                let clamped = panel.clampToVisibleScreen(snapToEdges: false)
                self.preferences.savedOrigin = clamped
                self.bubblePanel?.reposition(relativeTo: panel)
            }
        }
        defaultObservers.append(screenToken)
    }

    private func unregisterSystemObservers() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        for token in workspaceObservers {
            wsCenter.removeObserver(token)
        }
        workspaceObservers.removeAll()

        for token in defaultObservers {
            NotificationCenter.default.removeObserver(token)
        }
        defaultObservers.removeAll()
    }

    private func statusSummaryText() -> String {
        guard preferences.isEnabled else {
            return "○ 桌宠已关闭（0 占用）"
        }
        if let err = hookServerErrorText {
            return "● 桌宠运行中 · Socket 异常（\(HookEvent.truncateSingleLine(err, limit: 22))）"
        }
        if let engine = stateEngine, engine.activeSessionCount > 0 {
            return "● \(engine.statusSummaryLine)"
        }
        let stateText = animator?.currentState.displayName ?? PetState.idle.displayName
        if lastProxyEnabled == true && lastProxyUpstreamMissing {
            return "● 桌宠运行中（\(stateText)）· 未检测到系统代理"
        }
        return "● 桌宠运行中 · \(stateText)"
    }

    private func showAlert(title: String, message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    // MARK: - Menu Actions

    @objc private func toggleEnabledAction() {
        setEnabled(!preferences.isEnabled)
    }

    @objc private func hidePetAction() {
        setEnabled(false)
    }

    @objc private func showSummaryAction() {
        showTaskSummaryBubble()
    }

    @objc private func toggleAntigravityHookAction() {
        let installed = HookConfigManager.isInstalled(forSocketPath: activeSocketPath)
        setAntigravityHookEnabled(!installed)
    }

    @objc private func toggleGhostModeAction() {
        setGhostMode(!preferences.isGhostMode)
    }

    @objc private func toggleHideBubbleAction() {
        setHideBubble(!preferences.hideBubble)
    }

    @objc private func selectScalePresetAction(_ sender: NSMenuItem) {
        guard let num = sender.representedObject as? NSNumber else { return }
        setScale(num.doubleValue)
    }

    @objc private func previewStateAction(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let state = PetState(rawValue: raw) else {
            return
        }
        if state == .cheering {
            animator?.setState(.cheering, duration: 2.5, revertTo: .idle)
        } else {
            animator?.setState(state)
        }
        if !preferences.hideBubble, let panel = petPanel {
            let previewBubble: BubbleMessage?
            switch state {
            case .thinking:
                previewBubble = BubbleMessage(style: .info, title: "正在思考中…", detail: "动作预览", sessionKey: nil, isPersistent: false)
            case .working:
                previewBubble = BubbleMessage(style: .working, title: "正在执行工具…", detail: "run_command (build.sh)", sessionKey: nil, isPersistent: false)
            case .alert:
                previewBubble = BubbleMessage(style: .alert, title: "需要你的关注！", detail: "命令报错或等待确认", sessionKey: nil, isPersistent: false)
            case .cheering:
                previewBubble = BubbleMessage(style: .cheering, title: "搞定啦～快来看看成果！", detail: nil, sessionKey: nil, isPersistent: false)
            case .idle, .doze:
                previewBubble = nil
            }
            if let msg = previewBubble {
                bubblePanel?.show(message: msg, relativeTo: panel, autoHideAfter: 3.5)
            } else {
                bubblePanel?.hide()
            }
        }
    }

    @objc private func openSettingsAction() {
        if settingsWindowController == nil {
            settingsWindowController = PetSettingsWindowController(controller: self)
        }
        settingsWindowController?.show()
    }
}
