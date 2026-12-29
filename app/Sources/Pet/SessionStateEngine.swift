import Combine
import Foundation

enum BubbleStyle: String, Equatable {
    case info
    case working
    case alert
    case cheering
}

struct BubbleMessage: Equatable {
    let style: BubbleStyle
    let title: String
    let detail: String?
    let sessionKey: String?
    let isPersistent: Bool
}

struct SessionSnapshot {
    let id: String
    let workspaceName: String?
    let transcriptPath: String?
    let lastUserInput: String?
    let lastToolSummary: String?
    let lastErrorText: String?
    let activeToolNames: [String]
}

/// Multi-session state aggregator and priority arbiter for Antigravity Lifecycle Hooks.
@MainActor
final class SessionStateEngine: ObservableObject {
    private enum SessionPhase {
        case thinking
        case working
        case cheering
        case errored
        case idle
    }

    private struct ActiveToolCall {
        let id: String
        let name: String
        let argsSummary: String?
        let startedAt: Date
        let isInteractive: Bool

        var displaySummary: String {
            if let argsSummary, !argsSummary.isEmpty {
                return "\(name) (\(argsSummary))"
            }
            return name
        }
    }

    private struct SessionRecord {
        let id: String
        var phase: SessionPhase = .thinking
        var activeToolCalls: [String: ActiveToolCall] = [:]
        var lastUserInput: String?
        var workspaceName: String?
        var transcriptPath: String?
        var lastToolSummary: String?
        var lastErrorText: String?
        var stickyAlertUntil: Date?
        var cheeringUntil: Date?
        var workingHoldUntil: Date?
        var lastEventAt: Date
    }

    private static let stickyErrorDuration: TimeInterval = 3.5
    private static let cheeringDuration: TimeInterval = 5.0
    private static let minimumWorkingHoldDuration: TimeInterval = 1.8
    private static let zombieSessionTimeout: TimeInterval = 180.0
    private static let watchdogIntervalSeconds: Int = 15

    private static let interactiveToolNames: Set<String> = [
        "ask_question",
        "request_user_input",
        "ask_user",
        "confirm_action",
    ]

    @Published private(set) var globalState: PetState = .idle
    @Published private(set) var bubbleMessage: BubbleMessage?
    @Published private(set) var activeSessionCount: Int = 0
    @Published private(set) var statusSummaryLine: String = "暂无活跃会话"

    var longToolThresholdSeconds: Double = PetPreferences.defaultLongToolThresholdSeconds
    var onStateChange: ((PetState, BubbleMessage?) -> Void)?

    private var sessions: [String: SessionRecord] = [:]
    private var watchdogTimer: DispatchSourceTimer?
    private var expirationTimer: DispatchSourceTimer?
    private var isWatchdogSuspended = false

    func startWatchdog() {
        isWatchdogSuspended = false
        scheduleWatchdogTimer()
    }

    func suspendWatchdog() {
        isWatchdogSuspended = true
        cancelWatchdogTimer()
        cancelExpirationTimer()
    }

    func resumeWatchdog() {
        guard isWatchdogSuspended else { return }
        isWatchdogSuspended = false
        tickWatchdog(now: Date())
        scheduleWatchdogTimer()
    }

    func stopWatchdog() {
        isWatchdogSuspended = true
        cancelWatchdogTimer()
        cancelExpirationTimer()
        sessions.removeAll()
        reevaluate(now: Date())
    }

