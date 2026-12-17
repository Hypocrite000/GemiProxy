import CoreGraphics
import Foundation

/// Global visual animation state of the Desktop Pet.
enum PetState: String, Codable, CaseIterable, Hashable {
    case idle
    case doze
    case thinking
    case working
    case alert
    case cheering

    var displayName: String {
        switch self {
        case .idle:     return "待机中"
        case .doze:     return "打盹中"
        case .thinking: return "思考中"
        case .working:  return "执行任务中"
        case .alert:    return "需要关注"
        case .cheering: return "任务完成"
        }
    }
}

/// Animation sequence specification for a single pet state in `manifest.json`.
struct SpriteStateSpec: Codable, Hashable {
    let frames: [Int]
    let fps: Double
    let loop: Bool
    let nextState: String?
    let blinkFrames: [Int]?
    let blinkIntervalRange: [Double]?

    var resolvedNextState: PetState {
        guard let nextState, let parsed = PetState(rawValue: nextState) else {
            return .idle
        }
        return parsed
    }

    var resolvedBlinkInterval: ClosedRange<Double> {
        if let range = blinkIntervalRange, range.count >= 2 {
            let low = max(1.0, min(range[0], range[1]))
            let high = max(low, max(range[0], range[1]))
            return low...high
        }
        return 5.0...9.0
    }
}

/// Schema v1 manifest for a Desktop Pet character sprite pack.
struct SpriteManifest: Codable, Hashable {
    let schemaVersion: Int
    let name: String
    let displayName: String
    let columns: Int
    let rows: Int
    let frameWidth: Int
    let frameHeight: Int
    let defaultPointSize: Double
    let states: [String: SpriteStateSpec]

    func spec(for state: PetState) -> SpriteStateSpec {
        if let direct = states[state.rawValue], !direct.frames.isEmpty {
            return direct
        }
        if state == .doze, let idle = states[PetState.idle.rawValue], !idle.frames.isEmpty {
            return SpriteStateSpec(
                frames: [idle.frames[0]],
                fps: 1,
                loop: true,
                nextState: nil,
                blinkFrames: idle.frames.count > 1 ? [idle.frames[1]] : nil,
                blinkIntervalRange: [5.0, 9.0]
            )
        }
        if let idle = states[PetState.idle.rawValue], !idle.frames.isEmpty {
            return idle
        }
        return SpriteStateSpec(
            frames: [0],
            fps: 2,
            loop: true,
            nextState: nil,
            blinkFrames: nil,
            blinkIntervalRange: nil
        )
    }

    /// Default 4x3 manifest shared by the built-in placeholder pack and standard Catgirl pack.
    static func defaultManifest(name: String = "StarCat", displayName: String = "星光桌宠（占位）") -> SpriteManifest {
        SpriteManifest(
            schemaVersion: 1,
            name: name,
            displayName: displayName,
            columns: 4,
            rows: 3,
            frameWidth: 320,
            frameHeight: 320,
            defaultPointSize: 160,
            states: [
                PetState.idle.rawValue: SpriteStateSpec(
                    frames: [0, 1, 2, 3],
                    fps: 3,
                    loop: true,
                    nextState: nil,
                    blinkFrames: nil,
                    blinkIntervalRange: nil
                ),
                PetState.doze.rawValue: SpriteStateSpec(
                    frames: [0],
                    fps: 1,
                    loop: true,
                    nextState: nil,
                    blinkFrames: [1],
                    blinkIntervalRange: [5.0, 9.0]
                ),
                PetState.thinking.rawValue: SpriteStateSpec(
                    frames: [8, 9],
                    fps: 5,
                    loop: true,
                    nextState: nil,
                    blinkFrames: nil,
                    blinkIntervalRange: nil
                ),
                PetState.working.rawValue: SpriteStateSpec(
                    frames: [9, 10],
                    fps: 8,
                    loop: true,
                    nextState: nil,
                    blinkFrames: nil,
                    blinkIntervalRange: nil
                ),
                PetState.alert.rawValue: SpriteStateSpec(
                    frames: [4, 5, 7],
                    fps: 6,
                    loop: true,
                    nextState: nil,
                    blinkFrames: nil,
                    blinkIntervalRange: nil
                ),
                PetState.cheering.rawValue: SpriteStateSpec(
                    frames: [6, 11],
                    fps: 6,
                    loop: false,
                    nextState: PetState.idle.rawValue,
                    blinkFrames: nil,
                    blinkIntervalRange: nil
                ),
            ]
        )
    }
}

/// Loaded sprite pack holding pre-sliced frames (source sheet is released immediately after slicing).
struct SpritePack {
    let id: String
    let manifest: SpriteManifest
    let frames: [CGImage]
    let isPlaceholder: Bool

    func frame(at index: Int) -> CGImage? {
        guard !frames.isEmpty else { return nil }
        let safeIndex = max(0, min(index, frames.count - 1))
        return frames[safeIndex]
    }
}
