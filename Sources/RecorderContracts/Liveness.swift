import Foundation

/// Rules that bound how long a session may claim to be live, shared by the
/// capture side (Watch/iPhone) and the iPhone's mirror of Watch sessions.
///
/// Without these, a session whose process died, or whose final "stopped"
/// snapshot never reached the phone, reported "Recording" forever.
public enum SessionLifetimePolicy {
    /// Hard ceiling for one recording day. Capture auto-stops once a
    /// session is this old, whatever its state.
    public static let maximumSessionDuration: TimeInterval = 24 * 60 * 60

    /// On relaunch, a session that died mid-capture is closed out (stopped)
    /// instead of left interrupted when nothing was captured for this long —
    /// the user is no longer "in" that recording day.
    public static let relaunchAbandonAfter: TimeInterval = 30 * 60

    /// Phone mirror: no snapshot/chunk from the Watch for this long means the
    /// phone can no longer claim the Watch is recording.
    public static let mirrorStaleAfter: TimeInterval = 10 * 60

    /// Phone mirror: past this, the session is treated as ended — no banner,
    /// no Live Activity, no keep-alive.
    public static let mirrorAbandonAfter: TimeInterval = 12 * 60 * 60

    public static func isLiveState(_ state: SessionState) -> Bool {
        state == .recording || state == .paused || state == .interrupted
    }

    /// True when `session` has outlived `maximumSessionDuration`.
    public static func exceedsMaximumDuration(_ session: RecordingSession, now: Date) -> Bool {
        guard isLiveState(session.state), let started = session.startedAt else { return false }
        return now.timeIntervalSince(started) >= maximumSessionDuration
    }
}

/// How the phone should present a mirrored session given its last evidence.
public enum MirrorLiveness: Equatable, Sendable {
    /// Recent evidence; trust the reported state.
    case live
    /// Reported live, but the source has gone quiet — show "no signal".
    case stale
    /// Not live (stopped/idle) or silent long enough to be considered over.
    case ended

    public static func evaluate(
        state: SessionState,
        startedAt: Date?,
        lastEvidenceAt: Date?,
        now: Date
    ) -> MirrorLiveness {
        guard SessionLifetimePolicy.isLiveState(state) else { return .ended }
        if let startedAt,
           now.timeIntervalSince(startedAt) >= SessionLifetimePolicy.maximumSessionDuration {
            return .ended
        }
        guard let evidence = lastEvidenceAt ?? startedAt else { return .stale }
        let silence = now.timeIntervalSince(evidence)
        if silence >= SessionLifetimePolicy.mirrorAbandonAfter { return .ended }
        if silence >= SessionLifetimePolicy.mirrorStaleAfter { return .stale }
        return .live
    }

    /// Seconds until the classification can next change (for scheduling a
    /// re-evaluation), or nil when it can't change on its own any more.
    public static func secondsUntilNextTransition(
        state: SessionState,
        startedAt: Date?,
        lastEvidenceAt: Date?,
        now: Date
    ) -> TimeInterval? {
        guard SessionLifetimePolicy.isLiveState(state) else { return nil }
        var candidates: [TimeInterval] = []
        if let evidence = lastEvidenceAt ?? startedAt {
            let silence = now.timeIntervalSince(evidence)
            candidates.append(SessionLifetimePolicy.mirrorStaleAfter - silence)
            candidates.append(SessionLifetimePolicy.mirrorAbandonAfter - silence)
        }
        if let startedAt {
            candidates.append(SessionLifetimePolicy.maximumSessionDuration - now.timeIntervalSince(startedAt))
        }
        return candidates.filter { $0 > 0 }.min()
    }
}

/// Ordering guard for session snapshots that arrive over several unordered
/// channels (message, applicationContext, userInfo).
public enum SessionSnapshotOrdering {
    /// Whether `incoming` may replace `existing` for the same session ID.
    /// - A stopped session is terminal: stopping always starts a new session
    ///   ID on the next start, so nothing may revive it.
    /// - Capture evidence only moves forward: a snapshot whose last confirmed
    ///   capture is older than what is stored is a late delivery.
    public static func shouldReplace(existing: RecordingSession, with incoming: RecordingSession) -> Bool {
        if existing.state == .stopped && incoming.state != .stopped { return false }
        if let old = existing.lastConfirmedCaptureAt,
           let new = incoming.lastConfirmedCaptureAt,
           new < old {
            return false
        }
        if existing.lastConfirmedCaptureAt != nil && incoming.lastConfirmedCaptureAt == nil
            && incoming.state != .stopped {
            return false
        }
        return true
    }
}
