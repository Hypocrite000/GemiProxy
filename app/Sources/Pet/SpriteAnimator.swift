import CoreGraphics
import Foundation

/// Low-power frame scheduler using coalesced DispatchSourceTimers.
/// Supports automatic doze transition (rare blink), temporary timed states, and full sleep suspension.
@MainActor
final class SpriteAnimator {
    private(set) var pack: SpritePack
    private(set) var currentState: PetState = .idle
    private(set) var isSuspended: Bool = false

    var dozeTimeoutSeconds: Double = PetPreferences.defaultDozeTimeoutSeconds {
        didSet {
            if currentState == .idle && !isSuspended {
                scheduleDozeTimer()
            }
        }
    }

    var onFrame: ((CGImage) -> Void)?
    var onStateChanged: ((PetState) -> Void)?

    private var frameTimer: DispatchSourceTimer?
    private var dozeTimer: DispatchSourceTimer?
    private var temporaryStateTimer: DispatchSourceTimer?
    private var frameCursor: Int = 0
    private var isInTemporaryTimedState: Bool = false

    init(pack: SpritePack, dozeTimeoutSeconds: Double = PetPreferences.defaultDozeTimeoutSeconds) {
        self.pack = pack
        self.dozeTimeoutSeconds = dozeTimeoutSeconds
    }

    func updatePack(_ newPack: SpritePack) {
        pack = newPack
        frameCursor = 0
        if !isSuspended {
            startPlaybackForCurrentState()
        } else {
            renderCurrentFrame()
        }
    }

    func start() {
        isSuspended = false
        startPlaybackForCurrentState()
    }

    /// Completely stops all timers (used on screen sleep, lock, or pet shutdown).
    func suspend() {
        guard !isSuspended else { return }
        isSuspended = true
        cancelAllTimers()
    }

    func resume() {
        guard isSuspended else { return }
        isSuspended = false
        startPlaybackForCurrentState()
    }

    func stop() {
        isSuspended = true
        cancelAllTimers()
    }

    /// Switches to a new state. If `duration` is provided, loops the state's frames for that duration
    /// before reverting to `revertTo`.
    func setState(_ newState: PetState, duration: TimeInterval? = nil, revertTo: PetState = .idle) {
        let stateChanged = (newState != currentState)
        if !stateChanged && duration == nil && !isSuspended && frameTimer != nil {
            if newState == .idle {
                scheduleDozeTimer()
            }
            return
        }

        cancelTemporaryStateTimer()
        currentState = newState
        frameCursor = 0
        isInTemporaryTimedState = (duration != nil)

        if stateChanged {
            onStateChanged?(newState)
        }

        if let duration, duration > 0 {
            scheduleTemporaryRevert(after: duration, to: revertTo)
        }

        if !isSuspended {
            startPlaybackForCurrentState()
        } else {
            renderCurrentFrame()
        }
    }

    /// Wakes the pet from doze back to idle and restarts the doze countdown.
    func wakeFromDozeIfNeeded() {
        if currentState == .doze {
            setState(.idle)
        } else if currentState == .idle && !isSuspended {
            scheduleDozeTimer()
        }
    }

    // MARK: - Playback Scheduling

    private func startPlaybackForCurrentState() {
        cancelFrameTimer()
        cancelDozeTimer()

        let spec = pack.manifest.spec(for: currentState)
        frameCursor = 0
        renderFrame(at: spec.frames.first ?? 0)

        if currentState == .doze && spec.frames.count <= 1 {
            scheduleNextDozeBlink(spec: spec)
            return
        }

        if currentState == .idle {
            scheduleDozeTimer()
        }

        guard spec.frames.count > 1 || (!spec.loop && !isInTemporaryTimedState) else {
            return
        }

        let fps = max(0.5, spec.fps)
        let intervalMs = max(33.0, 1000.0 / fps)
        let leewayMs = max(10, Int(intervalMs * 0.25))

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(
            deadline: .now() + .milliseconds(Int(intervalMs)),
            repeating: .milliseconds(Int(intervalMs)),
            leeway: .milliseconds(leewayMs)
        )
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.advanceRegularFrame()
            }
        }
        frameTimer = timer
        timer.resume()
    }

    private func advanceRegularFrame() {
        guard !isSuspended else { return }
        let spec = pack.manifest.spec(for: currentState)
        guard !spec.frames.isEmpty else { return }

        let nextCursor = frameCursor + 1
        if nextCursor >= spec.frames.count {
            if spec.loop || isInTemporaryTimedState {
                frameCursor = 0
            } else {
                let nextState = spec.resolvedNextState
                setState(nextState)
                return
            }
        } else {
            frameCursor = nextCursor
        }

        renderFrame(at: spec.frames[frameCursor])
    }

    private func scheduleNextDozeBlink(spec: SpriteStateSpec) {
        cancelFrameTimer()
        guard let blinkFrames = spec.blinkFrames, let blinkIndex = blinkFrames.first else {
            return
        }

        let range = spec.resolvedBlinkInterval
        let delay = Double.random(in: range)
        let baseIndex = spec.frames.first ?? 0

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(
            deadline: .now() + delay,
            leeway: .milliseconds(500)
        )
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isSuspended, self.currentState == .doze else { return }
                self.renderFrame(at: blinkIndex)
                self.scheduleDozeBlinkRestore(baseIndex: baseIndex, spec: spec)
            }
        }
        frameTimer = timer
        timer.resume()
    }

    private func scheduleDozeBlinkRestore(baseIndex: Int, spec: SpriteStateSpec) {
        cancelFrameTimer()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(
            deadline: .now() + .milliseconds(180),
            leeway: .milliseconds(40)
        )
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isSuspended, self.currentState == .doze else { return }
                self.renderFrame(at: baseIndex)
                self.scheduleNextDozeBlink(spec: spec)
            }
        }
        frameTimer = timer
        timer.resume()
    }

    private func scheduleDozeTimer() {
        cancelDozeTimer()
        guard currentState == .idle, !isSuspended else { return }
        let delay = max(10.0, dozeTimeoutSeconds)

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(
            deadline: .now() + delay,
            leeway: .seconds(2)
        )
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isSuspended, self.currentState == .idle else { return }
                self.setState(.doze)
            }
        }
        dozeTimer = timer
        timer.resume()
    }

    private func scheduleTemporaryRevert(after duration: TimeInterval, to targetState: PetState) {
        cancelTemporaryStateTimer()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(
            deadline: .now() + duration,
            leeway: .milliseconds(100)
        )
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isInTemporaryTimedState = false
                self.cancelTemporaryStateTimer()
                self.setState(targetState)
            }
        }
        temporaryStateTimer = timer
        timer.resume()
    }

    private func renderCurrentFrame() {
        let spec = pack.manifest.spec(for: currentState)
        guard !spec.frames.isEmpty else { return }
        let idx = spec.frames[min(frameCursor, spec.frames.count - 1)]
        renderFrame(at: idx)
    }

    private func renderFrame(at frameIndex: Int) {
        if let image = pack.frame(at: frameIndex) {
            onFrame?(image)
        }
    }

    // MARK: - Timer Cleanup

    private func cancelAllTimers() {
        cancelFrameTimer()
        cancelDozeTimer()
        cancelTemporaryStateTimer()
    }

    private func cancelFrameTimer() {
        frameTimer?.cancel()
        frameTimer = nil
    }

    private func cancelDozeTimer() {
        dozeTimer?.cancel()
        dozeTimer = nil
    }

    private func cancelTemporaryStateTimer() {
        temporaryStateTimer?.cancel()
        temporaryStateTimer = nil
    }
}
