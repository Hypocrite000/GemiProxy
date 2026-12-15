import AppKit
import Foundation
import Darwin
import IOKit

struct AgySsdGuardStatus {
    let enabled: Bool
    let mounted: Bool
    let configuredSizeMB: Int
    let totalBytes: Int64
    let usedBytes: Int64
    let protectedSessionCount: Int
    let sessionSavedWriteBytes: UInt64
    let totalSavedWriteBytes: UInt64
    let isBusy: Bool
    let lastError: String?

    var formattedUsage: String {
        let usedMB = Double(usedBytes) / (1024.0 * 1024.0)
        let totalMB = totalBytes > 0
            ? Double(totalBytes) / (1024.0 * 1024.0)
            : Double(configuredSizeMB)
        return String(format: "%.1f MB / %.0f MB", usedMB, totalMB)
    }

    static func formatBytes(_ bytes: UInt64) -> String {
        if bytes == 0 { return "0 B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024.0 {
            return kb < 10.0 ? String(format: "%.1f KB", kb) : String(format: "%.0f KB", kb)
        }
        let mb = kb / 1024.0
        if mb < 1024.0 {
            return String(format: "%.1f MB", mb)
        }
        let gb = mb / 1024.0
        return String(format: "%.2f GB", gb)
    }
}

/// Self-contained macOS RAM Disk guard for Antigravity task-N.log write amplification.
/// Mounts a user-space HFS+ RAM disk at `/Volumes/AG_RAMLOG` and symlinks
/// `~/.gemini/antigravity/brain/<id>/.system_generated/tasks` onto it.
final class AgySsdGuard {
    static let shared = AgySsdGuard()

    static let volumeName = "AG_RAMLOG"
    static let volumePath = "/Volumes/AG_RAMLOG"
    static let minSizeMB = 50
    static let maxSizeMB = 1024
    static let defaultSizeMB = 128
    static let presetSizesMB = [64, 128, 256, 512, 1024]

    private let defaults = UserDefaults.standard
    private let keyEnabled = "GemiProxy.AgySsdGuard.Enabled"
    private let keySizeMB = "GemiProxy.AgySsdGuard.SizeMB"
    private let keyPersistedSavedBytes = "GemiProxy.AgySsdGuard.PersistedSavedBytes"

    private let workQueue = DispatchQueue(label: "com.gemiproxy.agy-ssd-guard", qos: .utility)
    private let stateLock = NSLock()

    private var _isBusy = false
    private var _lastError: String?
    private var _protectedCount = 0
    private var _sessionWriteBaseline: UInt64?
    private var _lastKnownSessionSaved: UInt64 = 0

    private var dirWatcher: DispatchSourceFileSystemObject?
    private var watchedFD: Int32 = -1
    private var fallbackTimer: DispatchSourceTimer?
    private var pendingSyncWorkItem: DispatchWorkItem?

    /// Invoked on the main queue whenever status changes.
    var onStatusChange: (() -> Void)?

    private init() {}

    // MARK: - Persisted Preferences

    var isEnabledPreference: Bool {
        get { defaults.bool(forKey: keyEnabled) }
        set { defaults.set(newValue, forKey: keyEnabled) }
    }

    var configuredSizeMB: Int {
        get {
            let stored = defaults.integer(forKey: keySizeMB)
            if stored == 0 { return Self.defaultSizeMB }
            return Self.clampSizeMB(stored)
        }
        set {
            defaults.set(Self.clampSizeMB(newValue), forKey: keySizeMB)
        }
    }

    var persistedSavedWriteBytes: UInt64 {
        get {
            let v = defaults.object(forKey: keyPersistedSavedBytes) as? Int64 ?? 0
            return v > 0 ? UInt64(v) : 0
        }
        set {
            let clamped = min(newValue, UInt64(Int64.max))
            defaults.set(Int64(clamped), forKey: keyPersistedSavedBytes)
        }
    }

    static func clampSizeMB(_ mb: Int) -> Int {
        max(minSizeMB, min(maxSizeMB, mb))
    }

