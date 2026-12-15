# GemiProxy 基米代

<p align="center">
  <img src="assets/preview.jpg" alt="GemiProxy Icons" width="720" />
</p>

超轻量级 macOS 原生菜单栏透明代理工具，专门解决 Google **Gemini.app**（基于 `grpc-swift` + `Network.framework` `NWConnection`）无视 macOS 系统代理与终端环境变量的问题，**无需开启全局 TUN 模式**，也**无需修改 Clash Verge / Surge 等现有代理软件配置**。
同时对**Antigravity 反重力桌面端**也生效。

## 核心特性

- **极致轻量**：纯 Swift 原生菜单栏托盘（无 Electron/WebView，不占 Dock）+ 纯 Rust 单文件转发引擎，整包 **< 5 MB**，常驻内存 **~10–15 MB**，关闭开关时接近 **0% CPU**。
- **零侵入 `pf` 管理**：
  - 使用独立子锚点 `com.apple/gemiproxy`，**绝不修改用户的 `/etc/pf.conf`**；
  - 使用 `pfctl -E` / `-X <token>` 引用计数，退出或关闭时不会误关用户自带防火墙或其他软件的 `pf` 规则；
  - 使用 `198.19.200.0/24` Fake-IP 网段，完全避开 Clash 默认的 `198.18.0.0/16`。
- **可自定义目标域名（多选预设 + 手动编辑，实时热生效）**：
  - 托盘菜单 **「目标域名管理」** 内置多选预设，可同时勾选接管多个 AI 客户端流量：
    - **Gemini**：`googleapis.com`、`google.com`（默认开启）
    - **ChatGPT**：`openai.com`、`chatgpt.com`、`oaistatic.com`、`oaiusercontent.com`、`oaistatsig.com`
  - 同时保留 **「编辑域名列表...」**（`⌘D`，多行编辑器，支持 `#` 注释与 `*.` 前缀），保存后立刻动态更新 `/etc/resolver/` 并刷新系统 DNS 缓存，无需重启。
- **免密一键开关**：首次开启时弹出一次管理员密码框安装 `LaunchDaemon`，之后在菜单栏点开关即可秒切，无需重复输密码。
- **自动跟随系统代理**：自动通过 `scutil --proxy` 读取当前 macOS 系统代理（支持 Clash Verge、Surge、V2Ray 等的 HTTP / SOCKS5 代理），也支持手动指定。
- **反重力 SSD 防护（`Agy_ssd_guard`，临时特性）**：针对 Antigravity 后台长命令写入 `task-N.log` 的全量覆写问题，可在菜单栏一键创建用户态 RAM Disk（`/Volumes/AG_RAMLOG`，默认 128 MB，支持 **50 MB – 1 GB** 随时调节），自动将 `~/.gemini/antigravity/brain/<id>/.system_generated/tasks` 迁入内存盘并实时监听新会话，通过 macOS `IOKit` 实时统计本次及累计已防护的 SSD 写入量；关闭或退出应用时自动回迁日志并卸载内存盘释放内存。

## 目录结构

```text
GemiProxy/
├── daemon/                  # Rust 后台转发引擎 (gemiproxyd)
│   ├── Cargo.toml
│   └── src/
│       ├── main.rs          # 入口（支持 --daemon / --run / --clean）
│       ├── dns.rs           # 极简 RFC 1035 Fake-IP DNS (198.19.200.0/24)
│       ├── pf.rs            # pf 子锚点管理 + /etc/resolver + DIOCNATLOOK
│       ├── proxy.rs         # 透明 TCP 转发 + HTTP CONNECT / SOCKS5 + 系统代理探测
│       └── ipc.rs           # Unix Socket (/var/run/gemiproxyd.sock) 控制接口
├── app/                     # 纯 Swift macOS 菜单栏应用 (GemiProxy.app)
│   ├── Info.plist
│   └── Sources/
│       ├── main.swift       # NSStatusItem 托盘菜单与开关
│       ├── AgySsdGuard.swift # 反重力 SSD 防护（RAM Disk 挂载、会话软链接监听与回迁）
│       ├── IPCClient.swift  # Unix Socket 客户端
│       └── ServiceInstaller.swift  # LaunchDaemon 一键安装/卸载
└── build.sh                 # 一键编译打包脚本（支持 Universal & DMG）
```

## 在 macOS 上编译与打包

环境要求：Xcode Command Line Tools（`xcode-select --install`）与 Rust（`rustup`）。

```bash
cd GemiProxy
chmod +x build.sh

# 1. 编译当前架构的 GemiProxy.app
./build.sh

# 2. 分开编译 Apple Silicon 与 Intel 两个独立安装包（推荐分开分发）
./build.sh --all --dmg
# 也可单独编译某一架构：
# ./build.sh --arm64 --dmg
# ./build.sh --intel --dmg

# 3. 编译 Apple Silicon + Intel 通用版本并生成单个 DMG
./build.sh --universal --dmg
```

构建产物位于 `dist/`：
- 默认 / `--universal`：`dist/GemiProxy.app` 与 `dist/GemiProxy.dmg`
- `--arm64`：`dist/arm64/GemiProxy.app` 与 `dist/GemiProxy-arm64.dmg`
- `--intel`：`dist/x86_64/GemiProxy.app` 与 `dist/GemiProxy-x86_64.dmg`
- `--all`：同时生成上述两份独立的 `.app` 和 `.dmg`

## 使用方式

1. 确保你的本地代理软件（如 Clash Verge）已开启 **系统代理（System Proxy）**（无需开 TUN，也无需改配置）。
2. 双击运行 `GemiProxy.app`，右上角菜单栏会出现盾牌图标。
3. 点击 **「启用 GemiProxy」**（首次会提示输入一次管理员密码安装后台服务）。
4. 重新打开 **Gemini.app**，即可正常通过代理对话。

> **命令行快速调试（不装托盘）**：
> ```bash
> sudo ./daemon/target/release/gemiproxyd --run
> # 或手动指定上游代理：
> sudo ./daemon/target/release/gemiproxyd --run --proxy socks5://127.0.0.1:7897
> # 异常退出后手动清理 pf 与 /etc/resolver：
> sudo ./daemon/target/release/gemiproxyd --clean
> ```

## 无开发者账号分发提示

由于未经过 Apple 公证（Notarization），其他 Mac 用户下载后首次打开可能会遇到「无法验证开发者」提示，执行一次以下命令即可正常打开：

```bash
xattr -dr com.apple.quarantine /Applications/GemiProxy.app
```