    /// Processes an incoming Antigravity Hook event and updates the global PetState & BubbleMessage.
    func handle(event: HookEvent, now: Date = Date()) {
        let key = event.sessionKey
        var record = sessions[key] ?? SessionRecord(id: key, lastEventAt: now)
        record.lastEventAt = now

        if let ws = event.workspaceName, !ws.isEmpty {
            record.workspaceName = ws
        }
        if let path = event.transcriptPath, !path.isEmpty {
            record.transcriptPath = path
        }
        if let input = event.lastUserInput, !input.isEmpty {
            record.lastUserInput = HookEvent.truncateSingleLine(input, limit: 80)
        }

        switch event.hookEventName {
        case "SessionStart":
            record.phase = .thinking
            record.cheeringUntil = nil
            record.lastErrorText = nil
            sessions[key] = record

        case "PreInvocation":
            record.cheeringUntil = nil
            if record.phase == .errored {
                record.lastErrorText = nil
            }
            if record.activeToolCalls.isEmpty && (record.workingHoldUntil ?? .distantPast) <= now {
                record.phase = .thinking
            }
            sessions[key] = record

        case "PreToolUse":
            record.cheeringUntil = nil
            if record.phase == .errored {
                record.lastErrorText = nil
            }
            if let call = event.toolCall {
                let callId = call.id ?? "\(call.name)#\(event.stepIdx ?? record.activeToolCalls.count)"
                let interactive = Self.interactiveToolNames.contains(call.name.lowercased())
                let active = ActiveToolCall(
                    id: callId,
                    name: call.name,
                    argsSummary: call.argsSummary,
                    startedAt: now,
                    isInteractive: interactive
                )
                record.activeToolCalls[callId] = active
                record.lastToolSummary = active.displaySummary
            }
            record.workingHoldUntil = now.addingTimeInterval(Self.minimumWorkingHoldDuration)
            record.phase = .working
            sessions[key] = record

        case "PostToolUse":
            if let call = event.toolCall {
                let callId = call.id ?? "\(call.name)#\(event.stepIdx ?? 0)"
                if record.activeToolCalls.removeValue(forKey: callId) == nil {
                    // Fallback: remove oldest matching tool by name if id was omitted.
                    if let fallbackKey = record.activeToolCalls.first(where: { $0.value.name == call.name })?.key {
                        record.activeToolCalls.removeValue(forKey: fallbackKey)
                    }
                }
            }

            if let errorText = event.error, !errorText.isEmpty {
                record.lastErrorText = errorText
                record.stickyAlertUntil = now.addingTimeInterval(Self.stickyErrorDuration)
            }

            record.workingHoldUntil = now.addingTimeInterval(Self.minimumWorkingHoldDuration)
            record.phase = .working
            sessions[key] = record

        case "Stop":
            record.activeToolCalls.removeAll()
            record.workingHoldUntil = nil
            let reason = (event.terminationReason ?? "").uppercased()
            if reason == "USER_CANCELED" || reason == "CANCELLED" || reason == "CANCELED" {
                sessions.removeValue(forKey: key)
            } else if reason == "ERROR"
                || reason == "MAX_INVOCATIONS"
                || reason == "MAX_TOKEN_BUDGET_EXCEEDED"
                || (event.error != nil && !event.error!.isEmpty) {
                record.phase = .errored
                record.cheeringUntil = nil
                record.stickyAlertUntil = nil
                record.lastErrorText = event.error ?? Self.humanReadableTerminationReason(reason)
                sessions[key] = record
            } else {
                // NO_TOOL_CALL or normal completion
                record.phase = .cheering
                record.cheeringUntil = now.addingTimeInterval(Self.cheeringDuration)
                record.lastErrorText = nil
                sessions[key] = record
            }

        default:
            sessions[key] = record
        }

        reevaluate(now: now)
    }

    /// Clears persistent error alerts when the user clicks the pet to acknowledge.
    func acknowledgeAlert() {
        let now = Date()
        var changed = false
        for (key, var record) in sessions {
            if record.phase == .errored {
                sessions.removeValue(forKey: key)
                changed = true
            } else if record.stickyAlertUntil != nil {
                record.stickyAlertUntil = nil
                sessions[key] = record
                changed = true
            }
        }
        if changed {
            reevaluate(now: now)
        }
    }

    /// Returns a snapshot of the highest-priority or most recently active session (for click summary / TranscriptTailReader).
    func primarySessionSnapshot() -> SessionSnapshot? {
        guard let record = selectPrimaryRecord() else { return nil }
        let toolNames = record.activeToolCalls.values
            .sorted { $0.startedAt < $1.startedAt }
            .map { $0.displaySummary }
        return SessionSnapshot(
            id: record.id,
            workspaceName: record.workspaceName,
            transcriptPath: record.transcriptPath,
            lastUserInput: record.lastUserInput,
            lastToolSummary: record.lastToolSummary,
            lastErrorText: record.lastErrorText,
            activeToolNames: toolNames
        )
    }

    /// Periodic maintenance: expires sticky alerts / cheers, reaps zombie sessions, and checks long-running tools.
    func tickWatchdog(now: Date = Date()) {
        for (key, var record) in sessions {
            if let sticky = record.stickyAlertUntil, sticky <= now {
                record.stickyAlertUntil = nil
                sessions[key] = record
            }
            if let cheering = record.cheeringUntil, cheering <= now {
                sessions.removeValue(forKey: key)
                continue
            }
            if record.phase != .errored,
               now.timeIntervalSince(record.lastEventAt) >= Self.zombieSessionTimeout {
                sessions.removeValue(forKey: key)
                continue
            }
        }
        reevaluate(now: now)
    }