    /// Optional override for isolated testing (defaults to `~/.gemini/antigravity/brain`).
    var brainDirectoryURLOverride: URL?

    private var brainDirectoryURL: URL {
        brainDirectoryURLOverride ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity/brain", isDirectory: true)
    }

    // MARK: - Public API

    func currentStatus() -> AgySsdGuardStatus {
        let mounted = isVolumeMounted()
        let (total, used) = mounted ? volumeUsageBytes() : (0, 0)
        let rawWriteBytes = mounted ? queryRamDiskWriteBytes() : nil

        stateLock.lock()
        let busy = _isBusy
        let err = _lastError
        let count = mounted ? countProtectedSessions() : _protectedCount
        _protectedCount = count

        let sessionSaved: UInt64
        if mounted, let raw = rawWriteBytes {
            if let base = _sessionWriteBaseline {
                let delta = raw >= base ? (raw - base) : 0
                _lastKnownSessionSaved = delta
                sessionSaved = delta
            } else {
                _sessionWriteBaseline = raw
                _lastKnownSessionSaved = 0
                sessionSaved = 0
            }
        } else {
            sessionSaved = 0
        }
        let totalSaved = persistedSavedWriteBytes &+ sessionSaved
        stateLock.unlock()

        return AgySsdGuardStatus(
            enabled: isEnabledPreference && mounted,
            mounted: mounted,
            configuredSizeMB: configuredSizeMB,
            totalBytes: total,
            usedBytes: used,
            protectedSessionCount: count,
            sessionSavedWriteBytes: sessionSaved,
            totalSavedWriteBytes: totalSaved,
            isBusy: busy,
            lastError: err
        )
    }

    func resetSavedWriteStats() {
        workQueue.async { [weak self] in
            guard let self = self else { return }
            let currentRaw = self.isVolumeMounted() ? self.queryRamDiskWriteBytes() : nil
            self.stateLock.lock()
            self.persistedSavedWriteBytes = 0
            self._sessionWriteBaseline = currentRaw
            self._lastKnownSessionSaved = 0
            self.stateLock.unlock()
            self.notifyMain()
        }
    }

    /// Called on app launch: re-enables protection if the user left it enabled previously,
    /// or heals any dangling symlinks left over from an unclean shutdown / reboot.
    func restoreStateOnLaunch() {
        workQueue.async { [weak self] in
            guard let self = self else { return }
            if self.isEnabledPreference {
                _ = self.enableLocked()
            } else if !self.isVolumeMounted() {
                // Heal any dangling symlinks pointing to /Volumes/AG_RAMLOG
                self.restoreSessionsLocked()
            }
            self.notifyMain()
        }
    }

    func enable(completion: @escaping (Result<AgySsdGuardStatus, Error>) -> Void) {
        workQueue.async { [weak self] in
            guard let self = self else { return }
            self.isEnabledPreference = true
            let result = self.enableLocked()
            let status = self.currentStatus()
            self.notifyMain()
            DispatchQueue.main.async {
                switch result {
                case .success:
                    completion(.success(status))
                case .failure(let err):
                    self.isEnabledPreference = false
                    completion(.failure(err))
                }
            }
        }
    }

    func disable(completion: @escaping (Result<AgySsdGuardStatus, Error>) -> Void) {
        workQueue.async { [weak self] in
            guard let self = self else { return }
            self.isEnabledPreference = false
            let result = self.disableLocked()
            let status = self.currentStatus()
            self.notifyMain()
            DispatchQueue.main.async {
                switch result {
                case .success:
                    completion(.success(status))
                case .failure(let err):
                    completion(.failure(err))
                }
            }
        }
    }

    func syncNow(completion: @escaping (Result<Int, Error>) -> Void) {
        workQueue.async { [weak self] in
            guard let self = self else { return }
            guard self.isVolumeMounted() else {
                let err = self.makeError("内存盘未挂载，请先启用反重力 SSD 防护")
                DispatchQueue.main.async { completion(.failure(err)) }
                return
            }
            let count = self.syncSessionsLocked()
            self.setState(protectedCount: count)
            self.notifyMain()
            DispatchQueue.main.async { completion(.success(count)) }
        }
    }

