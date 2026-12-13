import Foundation

/// What the on-device analysis pipeline is doing right now, so the UI can
/// say more than "Processing…". Content-free: counts and phases only.
public struct AnalysisActivity: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case idle
        case transcribing(current: Int, total: Int)
        case organizing
        case summarizing(current: Int, total: Int)
    }

    public enum ModelPreparation: Sendable, Equatable {
        case none
        /// Loading the speech model into memory.
        case speech(firstOnThisDevice: Bool)
        /// Loading the text model into memory.
        case text
    }

    public var phase: Phase
    public var preparing: ModelPreparation
    /// When the current model preparation started (nil when not preparing).
    public var preparingSince: Date?

    public init(phase: Phase, preparing: ModelPreparation, preparingSince: Date?) {
        self.phase = phase
        self.preparing = preparing
        self.preparingSince = preparingSince
    }

    public static let idle = AnalysisActivity(phase: .idle, preparing: .none, preparingSince: nil)

    public var isActive: Bool { phase != .idle }
}

/// Process-wide publisher for `AnalysisActivity`. Lock-guarded so pipeline
/// actors can report without hopping actors; posts on the main queue only
/// when the value changes.
public final class AnalysisActivityReporter: @unchecked Sendable {
    public static let shared = AnalysisActivityReporter()
    /// userInfo["activity"]: AnalysisActivity
    public static let didChange = Notification.Name("RecorderAnalysisActivityDidChange")

    private let lock = NSLock()
    private var value: AnalysisActivity = .idle
    private let defaults = UserDefaults.standard

    public var current: AnalysisActivity {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    public func setPhase(_ phase: AnalysisActivity.Phase) {
        update { activity in
            activity.phase = phase
            if phase == .idle {
                activity.preparing = .none
                activity.preparingSince = nil
            }
        }
    }

    /// Published only if preparation is still running after a short delay,
    /// so loads of an already-resident model never flash in the UI.
    public func beginPreparing(_ preparation: AnalysisActivity.ModelPreparation) {
        update(postAfter: 0.75) { activity in
            activity.preparing = preparation
            activity.preparingSince = preparation == .none ? nil : Date()
        }
    }

    public func endPreparing() {
        update { activity in
            activity.preparing = .none
            activity.preparingSince = nil
        }
    }

    /// The first load of a CoreML model on a device includes a one-time
    /// optimization for that device's Neural Engine that can take minutes.
    public func hasPreparedSpeechModel(version: String) -> Bool {
        defaults.bool(forKey: Self.preparedKey(version))
    }

    public func markSpeechModelPrepared(version: String) {
        defaults.set(true, forKey: Self.preparedKey(version))
    }

    private static func preparedKey(_ version: String) -> String {
        "analysis.speechModelPrepared.\(version)"
    }

    private func update(postAfter delay: TimeInterval = 0, _ change: (inout AnalysisActivity) -> Void) {
        lock.lock()
        var next = value
        change(&next)
        let changed = next != value
        value = next
        lock.unlock()
        guard changed else { return }
        // Always publish the latest value, so a delayed post for a model load
        // that already finished publishes the finished state, not a flash.
        let post = { [weak self] in
            guard let self else { return }
            NotificationCenter.default.post(
                name: Self.didChange,
                object: nil,
                userInfo: ["activity": self.current]
            )
        }
        if delay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: post)
        } else {
            DispatchQueue.main.async(execute: post)
        }
    }
}