    // MARK: - Priority Arbitration

    private func reevaluate(now: Date) {
        var nextState: PetState = .idle
        var nextBubble: BubbleMessage?
        var nextExpiryDate: Date?

        // Clean expired timers eagerly
        for (key, var record) in sessions {
            if let sticky = record.stickyAlertUntil, sticky <= now {
                record.stickyAlertUntil = nil
                sessions[key] = record
            }
            if let hold = record.workingHoldUntil, hold <= now {
                record.workingHoldUntil = nil
                if record.activeToolCalls.isEmpty && record.phase == .working {
                    record.phase = .thinking
                }
                sessions[key] = record
            }
            if let cheering = record.cheeringUntil, cheering <= now {
                sessions.removeValue(forKey: key)
            }
        }

        let sortedRecords = sessions.values.sorted { $0.lastEventAt > $1.lastEventAt }
        activeSessionCount = sortedRecords.count

        // Collect earliest scheduled expiration (sticky alert, working hold, or cheering) for crisp UI transitions.
        for record in sortedRecords {
            if let sticky = record.stickyAlertUntil, sticky > now {
                nextExpiryDate = minDate(nextExpiryDate, sticky)
            }
            if let hold = record.workingHoldUntil, hold > now, record.activeToolCalls.isEmpty {
                nextExpiryDate = minDate(nextExpiryDate, hold)
            }
            if let cheering = record.cheeringUntil, cheering > now {
                nextExpiryDate = minDate(nextExpiryDate, cheering)
            }
        }

        // Priority 1: Alert (errored Stop, sticky PostToolUse error, interactive question, or long-running tool)
        if let errored = sortedRecords.first(where: { $0.phase == .errored }) {
            nextState = .alert
            let detail = errored.lastErrorText ?? "会话异常中断"
            nextBubble = BubbleMessage(
                style: .alert,
                title: "任务异常中断",
                detail: detail,
                sessionKey: errored.id,
                isPersistent: true
            )
        } else if let stickyErr = sortedRecords.first(where: { ($0.stickyAlertUntil ?? .distantPast) > now }) {
            nextState = .alert
            nextBubble = BubbleMessage(
                style: .alert,
                title: "工具执行出错",
                detail: stickyErr.lastErrorText ?? "请查看输出",
                sessionKey: stickyErr.id,
                isPersistent: false
            )
        } else if let interactivePair = findInteractiveTool(in: sortedRecords) {
            nextState = .alert
            nextBubble = BubbleMessage(
                style: .alert,
                title: "等你回复问题啦！",
                detail: interactivePair.tool.argsSummary ?? interactivePair.record.workspaceName,
                sessionKey: interactivePair.record.id,
                isPersistent: true
            )
        } else if let longToolPair = findLongRunningTool(in: sortedRecords, now: now) {
            nextState = .alert
            let elapsed = Int(now.timeIntervalSince(longToolPair.tool.startedAt))
            nextBubble = BubbleMessage(
                style: .alert,
                title: "命令已运行 \(elapsed)s+",
                detail: "\(longToolPair.tool.displaySummary) · 请确认是否在等待审批或输入",
                sessionKey: longToolPair.record.id,
                isPersistent: false
            )
        }
        // Priority 2: Working (active tool calls)
        else if let working = sortedRecords.first(where: { !$0.activeToolCalls.isEmpty || $0.phase == .working }) {
            nextState = .working
            let latestTool = working.activeToolCalls.values.max { $0.startedAt < $1.startedAt }
            let toolLabel = latestTool?.displaySummary ?? working.lastToolSummary ?? "工具调用"
            let extraCount = max(0, working.activeToolCalls.count - 1)
            let title = extraCount > 0 ? "正在执行 \(working.activeToolCalls.count) 项工具…" : "正在执行工具…"
            nextBubble = BubbleMessage(
                style: .working,
                title: title,
                detail: toolLabel,
                sessionKey: working.id,
                isPersistent: false
            )
        }
        // Priority 3: Thinking
        else if let thinking = sortedRecords.first(where: { $0.phase == .thinking }) {
            nextState = .thinking
            nextBubble = BubbleMessage(
                style: .info,
                title: "正在思考中…",
                detail: thinking.workspaceName ?? thinking.lastUserInput,
                sessionKey: thinking.id,
                isPersistent: false
            )
        }
        // Priority 4: Cheering
        else if let cheering = sortedRecords.first(where: { $0.phase == .cheering }) {
            nextState = .cheering
            nextBubble = BubbleMessage(
                style: .cheering,
                title: "搞定啦～快来看看成果！",
                detail: cheering.workspaceName,
                sessionKey: cheering.id,
                isPersistent: false
            )
        }
        // Priority 5: Idle
        else {
            nextState = .idle
            nextBubble = nil
        }

        statusSummaryLine = buildSummaryLine(state: nextState, bubble: nextBubble, count: sortedRecords.count)

        let changed = (nextState != globalState) || (nextBubble != bubbleMessage)
        globalState = nextState
        bubbleMessage = nextBubble

        if !isWatchdogSuspended {
            scheduleExpirationTimer(at: nextExpiryDate, now: now)
        }

        if changed {
            onStateChange?(nextState, nextBubble)
        }
    }