    func setSizeMB(_ rawSizeMB: Int, completion: @escaping (Result<AgySsdGuardStatus, Error>) -> Void) {
        let newSize = Self.clampSizeMB(rawSizeMB)
        workQueue.async { [weak self] in
            guard let self = self else { return }
            let previousSize = self.configuredSizeMB
            if !self.isVolumeMounted() {
                self.configuredSizeMB = newSize
                let status = self.currentStatus()
                self.notifyMain()
                DispatchQueue.main.async { completion(.success(status)) }
                return
            }

            if newSize == previousSize {
                let status = self.currentStatus()
                DispatchQueue.main.async { completion(.success(status)) }
                return
            }

            let result = self.resizeLocked(from: previousSize, to: newSize)
            let status = self.currentStatus()
            self.notifyMain()
            DispatchQueue.main.async {
                switch result {
                case .success:
                    completion(.success(status))
                case .failure(let err):
                    completion(.failure(err))
                }
            }
        }
    }

    /// Synchronously restores all sessions back to disk and detaches the RAM disk.
    /// Used on app termination (`clearPreference: false`) and service uninstall (`clearPreference: true`).
    func shutdownSynchronously(clearPreference: Bool) {
        workQueue.sync {
            if clearPreference {
                self.isEnabledPreference = false
            }
            if self.isVolumeMounted() || self.hasAnyManagedSymlink() {
                _ = self.disableLocked()
            } else {
                self.stopWatchersLocked()
            }
        }
    }

    // MARK: - Core Operations (workQueue only)

    private func enableLocked() -> Result<Void, Error> {
        setState(isBusy: true, lastError: nil)
        notifyMain()
        defer {
            setState(isBusy: false)
        }

        if !isVolumeMounted() {
            if case .failure(let err) = mountRamDisk(sizeMB: configuredSizeMB) {
                setState(lastError: err.localizedDescription)
                return .failure(err)
            }
        }

        ensureNoSpotlightIndex()
        let count = syncSessionsLocked()
        resetSessionWriteBaselineLocked()
        setState(protectedCount: count, lastError: nil)
        startWatchersLocked()
        return .success(())
    }

    private func disableLocked() -> Result<Void, Error> {
        setState(isBusy: true, lastError: nil)
        notifyMain()
        defer {
            setState(isBusy: false)
        }

        stopWatchersLocked()
        flushSessionSavedWritesLocked()
        restoreSessionsLocked()

        if isVolumeMounted() {
            if case .failure(let err) = unmountRamDisk() {
                setState(lastError: err.localizedDescription)
                return .failure(err)
            }
        }

        setState(protectedCount: 0, lastError: nil)
        return .success(())
    }

    private func resizeLocked(from oldSizeMB: Int, to newSizeMB: Int) -> Result<Void, Error> {
        setState(isBusy: true, lastError: nil)
        notifyMain()
        defer {
            setState(isBusy: false)
        }

        // Guard against shrinking below current usage (reserve ~15% for HFS+ metadata overhead)
        let (_, usedBytes) = volumeUsageBytes()
        let safeLimitBytes = Int64(newSizeMB) * 1024 * 1024 * 85 / 100
        if usedBytes > safeLimitBytes {
            let usedMB = Double(usedBytes) / (1024.0 * 1024.0)
            let err = makeError(
                String(
                    format: "当前内存盘已使用 %.1f MB，超过 %d MB 的安全可用容量。请先清理旧日志或选择更大容量。",
                    usedMB, newSizeMB
                )
            )
            setState(lastError: err.localizedDescription)
            return .failure(err)
        }

        stopWatchersLocked()
        flushSessionSavedWritesLocked()
        // Safely copy all logs back to disk before detaching old RAM disk
        restoreSessionsLocked()

        if case .failure(let err) = unmountRamDisk() {
            // Re-sync back to old RAM disk if detach failed
            let count = syncSessionsLocked()
            resetSessionWriteBaselineLocked()
            setState(protectedCount: count, lastError: err.localizedDescription)
            startWatchersLocked()
            return .failure(err)
        }

        if case .failure(let err) = mountRamDisk(sizeMB: newSizeMB) {
            // Attempt recovery with old size so user isn't left unprotected
            _ = mountRamDisk(sizeMB: oldSizeMB)
            if isVolumeMounted() {
                ensureNoSpotlightIndex()
                let count = syncSessionsLocked()
                resetSessionWriteBaselineLocked()
                setState(protectedCount: count)
                startWatchersLocked()
            }
            setState(lastError: err.localizedDescription)
            return .failure(err)
        }

        configuredSizeMB = newSizeMB
        ensureNoSpotlightIndex()
        let count = syncSessionsLocked()
        resetSessionWriteBaselineLocked()
        setState(protectedCount: count, lastError: nil)
        startWatchersLocked()
        return .success(())
    }

