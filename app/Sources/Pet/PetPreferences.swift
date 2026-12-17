import Combine
import CoreGraphics
import Foundation

/// Persistent user preferences for the embedded Desktop Pet module.
/// Uses ObservableObject + @Published for macOS 13.0+ and bare `swiftc` compatibility.
@MainActor
final class PetPreferences: ObservableObject {
    static let shared = PetPreferences()

    private enum Keys {
        static let isEnabled = "GemiProxy.Pet.Enabled"
        static let antigravityHookEnabled = "GemiProxy.Pet.AntigravityHookEnabled"
        static let isGhostMode = "GemiProxy.Pet.GhostMode"
        static let hideBubble = "GemiProxy.Pet.HideBubble"
        static let scale = "GemiProxy.Pet.Scale"
        static let selectedPackId = "GemiProxy.Pet.SelectedPackId"
        static let longToolThresholdSeconds = "GemiProxy.Pet.LongToolThresholdSeconds"
        static let dozeTimeoutSeconds = "GemiProxy.Pet.DozeTimeoutSeconds"
        static let proxyAlertEnabled = "GemiProxy.Pet.ProxyAlertEnabled"
        static let originX = "GemiProxy.Pet.OriginX"
        static let originY = "GemiProxy.Pet.OriginY"
    }

    nonisolated static let defaultScale: Double = 1.0
    nonisolated static let minScale: Double = 0.5
    nonisolated static let maxScale: Double = 2.0
    nonisolated static let defaultPackId = "Catgirl"
    nonisolated static let defaultLongToolThresholdSeconds: Double = 30.0
    nonisolated static let defaultDozeTimeoutSeconds: Double = 60.0

    private let defaults: UserDefaults

    @Published var isEnabled: Bool {
        didSet { defaults.set(isEnabled, forKey: Keys.isEnabled) }
    }

    @Published var antigravityHookEnabled: Bool {
        didSet { defaults.set(antigravityHookEnabled, forKey: Keys.antigravityHookEnabled) }
    }

    @Published var isGhostMode: Bool {
        didSet { defaults.set(isGhostMode, forKey: Keys.isGhostMode) }
    }

    @Published var hideBubble: Bool {
        didSet { defaults.set(hideBubble, forKey: Keys.hideBubble) }
    }

    @Published var scale: Double {
        didSet {
            let clamped = Self.clampScale(scale)
            if clamped != scale {
                scale = clamped
                return
            }
            defaults.set(clamped, forKey: Keys.scale)
        }
    }

    @Published var selectedPackId: String {
        didSet {
            let trimmed = selectedPackId.trimmingCharacters(in: .whitespacesAndNewlines)
            let value = trimmed.isEmpty ? Self.defaultPackId : trimmed
            if value != selectedPackId {
                selectedPackId = value
                return
            }
            defaults.set(value, forKey: Keys.selectedPackId)
        }
    }

    /// Threshold in seconds before a single running tool triggers a gentle reminder. 0 disables it.
    @Published var longToolThresholdSeconds: Double {
        didSet {
            let clamped = max(0.0, longToolThresholdSeconds)
            if clamped != longToolThresholdSeconds {
                longToolThresholdSeconds = clamped
                return
            }
            defaults.set(clamped, forKey: Keys.longToolThresholdSeconds)
        }
    }

    /// Idle duration in seconds before switching to low-power doze mode.
    @Published var dozeTimeoutSeconds: Double {
        didSet {
            let clamped = max(10.0, dozeTimeoutSeconds)
            if clamped != dozeTimeoutSeconds {
                dozeTimeoutSeconds = clamped
                return
            }
            defaults.set(clamped, forKey: Keys.dozeTimeoutSeconds)
        }
    }

    /// Optional lightweight alert when GemiProxy transitions from healthy to error/missing upstream.
    @Published var proxyAlertEnabled: Bool {
        didSet { defaults.set(proxyAlertEnabled, forKey: Keys.proxyAlertEnabled) }
    }

    var savedOrigin: CGPoint? {
        get {
            guard defaults.object(forKey: Keys.originX) != nil,
                  defaults.object(forKey: Keys.originY) != nil else {
                return nil
            }
            return CGPoint(
                x: defaults.double(forKey: Keys.originX),
                y: defaults.double(forKey: Keys.originY)
            )
        }
        set {
            if let point = newValue {
                defaults.set(Double(point.x), forKey: Keys.originX)
                defaults.set(Double(point.y), forKey: Keys.originY)
            } else {
                defaults.removeObject(forKey: Keys.originX)
                defaults.removeObject(forKey: Keys.originY)
            }
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.isEnabled = defaults.bool(forKey: Keys.isEnabled)
        self.antigravityHookEnabled = defaults.bool(forKey: Keys.antigravityHookEnabled)
        self.isGhostMode = defaults.bool(forKey: Keys.isGhostMode)
        self.hideBubble = defaults.bool(forKey: Keys.hideBubble)

        if defaults.object(forKey: Keys.scale) != nil {
            self.scale = Self.clampScale(defaults.double(forKey: Keys.scale))
        } else {
            self.scale = Self.defaultScale
        }

        if let pack = defaults.string(forKey: Keys.selectedPackId),
           !pack.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.selectedPackId = pack
        } else {
            self.selectedPackId = Self.defaultPackId
        }

        if defaults.object(forKey: Keys.longToolThresholdSeconds) != nil {
            self.longToolThresholdSeconds = max(0.0, defaults.double(forKey: Keys.longToolThresholdSeconds))
        } else {
            self.longToolThresholdSeconds = Self.defaultLongToolThresholdSeconds
        }

        if defaults.object(forKey: Keys.dozeTimeoutSeconds) != nil {
            self.dozeTimeoutSeconds = max(10.0, defaults.double(forKey: Keys.dozeTimeoutSeconds))
        } else {
            self.dozeTimeoutSeconds = Self.defaultDozeTimeoutSeconds
        }

        if defaults.object(forKey: Keys.proxyAlertEnabled) != nil {
            self.proxyAlertEnabled = defaults.bool(forKey: Keys.proxyAlertEnabled)
        } else {
            self.proxyAlertEnabled = true
        }
    }

    private static func clampScale(_ value: Double) -> Double {
        guard value.isFinite else { return defaultScale }
        return min(max(value, minScale), maxScale)
    }
}
