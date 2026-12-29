import AppKit
import Combine
import Darwin
import SwiftUI

/// Standalone settings window controller for the Desktop Pet module.
/// Strictly targets macOS 13.0+ and bare `swiftc` (uses ObservableObject + @Published, zero Swift macros).
@MainActor
final class PetSettingsWindowController {
    private var window: NSWindow?
    private weak var controller: PetModuleController?
    private var viewModel: PetSettingsViewModel?

    init(controller: PetModuleController) {
        self.controller = controller
    }

    func show() {
        guard let controller else { return }

        if let existing = window {
            viewModel?.refreshExternalState()
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let vm = PetSettingsViewModel(controller: controller)
        viewModel = vm

        let rootView = PetSettingsView(
            preferences: controller.preferences,
            viewModel: vm,
            controller: controller
        )
        let hostingView = NSHostingView(rootView: rootView)

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 490, height: 530),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = "桌宠设置"
        win.isReleasedWhenClosed = false
        win.contentView = hostingView
        win.center()

        window = win
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func close() {
        window?.close()
    }
}

@MainActor
private final class PetSettingsViewModel: ObservableObject {
    @Published var hookInstalled: Bool = false
    @Published var availablePacks: [String] = []
    @Published var connectivityStatus: String = ""
    @Published var connectivityOK: Bool? = nil
    @Published var isTestingConnectivity: Bool = false

    private unowned let controller: PetModuleController

    init(controller: PetModuleController) {
        self.controller = controller
        refreshExternalState()
    }

    func refreshExternalState() {
        hookInstalled = HookConfigManager.isInstalled(forSocketPath: controller.activeSocketPath)
        availablePacks = SpriteSheetLoader.availablePackIDs()
    }

    func toggleAntigravityHook(_ enabled: Bool) {
        controller.setAntigravityHookEnabled(enabled)
        refreshExternalState()
    }

    func runConnectivityTest() {
        let socketPath = controller.activeSocketPath
        isTestingConnectivity = true
        connectivityStatus = ""
        connectivityOK = nil

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Self.probeHealthOverUDS(socketPath: socketPath)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isTestingConnectivity = false
                self.connectivityOK = result.ok
                self.connectivityStatus = result.message
            }
        }
    }

    /// Native POSIX AF_UNIX `GET /health` probe with sub-millisecond latency measurement.
    nonisolated private static func probeHealthOverUDS(socketPath: String) -> (ok: Bool, message: String) {
        let t0 = CFAbsoluteTimeGetCurrent()

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return (false, "无法创建 Socket")
        }
        defer { close(fd) }

        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var timeout = timeval(tv_sec: 0, tv_usec: 500_000)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard bytes.count <= maxLen else {
            return (false, "Socket 路径超长")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawPtr in
            rawPtr.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, b) in bytes.enumerated() { rawPtr[i] = b }
        }

        let connRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connRes == 0 else {
            return (false, "未连接（请先开启「显示桌宠」）")
        }

        let req = "GET /health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
        _ = req.withCString { cstr in
            write(fd, cstr, strlen(cstr))
        }

        var responseData = Data()
        var buf = [UInt8](repeating: 0, count: 2048)
        while true {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            responseData.append(contentsOf: buf[0..<n])
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        guard let text = String(data: responseData, encoding: .utf8),
              let splitRange = text.range(of: "\r\n\r\n") else {
            return (false, "响应格式异常")
        }

        let bodyText = String(text[splitRange.upperBound...])
        if let bodyData = bodyText.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any],
           let ok = json["ok"] as? Bool, ok {
            let sessions = json["activeSessions"] as? Int ?? 0
            return (true, String(format: "连接正常（%.1f ms）· 活跃会话 %d", elapsedMs, sessions))
        }
        return (false, "服务端返回异常")
    }
}

private struct PetSettingsView: View {
    @ObservedObject var preferences: PetPreferences
    @ObservedObject var viewModel: PetSettingsViewModel
    unowned let controller: PetModuleController

    private let scalePresets: [Double] = [0.75, 1.0, 1.25, 1.5]
    private let longToolOptions: [(label: String, value: Double)] = [
        ("关闭", 0),
        ("15 秒", 15),
        ("30 秒（默认）", 30),
        ("60 秒", 60),
        ("120 秒", 120),
    ]
    private let dozeOptions: [(label: String, value: Double)] = [
        ("30 秒", 30),
        ("60 秒（默认）", 60),
        ("120 秒", 120),
        ("300 秒", 300),
    ]