    // MARK: - RAM Disk Management

    private func isVolumeMounted() -> Bool {
        var volStat = stat()
        var parentStat = stat()
        guard lstat(Self.volumePath, &volStat) == 0,
              lstat("/Volumes", &parentStat) == 0 else {
            return false
        }
        return volStat.st_dev != parentStat.st_dev
    }

    private func volumeUsageBytes() -> (total: Int64, used: Int64) {
        let url = URL(fileURLWithPath: Self.volumePath)
        guard let values = try? url.resourceValues(forKeys: [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey,
        ]),
        let total = values.volumeTotalCapacity,
        let available = values.volumeAvailableCapacity else {
            return (0, 0)
        }
        let total64 = Int64(total)
        let used64 = max(0, total64 - Int64(available))
        return (total64, used64)
    }

    private func mountRamDisk(sizeMB: Int) -> Result<Void, Error> {
        let sectors = Self.clampSizeMB(sizeMB) * 2048 // 2048 * 512B = 1 MiB
        let attach = runCommand("/usr/bin/hdiutil", args: ["attach", "-nomount", "ram://\(sectors)"])
        guard attach.exitCode == 0 else {
            return .failure(makeError("创建内存盘设备失败：\(attach.combinedOutput)"))
        }

        let diskID = attach.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard diskID.hasPrefix("/dev/disk") else {
            return .failure(makeError("无法解析内存盘设备路径：\(diskID)"))
        }

        let erase = runCommand("/usr/sbin/diskutil", args: ["erasevolume", "HFS+", Self.volumeName, diskID])
        guard erase.exitCode == 0 else {
            _ = runCommand("/usr/bin/hdiutil", args: ["detach", diskID, "-force"])
            return .failure(makeError("格式化并挂载内存盘失败：\(erase.combinedOutput)"))
        }

        return .success(())
    }

    private func unmountRamDisk() -> Result<Void, Error> {
        let first = runCommand("/usr/bin/hdiutil", args: ["detach", Self.volumePath])
        if first.exitCode == 0 || !isVolumeMounted() {
            return .success(())
        }
        let forced = runCommand("/usr/bin/hdiutil", args: ["detach", Self.volumePath, "-force"])
        if forced.exitCode == 0 || !isVolumeMounted() {
            return .success(())
        }
        return .failure(makeError("卸载内存盘失败：\(forced.combinedOutput)"))
    }

    private func ensureNoSpotlightIndex() {
        let marker = (Self.volumePath as NSString).appendingPathComponent(".metadata_never_index")
        if !FileManager.default.fileExists(atPath: marker) {
            FileManager.default.createFile(atPath: marker, contents: Data(), attributes: nil)
        }
    }

    // MARK: - IOKit Write Statistics

    /// Captures the current kernel `Bytes (Write)` counter as the baseline after initial mount & sync,
    /// so formatting overhead and one-time migration copies are excluded from saved-write stats.
    private func resetSessionWriteBaselineLocked() {
        let raw = isVolumeMounted() ? queryRamDiskWriteBytes() : nil
        stateLock.lock()
        _sessionWriteBaseline = raw
        _lastKnownSessionSaved = 0
        stateLock.unlock()
    }