    private func findInteractiveTool(in records: [SessionRecord]) -> (record: SessionRecord, tool: ActiveToolCall)? {
        for record in records {
            if let tool = record.activeToolCalls.values.first(where: { $0.isInteractive }) {
                return (record, tool)
            }
        }
        return nil
    }

    private func findLongRunningTool(in records: [SessionRecord], now: Date) -> (record: SessionRecord, tool: ActiveToolCall)? {
        guard longToolThresholdSeconds > 0 else { return nil }
        for record in records {
            if let tool = record.activeToolCalls.values
                .filter({ now.timeIntervalSince($0.startedAt) >= longToolThresholdSeconds })
                .min(by: { $0.startedAt < $1.startedAt }) {
                return (record, tool)
            }
        }
        return nil
    }

    private func selectPrimaryRecord() -> SessionRecord? {
        let sorted = sessions.values.sorted { $0.lastEventAt > $1.lastEventAt }
        if let errored = sorted.first(where: { $0.phase == .errored }) { return errored }
        if let working = sorted.first(where: { !$0.activeToolCalls.isEmpty }) { return working }
        if let thinking = sorted.first(where: { $0.phase == .thinking }) { return thinking }
        return sorted.first
    }

    private func buildSummaryLine(state: PetState, bubble: BubbleMessage?, count: Int) -> String {
        guard count > 0 else {
            return "暂无活跃会话"
        }
        let sessionPrefix = count > 1 ? "\(count) 个活跃会话 · " : "1 个活跃会话 · "
        if let detail = bubble?.detail, !detail.isEmpty {
            return "\(sessionPrefix)\(state.displayName)（\(HookEvent.truncateSingleLine(detail, limit: 24))）"
        }
        return "\(sessionPrefix)\(state.displayName)"
    }

    private static func humanReadableTerminationReason(_ reason: String) -> String {
        switch reason {
        case "MAX_INVOCATIONS":
            return "达到最大调用次数上限"
        case "MAX_TOKEN_BUDGET_EXCEEDED":
            return "超出 Token 预算上限"
        case "ERROR":
            return "执行过程中发生错误"
        default:
            return reason.isEmpty ? "会话异常结束" : reason
        }
    }

    private func minDate(_ lhs: Date?, _ rhs: Date) -> Date {
        guard let lhs else { return rhs }
        return lhs < rhs ? lhs : rhs
    }

    // MARK: - Timers

    private func scheduleWatchdogTimer() {
        cancelWatchdogTimer()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(
            deadline: .now() + .seconds(Self.watchdogIntervalSeconds),
            repeating: .seconds(Self.watchdogIntervalSeconds),
            leeway: .seconds(5)
        )
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.tickWatchdog(now: Date())
            }
        }
        watchdogTimer = timer
        timer.resume()
    }

    private func scheduleExpirationTimer(at date: Date?, now: Date) {
        cancelExpirationTimer()
        guard let date else { return }
        let delay = max(0.05, date.timeIntervalSince(now))
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + delay, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.tickWatchdog(now: Date())
            }
        }
        expirationTimer = timer
        timer.resume()
    }

    private func cancelWatchdogTimer() {
        watchdogTimer?.cancel()
        watchdogTimer = nil
    }

    private func cancelExpirationTimer() {
        expirationTimer?.cancel()
        expirationTimer = nil
    }
}