    var body: some View {
        Form {
            Section("常规与外观") {
                Toggle("显示桌宠", isOn: Binding(
                    get: { preferences.isEnabled },
                    set: {
                        controller.setEnabled($0)
                        viewModel.refreshExternalState()
                    }
                ))

                Toggle("专注穿透模式（半透明且鼠标穿透）", isOn: Binding(
                    get: { preferences.isGhostMode },
                    set: { controller.setGhostMode($0) }
                ))
                .disabled(!preferences.isEnabled)

                Toggle("隐藏头顶气泡（仅保留动作）", isOn: Binding(
                    get: { preferences.hideBubble },
                    set: { controller.setHideBubble($0) }
                ))
                .disabled(!preferences.isEnabled)

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("缩放比例")
                        Spacer()
                        Text("\(Int((preferences.scale * 100).rounded()))%")
                            .foregroundColor(.secondary)
                            .monospacedDigit()
                    }
                    Slider(
                        value: Binding(
                            get: { preferences.scale },
                            set: { controller.setScale($0) }
                        ),
                        in: PetPreferences.minScale...PetPreferences.maxScale,
                        step: 0.05
                    )
                    HStack(spacing: 8) {
                        ForEach(scalePresets, id: \.self) { preset in
                            Button("\(Int((preset * 100).rounded()))%") {
                                controller.setScale(preset)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("当前形象包")
                        Spacer()
                        Text(controller.currentPackDescription)
                            .foregroundColor(.secondary)
                    }

                    if viewModel.availablePacks.count > 1 {
                        Picker("切换角色包", selection: Binding(
                            get: { preferences.selectedPackId },
                            set: { controller.selectPack(id: $0) }
                        )) {
                            ForEach(viewModel.availablePacks, id: \.self) { packId in
                                Text(packId).tag(packId)
                            }
                        }
                    }

                    HStack {
                        Text("支持将自定义 4×3 精灵图包放入用户 Packs 目录")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                        Button("打开目录") {
                            openUserPacksDirectory()
                        }
                        .controlSize(.small)
                    }
                }
            }

            Section("状态与节电") {
                Picker("长耗时工具提醒阈值", selection: Binding(
                    get: { preferences.longToolThresholdSeconds },
                    set: { controller.setLongToolThresholdSeconds($0) }
                )) {
                    ForEach(longToolOptions, id: \.value) { opt in
                        Text(opt.label).tag(opt.value)
                    }
                }

                Picker("静置自动打盹时长", selection: Binding(
                    get: { preferences.dozeTimeoutSeconds },
                    set: { controller.setDozeTimeoutSeconds($0) }
                )) {
                    ForEach(dozeOptions, id: \.value) { opt in
                        Text(opt.label).tag(opt.value)
                    }
                }

                Toggle("GemiProxy 代理异常时轻量提示", isOn: $preferences.proxyAlertEnabled)
            }

            Section("Antigravity App 联动") {
                Toggle("启用 Antigravity 联动（写入 ~/.gemini/config/hooks.json）", isOn: Binding(
                    get: { viewModel.hookInstalled },
                    set: { viewModel.toggleAntigravityHook($0) }
                ))

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Unix Socket")
                        Spacer()
                        Text(controller.isHookServerRunning ? "监听中" : "未启动")
                            .foregroundColor(controller.isHookServerRunning ? .green : .secondary)
                    }
                    Text(controller.activeSocketPath)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                }

                HStack {
                    Button(viewModel.isTestingConnectivity ? "正在测试…" : "测试连通性") {
                        viewModel.runConnectivityTest()
                    }
                    .disabled(viewModel.isTestingConnectivity)

                    Spacer()

                    if !viewModel.connectivityStatus.isEmpty {
                        Text(viewModel.connectivityStatus)
                            .font(.caption)
                            .foregroundColor(viewModel.connectivityOK == true ? .green : .red)
                            .lineLimit(2)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 460, minHeight: 500)
        .onAppear {
            viewModel.refreshExternalState()
        }
    }

    private func openUserPacksDirectory() {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return
        }
        let packsDir = appSupport.appendingPathComponent("GemiProxy/Packs", isDirectory: true)
        try? FileManager.default.createDirectory(at: packsDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(packsDir)
    }
}