    /// Persists the current session's saved write bytes into UserDefaults before unmounting.
    private func flushSessionSavedWritesLocked() {
        let raw = isVolumeMounted() ? queryRamDiskWriteBytes() : nil
        stateLock.lock()
        var delta = _lastKnownSessionSaved
        if let raw = raw, let base = _sessionWriteBaseline, raw >= base {
            delta = max(delta, raw - base)
        }
        if delta > 0 {
            persistedSavedWriteBytes = persistedSavedWriteBytes &+ delta
        }
        _sessionWriteBaseline = nil
        _lastKnownSessionSaved = 0
        stateLock.unlock()
    }

    /// Queries macOS IOKit `IOBlockStorageDriver` `"Bytes (Write)"` directly for `/Volumes/AG_RAMLOG`.
    private func queryRamDiskWriteBytes() -> UInt64? {
        var sfs = statfs()
        guard statfs(Self.volumePath, &sfs) == 0 else { return nil }

        let mountFrom: String = withUnsafePointer(to: &sfs.f_mntfromname) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MNAMELEN)) { cstr in
                String(cString: cstr)
            }
        }
        let bsdName = mountFrom.hasPrefix("/dev/")
            ? String(mountFrom.dropFirst(5))
            : mountFrom
        guard !bsdName.isEmpty else { return nil }

        guard let matching = IOBSDNameMatching(kIOMainPortDefault, 0, bsdName) else {
            return nil
        }
        var entry = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard entry != 0 else { return nil }

        while entry != 0 {
            if IOObjectConformsTo(entry, "IOBlockStorageDriver") != 0 {
                defer { IOObjectRelease(entry) }
                guard let cfProp = IORegistryEntryCreateCFProperty(
                    entry,
                    "Statistics" as CFString,
                    kCFAllocatorDefault,
                    0
                )?.takeRetainedValue(),
                let stats = cfProp as? [String: Any],
                let written = stats["Bytes (Write)"] as? NSNumber else {
                    return nil
                }
                return written.uint64Value
            }

            var parent: io_registry_entry_t = 0
            let kr = IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent)
            IOObjectRelease(entry)
            if kr != KERN_SUCCESS { break }
            entry = parent
        }
        return nil
    }

    // MARK: - Session Symlink Sync & Restore

    private func sessionDirectories() -> [URL] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: brainDirectoryURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return entries.filter { url in
            guard let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else {
                return false
            }
            return vals.isDirectory == true && vals.isSymbolicLink != true
        }
    }

    @discardableResult
    private func syncSessionsLocked() -> Int {
        guard isVolumeMounted() else { return 0 }
        let fm = FileManager.default
        var protectedCount = 0

        for sessionURL in sessionDirectories() {
            let sessionID = sessionURL.lastPathComponent
            let sysGenURL = sessionURL.appendingPathComponent(".system_generated", isDirectory: true)
            let tasksURL = sysGenURL.appendingPathComponent("tasks", isDirectory: false)
            let ramTasksURL = URL(fileURLWithPath: Self.volumePath, isDirectory: true)
                .appendingPathComponent(sessionID, isDirectory: true)
                .appendingPathComponent("tasks", isDirectory: true)

            do {
                try fm.createDirectory(at: sysGenURL, withIntermediateDirectories: true)
                try fm.createDirectory(at: ramTasksURL, withIntermediateDirectories: true)
            } catch {
                continue
            }

            switch inspectPath(tasksURL.path) {
            case .symlink(let dest):
                if dest == ramTasksURL.path {
                    protectedCount += 1
                } else if dest.hasPrefix(Self.volumePath + "/") {
                    // Repair stale RAM disk symlink
                    try? fm.removeItem(at: tasksURL)
                    if (try? fm.createSymbolicLink(atPath: tasksURL.path, withDestinationPath: ramTasksURL.path)) != nil {
                        protectedCount += 1
                    }
                }
            case .directory:
                // Migrate existing logs into RAM disk, then replace with symlink
                copyDirectoryContents(from: tasksURL, to: ramTasksURL)
                do {
                    try fm.removeItem(at: tasksURL)
                    try fm.createSymbolicLink(atPath: tasksURL.path, withDestinationPath: ramTasksURL.path)
                    protectedCount += 1
                } catch {
                    // Best effort: if replacing failed, keep original directory intact
                }
            case .notFound:
                if (try? fm.createSymbolicLink(atPath: tasksURL.path, withDestinationPath: ramTasksURL.path)) != nil {
                    protectedCount += 1
                }
            case .otherFile:
                continue
            }
        }

        return protectedCount
    }

    private func restoreSessionsLocked() {
        let fm = FileManager.default
        let mounted = isVolumeMounted()

        for sessionURL in sessionDirectories() {
            let tasksURL = sessionURL
                .appendingPathComponent(".system_generated", isDirectory: true)
                .appendingPathComponent("tasks", isDirectory: false)

            guard case .symlink(let dest) = inspectPath(tasksURL.path),
                  dest.hasPrefix(Self.volumePath + "/") else {
                continue
            }

            let ramSourceURL = URL(fileURLWithPath: dest, isDirectory: true)
            do {
                try fm.removeItem(at: tasksURL)
                try fm.createDirectory(at: tasksURL, withIntermediateDirectories: true)
                if mounted, fm.fileExists(atPath: ramSourceURL.path) {
                    copyDirectoryContents(from: ramSourceURL, to: tasksURL)
                }
            } catch {
                // Continue restoring remaining sessions
            }
        }
    }

    private func countProtectedSessions() -> Int {
        var count = 0
        for sessionURL in sessionDirectories() {
            let tasksPath = sessionURL
                .appendingPathComponent(".system_generated/tasks")
                .path
            if case .symlink(let dest) = inspectPath(tasksPath),
               dest.hasPrefix(Self.volumePath + "/") {
                count += 1
            }
        }
        return count
    }

    private func hasAnyManagedSymlink() -> Bool {
        countProtectedSessions() > 0
    }

    // MARK: - Directory Watchers

    private func startWatchersLocked() {
        stopWatchersLocked()

        // 1. Real-time directory watcher on ~/.gemini/antigravity/brain (if it exists)
        attachBrainDirWatcherLocked()

        // 2. Lightweight periodic fallback (every 10s) to catch newly created brain/ dir or missed events
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(deadline: .now() + 10, repeating: 10)
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            guard self.isEnabledPreference else { return }
            if self.dirWatcher == nil {
                self.attachBrainDirWatcherLocked()
            }
            if self.isVolumeMounted() {
                let count = self.syncSessionsLocked()
                self.setState(protectedCount: count)
            }
        }
        timer.resume()
        fallbackTimer = timer
    }

    private func attachBrainDirWatcherLocked() {
        let fd = open(brainDirectoryURL.path, O_EVTONLY)
        guard fd >= 0 else { return }
        watchedFD = fd

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .rename],
            queue: workQueue
        )
        source.setEventHandler { [weak self] in
            self?.scheduleDebouncedSyncLocked()
        }
        source.setCancelHandler { [fd] in
            close(fd)
        }
        source.resume()
        dirWatcher = source
    }

    private func scheduleDebouncedSyncLocked() {
        pendingSyncWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, self.isEnabledPreference, self.isVolumeMounted() else { return }
            let count = self.syncSessionsLocked()
            self.setState(protectedCount: count)
            self.notifyMain()
        }
        pendingSyncWorkItem = item
        workQueue.asyncAfter(deadline: .now() + 0.5, execute: item)
    }

    private func stopWatchersLocked() {
        pendingSyncWorkItem?.cancel()
        pendingSyncWorkItem = nil

        if let timer = fallbackTimer {
            timer.cancel()
            fallbackTimer = nil
        }
        if let watcher = dirWatcher {
            watcher.cancel()
            dirWatcher = nil
            watchedFD = -1
        } else if watchedFD >= 0 {
            close(watchedFD)
            watchedFD = -1
        }
    }

    // MARK: - Filesystem & Process Helpers

    private enum PathKind {
        case notFound
        case directory
        case symlink(String)
        case otherFile
    }

    private func inspectPath(_ path: String) -> PathKind {
        var st = stat()
        guard lstat(path, &st) == 0 else { return .notFound }
        let mode = st.st_mode & S_IFMT
        if mode == S_IFLNK {
            let dest = (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) ?? ""
            return .symlink(dest)
        }
        if mode == S_IFDIR {
            return .directory
        }
        return .otherFile
    }

    private func copyDirectoryContents(from srcDir: URL, to dstDir: URL) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: srcDir, includingPropertiesForKeys: nil) else {
            return
        }
        for item in items {
            let dest = dstDir.appendingPathComponent(item.lastPathComponent)
            if fm.fileExists(atPath: dest.path) {
                try? fm.removeItem(at: dest)
            }
            try? fm.copyItem(at: item, to: dest)
        }
    }

    private struct CommandResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String

        var combinedOutput: String {
            let err = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if !err.isEmpty { return err }
            return stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private func runCommand(_ executable: String, args: [String]) -> CommandResult {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            return CommandResult(exitCode: -1, stdout: "", stderr: error.localizedDescription)
        }

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        return CommandResult(
            exitCode: proc.terminationStatus,
            stdout: String(data: outData, encoding: .utf8) ?? "",
            stderr: String(data: errData, encoding: .utf8) ?? ""
        )
    }

    private func setState(isBusy: Bool? = nil, protectedCount: Int? = nil, lastError: String?? = nil) {
        stateLock.lock()
        if let b = isBusy { _isBusy = b }
        if let c = protectedCount { _protectedCount = c }
        if let e = lastError { _lastError = e }
        stateLock.unlock()
    }

    private func notifyMain() {
        DispatchQueue.main.async { [weak self] in
            self?.onStatusChange?()
        }
    }

    private func makeError(_ message: String) -> NSError {
        NSError(domain: "GemiProxy.AgySsdGuard", code: 1, userInfo: [
            NSLocalizedDescriptionKey: message
        ])
    }
}

/// Interactive 50–1024 MB slider + numeric input view for the RAM disk size alert.
final class SsdGuardSizePickerView: NSView, NSTextFieldDelegate {
    private let slider: NSSlider
    private let inputField: NSTextField
    private let rangeLabel: NSTextField

    var selectedSizeMB: Int {
        if let typed = Int(inputField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return AgySsdGuard.clampSizeMB(typed)
        }
        return AgySsdGuard.clampSizeMB(Int(slider.doubleValue.rounded()))
    }

    init(initialSizeMB: Int) {
        let clamped = AgySsdGuard.clampSizeMB(initialSizeMB)
        slider = NSSlider(
            value: Double(clamped),
            minValue: Double(AgySsdGuard.minSizeMB),
            maxValue: Double(AgySsdGuard.maxSizeMB),
            target: nil,
            action: nil
        )
        inputField = NSTextField(string: "\(clamped)")
        rangeLabel = NSTextField(labelWithString: "MB（范围 \(AgySsdGuard.minSizeMB)–\(AgySsdGuard.maxSizeMB) MB）")

        super.init(frame: NSRect(x: 0, y: 0, width: 320, height: 64))

        slider.frame = NSRect(x: 0, y: 34, width: 320, height: 24)
        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(sliderChanged)
        addSubview(slider)

        inputField.frame = NSRect(x: 0, y: 4, width: 84, height: 24)
        inputField.alignment = .right
        inputField.delegate = self
        addSubview(inputField)

        rangeLabel.frame = NSRect(x: 92, y: 6, width: 228, height: 20)
        rangeLabel.textColor = .secondaryLabelColor
        addSubview(rangeLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func sliderChanged() {
        let val = AgySsdGuard.clampSizeMB(Int(slider.doubleValue.rounded()))
        inputField.stringValue = "\(val)"
    }

    func controlTextDidChange(_ obj: Notification) {
        if let val = Int(inputField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) {
            slider.doubleValue = Double(AgySsdGuard.clampSizeMB(val))
        }
    }
}
